#!/usr/bin/env python3
"""Deterministic verifier regressions; no GitHub writes or external requests."""
import copy
import hashlib
import importlib.util
import io
import json
import unittest
import zipfile
import sys
sys.dont_write_bytecode = True
from pathlib import Path

spec = importlib.util.spec_from_file_location("ci_reuse", Path(__file__).with_name("ci-reuse.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

BASE, HEAD, MERGED, TESTED, TREE, WORKFLOW_BLOB = (c * 40 for c in "abcdef")
REPO = "vidplabs/vidp"
RID = 1342078050
RUN = 123
PR = 326
T0, T1, T2 = "2026-12-27T13:00:00Z", "2026-12-27T13:01:00Z", "2026-12-27T13:02:00Z"


def zip_proof(proof, name="ci-proof.json"):
    b = io.BytesIO()
    with zipfile.ZipFile(b, "w") as z:
        z.writestr(name, json.dumps(proof))
    return b.getvalue()


class ReuseTests(unittest.TestCase):
    def setUp(self):
        self.env = dict(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main",
                        GITHUB_REPOSITORY=REPO, GITHUB_REPOSITORY_ID=str(RID),
                        GITHUB_SHA=MERGED, PUSH_BEFORE=BASE)
        self.parents = BASE
        self.changes = "Sources/AppDelegate.swift\0"
        self.tree = TREE
        repo = {"id": RID}
        self.pr = dict(number=PR, merged_at=T2, merge_commit_sha=MERGED,
                       head=dict(sha=HEAD, repo=repo), base=dict(sha=BASE, repo=repo, ref="main"))
        self.run = dict(id=RUN, event="pull_request", head_sha=HEAD, path=m.WORKFLOW,
                        workflow_id=42, head_repository=repo, repository=repo,
                        run_attempt=2, status="completed", conclusion="success",
                        created_at=T0, updated_at=T1)
        self.runs = [self.run]
        self.jobs = []
        for name in ["classify-changes", "dco / DCO sign-off", "test", *m.RUNNERS.values()]:
            self.jobs.append(dict(name=name, status="completed", conclusion="success", started_at=T0,
                                  completed_at=T1, steps=[dict(name=s, conclusion="success") for s in
                                      ("Test app accessibility contracts", "Audit the bundled libraries and notices",
                                       "Record tested tree", "Upload tested tree", "Check release bundle readiness", "Release packaging fixtures", "Verify bundled binaries and launch on macOS 15",
                                       "Build the Library target with resolved dependencies")]))
        self.commit = dict(sha=TESTED, tree={"sha": TREE}, parents=[{"sha": BASE}, {"sha": HEAD}])
        self.artifacts = []
        self.archives = {}
        for idx, runner in enumerate(m.RUNNERS):
            self.set_artifact(idx, runner)

    def set_artifact(self, idx, runner, **changes):
        proof = dict(schema=1, repo=REPO, repo_id=RID, run_id=RUN, attempt=idx+1,
                     pr=PR, runner=runner, base=BASE, head=HEAD, commit=TESTED,
                     tree=TREE, workflow_blob=WORKFLOW_BLOB)
        proof.update(changes)
        raw = zip_proof(proof)
        a = dict(id=idx, name=f"ci-proof-{runner}", expired=False, size_in_bytes=len(raw), created_at=T0,
                 digest="sha256:" + hashlib.sha256(raw).hexdigest(),
                 workflow_run=dict(id=RUN, head_sha=HEAD, repository_id=RID, head_repository_id=RID))
        self.archives[idx] = raw
        if idx == len(self.artifacts):
            self.artifacts.append(a)
        else:
            self.artifacts[idx] = a

    def git(self, *args):
        if args == ("rev-parse", "HEAD"):
            return MERGED
        if args == ("rev-parse", "HEAD^{tree}"):
            return self.tree
        if args == ("rev-parse", f"HEAD:{m.WORKFLOW}"):
            return WORKFLOW_BLOB
        if args[0] == "show":
            return self.parents
        if args[0] == "diff":
            return self.changes
        raise AssertionError(args)

    def api(self, endpoint, binary=False):
        endpoint = endpoint.removeprefix(f"repos/{REPO}/")
        if endpoint == f"commits/{MERGED}/pulls?per_page=100":
            return [self.pr]
        if endpoint == "actions/workflows/ci.yml":
            return dict(id=42, path=m.WORKFLOW)
        if endpoint.startswith("actions/workflows/42/runs?"):
            return dict(total_count=len(self.runs), workflow_runs=self.runs)
        if endpoint.startswith(f"actions/runs/{RUN}/jobs?"):
            return dict(total_count=len(self.jobs), jobs=self.jobs)
        if endpoint.startswith(f"actions/runs/{RUN}/artifacts?"):
            return dict(total_count=len(self.artifacts), artifacts=self.artifacts)
        if endpoint == f"git/commits/{TESTED}":
            return self.commit
        if endpoint.startswith("actions/artifacts/") and binary:
            return self.archives[int(endpoint.split("/")[2])]
        raise AssertionError(endpoint)

    def verify(self):
        return m.verify(self.env, self.api, self.git)

    def reject(self):
        with self.assertRaises((ValueError, KeyError)):
            self.verify()

    def test_squash_and_rerun_evidence(self):
        self.assertEqual(self.verify(), RUN)

    def test_merge_commit(self):
        self.parents = f"{BASE} {HEAD}"
        self.assertEqual(self.verify(), RUN)

    def test_direct_push_or_unmerged_pr(self):
        self.pr["merge_commit_sha"] = HEAD
        self.reject()

    def test_wrong_parent_or_batched_push(self):
        self.parents = HEAD
        self.reject()

    def test_base_changed(self):
        self.pr["base"]["sha"] = HEAD
        self.reject()

    def test_fork(self):
        self.pr["head"]["repo"] = {"id": 99}
        self.reject()

    def test_missing_native_job(self):
        self.jobs.pop()
        self.reject()

    def test_skipped_native_job(self):
        self.jobs[-1]["conclusion"] = "skipped"
        self.reject()

    def test_failed_dco(self):
        self.jobs[1]["conclusion"] = "failure"
        self.reject()

    def test_newer_failed_run_cannot_fall_back_on_green(self):
        self.runs.append(dict(self.run, id=RUN+1, created_at=T1, conclusion="failure"))
        self.reject()

    def test_workflow_run_finished_after_merge(self):
        self.run["updated_at"] = "2026-12-27T14:00:00Z"
        self.reject()

    def test_untrusted_workflow(self):
        self.run["path"] = ".github/workflows/other.yml"
        self.reject()

    def test_changes_in_workflow_scripts_dependencies_or_version(self):
        for path in (".github/workflows/ci.yml", "scripts/build.sh", "Package.swift",
                     "Package.resolved", "Info.plist"):
            with self.subTest(path=path):
                self.changes = f"Sources/AppDelegate.swift\0{path}\0"
                self.reject()

    def test_different_tree(self):
        self.tree = HEAD
        self.reject()

    def test_wrong_actual_git_merge_tree(self):
        self.commit["tree"]["sha"] = BASE
        self.reject()

    def test_wrong_proof_run_or_repo(self):
        for changes in ({"run_id": RUN+1}, {"repo_id": RID+1}, {"pr": PR+1},
                        {"head": BASE}, {"base": HEAD}, {"workflow_blob": TREE}):
            with self.subTest(changes=changes):
                self.set_artifact(0, "macos-15", **changes)
                self.reject()

    def test_wrong_checked_commit(self):
        self.set_artifact(0, "macos-15", commit=HEAD)
        self.reject()

    def test_artifact_digest_or_timestamp(self):
        before = copy.deepcopy(self.artifacts[0])
        self.artifacts[0]["digest"] = "sha256:bad"
        self.reject()
        self.artifacts[0] = before
        self.artifacts[0]["created_at"] = T2
        self.reject()

    def test_expired_or_missing_artifact(self):
        self.artifacts[0]["expired"] = True
        self.reject()
        self.artifacts.pop(0)
        self.reject()

    def test_missing_required_test_step(self):
        self.jobs[-1]["steps"].pop(0)
        self.reject()

    def test_proof_archive_path(self):
        raw = zip_proof({}, "../ci-proof.json")
        with self.assertRaises(ValueError):
            m.read_proof(raw, "sha256:" + hashlib.sha256(raw).hexdigest())

    def test_unknown_event(self):
        self.env["GITHUB_EVENT_NAME"] = "pull_request"
        self.reject()


if __name__ == "__main__":
    unittest.main()
