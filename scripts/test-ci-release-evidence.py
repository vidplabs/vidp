#!/usr/bin/env python3
"""Fail-closed version metadata and protected CI readiness fixtures."""
import importlib.util
import plistlib
import os
import subprocess
import itertools
import re
import textwrap
import tempfile
import shutil
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("ci_release_evidence", Path(__file__).with_name("ci-release-evidence.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

BASE, HEAD, TARGET = "a" * 40, "b" * 40, "c" * 40
REPO = "vidplabs/vidp"
RID = 1342078050
T0, T1, T2 = "2026-12-27T13:00:00Z", "2026-12-27T13:01:00Z", "2026-12-27T13:02:00Z"
OLD = plistlib.dumps(dict(CFBundleShortVersionString="0.24.0", CFBundleVersion="0.24.0",
                          SUPublicEDKey="key", SUVerifyUpdateBeforeExtraction=True), sort_keys=False)
NEW = m.release_plist.bump(OLD, "0.24.1")


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.env = dict(GITHUB_REPOSITORY=REPO, GITHUB_REPOSITORY_ID=str(RID), GITHUB_SHA=TARGET,
                        GITHUB_EVENT_NAME="pull_request", GITHUB_REF="refs/pull/326/merge",
                        PR_BASE=BASE, PR_HEAD=HEAD, PR_HEAD_REPO=REPO, PR_BASE_REF="main",
                        PUSH_BEFORE=BASE)
        self.file = NEW
        self.diff = b":100644 100644 " + b"a"*40 + b" " + b"b"*40 + b" M\0Info.plist\0"
        repo = {"id": RID}
        self.main_run = dict(id=10, event="push", head_sha=BASE, head_branch="main",
                             path=m.reuse.WORKFLOW, workflow_id=42, repository=repo, head_repository=repo,
                             status="completed", conclusion="success", created_at=T0, updated_at=T1)
        self.pr_run = dict(self.main_run, id=11, event="pull_request", head_sha=HEAD, head_branch="release/test")
        self.main_job = dict(name="test", status="completed", conclusion="success",
                             steps=[dict(name="Record release readiness", conclusion="success")])
        self.pr_job = dict(name="test", status="completed", conclusion="success",
                           steps=[dict(name="Require successful classification and appropriate macOS checks", conclusion="success")])
        self.pr = dict(number=326, merged_at=T2, merge_commit_sha=TARGET,
                       base=dict(ref="main", sha=BASE, repo=repo), head=dict(sha=HEAD, repo=repo))

    def api(self, endpoint):
        if endpoint.endswith("/actions/workflows/ci.yml"):
            return {"id": 42, "path": m.reuse.WORKFLOW}
        if "/actions/workflows/42/runs?" in endpoint:
            run = self.main_run if "event=push" in endpoint else self.pr_run
            return dict(total_count=1, workflow_runs=[run])
        if "/actions/runs/10/jobs?" in endpoint:
            return dict(total_count=1, jobs=[self.main_job])
        if "/actions/runs/11/jobs?" in endpoint:
            return dict(total_count=1, jobs=[self.pr_job])
        if "/commits/" in endpoint:
            return [self.pr]
        raise AssertionError(endpoint)

    def git(self, *args):
        if args == ("rev-parse", "HEAD"):
            return TARGET
        if args[0] == "show":
            return f"{BASE} {HEAD}" if self.env["GITHUB_EVENT_NAME"] == "pull_request" else BASE
        raise AssertionError(args)

    def raw(self, *args):
        if args[0] == "diff":
            return self.diff
        if args[1] == f"{BASE}:Info.plist":
            return OLD
        if args[1] == f"{TARGET}:Info.plist":
            return self.file
        raise AssertionError(args)

    def check(self):
        return m.version_proof(self.env, self.api, self.git, self.raw)

    def reject(self):
        with self.assertRaises((ValueError, KeyError)):
            self.check()

    def test_version_pr(self):
        self.assertEqual(self.check(), 10)

    def test_main_version_merge(self):
        self.env.update(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.assertEqual(self.check(), 10)

    def test_other_plist_key_and_unrelated_file(self):
        self.file = NEW.replace(b"<string>key</string>", b"<string>other</string>")
        self.reject()
        self.file = NEW
        self.diff += b":100644 100644 a b M\0Sources/main.swift\0"
        self.reject()

    def test_version_format_mismatch_downgrade(self):
        for v in ("0.24.0", "0.23.9", "00.24.1", "0.24.1-beta"):
            with self.assertRaises(ValueError):
                m.release_plist.bump(OLD, v)
        self.file = NEW.replace(b"0.24.1", b"0.24.2", 1)
        self.reject()

    def test_exact_bytes_not_just_semantically_equal(self):
        self.file = NEW.replace(b"<dict>", b"<dict>\n")
        self.reject()

    def test_duplicate_keys(self):
        self.file = NEW.replace(b"</dict>", b"<key>CFBundleVersion</key><string>0.24.1</string></dict>")
        self.reject()

    def test_wrong_mode(self):
        self.diff = self.diff.replace(b"100644 100644", b"100644 100755")
        self.reject()

    def test_missing_readiness_marker_or_failed_base_ci(self):
        self.main_job["steps"] = []
        self.reject()
        self.main_run["conclusion"] = "failure"
        self.reject()

    def test_wrong_ci_revision(self):
        self.main_run["head_sha"] = HEAD
        self.reject()

    def test_fork_or_wrong_base(self):
        self.env["PR_HEAD_REPO"] = "outside/fork"
        self.reject()
        self.env["PR_HEAD_REPO"] = REPO
        self.env["PR_BASE"] = HEAD
        self.reject()

    def test_unsigned_or_failed_pr_not_used_for_main(self):
        self.env.update(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.pr_run["conclusion"] = "failure"
        self.reject()

    def test_delayed_pr_merge_check(self):
        self.env.update(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.pr_run["updated_at"] = "2026-12-27T14:00:00Z"
        self.reject()

    def test_live_marker_missing_falls_back(self):
        self.main_job["steps"] = []
        with self.assertRaises(ValueError):
            m.certified_main(REPO, RID, BASE, self.api)

    def test_release_plist_bump_is_exact(self):
        self.assertEqual(m.release_plist.version(NEW), "0.24.1")
        self.assertTrue(m.release_plist.is_version_only(OLD, NEW))
        self.assertEqual(NEW, OLD.replace(b"0.24.0", b"0.24.1"))


    def test_native_bundle_readiness_accepts_canonical_feed_on_forks(self):
        # Execute the exact readiness checker invocation from the workflow.
        # A fork builds the upstream feed unchanged; a tampered feed must fail.
        root = Path(__file__).resolve().parent.parent
        workflow = (root / ".github/workflows/ci.yml").read_text()
        block = workflow.split("- name: Check release bundle readiness", 1)[1]
        command = textwrap.dedent(block.split("run: |\n", 1)[1].split(
            "          test -s vidp.app/Contents/Resources/COMPONENT-SOURCES.md", 1)[0])
        with tempfile.TemporaryDirectory(prefix="vidp-feed-fixture-") as temp:
            fixture = Path(temp)
            contents = fixture / "vidp.app/Contents"
            framework = contents / "Frameworks/Sparkle.framework"
            framework.mkdir(parents=True)
            (framework / "Sparkle").touch()
            shutil.copyfile(root / "Info.plist", contents / "Info.plist")
            (fixture / "scripts").symlink_to(root / "scripts", target_is_directory=True)
            for repo in ("vidplabs/vidp", "contributor/fork"):
                with self.subTest(repo=repo):
                    env = dict(os.environ, GITHUB_SERVER_URL="https://github.com", GITHUB_REPOSITORY=repo)
                    result = subprocess.run(["bash", "-e", "-c", command], cwd=fixture, env=env,
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
            info = plistlib.loads((contents / "Info.plist").read_bytes())
            info["SUFeedURL"] = "https://github.com/contributor/fork/releases/latest/download/appcast.xml"
            (contents / "Info.plist").write_bytes(plistlib.dumps(info))
            result = subprocess.run(["bash", "-e", "-c", command], cwd=fixture, env=env,
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0, "A fork-specific feed must not silently pass")

    def test_actual_aggregate_gate_fail_closed_matrix(self):
        # Exercise the exact shell used by the required GitHub status, not
        # a duplicated Boolean approximation.
        workflow = (Path(__file__).resolve().parent.parent / ".github/workflows/ci.yml").read_text()
        block = workflow.split("- name: Require successful classification and appropriate macOS checks", 1)[1]
        gate = textwrap.dedent(block.split("run: |\n", 1)[1].split("      - name: Record release readiness", 1)[0])
        for event, docs, reuse, version, matrix, classify, dco in itertools.product(
                ("push", "pull_request"), ("true", "false", ""), ("true", "false", ""),
                ("true", "false", ""), ("success", "skipped", "failure"),
                ("success", "failure"), ("success", "skipped")):
            env = dict(os.environ, GITHUB_EVENT_NAME=event, DOCS_ONLY=docs, REUSE_NATIVE=reuse,
                       VERSION_ONLY=version, MATRIX_RESULT=matrix, CLASSIFY_RESULT=classify, DCO_RESULT=dco)
            passed = subprocess.run(["bash", "-e", "-c", gate], env=env, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL).returncode == 0
            allowed = classify == "success" and (event == "push" or (dco == "success" and reuse == "false")) and (
                (docs, reuse, version, matrix) == ("false", "false", "false", "success") or
                (docs, reuse, version, matrix) == ("false", "false", "true", "skipped") or
                (event == "pull_request" and (docs, reuse, version, matrix) == ("true", "false", "false", "skipped")) or
                (event == "push" and (docs, reuse, version, matrix) == ("false", "true", "false", "skipped"))
            )
            self.assertEqual(passed, allowed, (event, docs, reuse, version, matrix, classify, dco))


class ReleaseDAGTests(unittest.TestCase):
    """Exercise the actual stage job conditions, including implicit success()."""

    workflow = (Path(__file__).resolve().parent.parent / ".github/workflows/release.yml").read_text()
    statuses = ("success", "failure", "skipped", "cancelled")

    def job(self, name):
        match = re.search(r"^  " + re.escape(name) + r":\n(.*?)(?=^  [a-zA-Z0-9_-]+:\n|\Z)",
                          self.workflow, re.M | re.S)
        self.assertIsNotNone(match, name)
        return match.group(1)

    def condition(self, name, ancestors=(), cancelled=False, **context):
        job = self.job(name)
        match = re.search(r"^    if: (.*)$", job, re.M)
        success = all(status == "success" for status in ancestors)
        if not match:
            return success and not cancelled
        expr = match.group(1).strip()
        if expr in (">-", ">", "|-", "|"):
            expr = " ".join(line.strip() for line in re.match(
                r"\n((?:      [^\n]*\n?)+)", job[match.end():]).group(1).splitlines())
        expr = expr.removeprefix("${{").removesuffix("}}").strip()
        # GitHub implicitly applies success() unless the expression uses a
        # status function; skipped ancestors can otherwise suppress jobs.
        explicit_status = re.search(r"\b(?:always|cancelled|failure|success)\(\)", expr)
        if not explicit_status and (not success or cancelled):
            return False
        defaults = {"github.event_name": "workflow_dispatch", "github.ref": "refs/heads/main",
                    "github.sha": TARGET, "inputs.dry_run": False, "inputs.operation": "stage"}
        defaults.update(context)
        expr = re.sub(r"\b(?:github|inputs|needs)(?:\.[a-zA-Z0-9_-]+)+",
                      lambda match: repr(defaults[match.group()]), expr)
        for key, value in {"always()": True, "cancelled()": cancelled, "success()": success,
                           "failure()": "failure" in ancestors}.items():
            expr = expr.replace(key, repr(value))
        expr = expr.replace("&&", " and ").replace("||", " or ")
        expr = re.sub(r"!(?!=)", " not ", expr)
        return bool(eval(expr.strip(), {"__builtins__": {}}, {}))

    def test_verified_skip_runs_the_full_stage_chain(self):
        for readiness in ("skipped", "success"):
            with self.subTest(readiness=readiness):
                self.assertTrue(self.condition("prepare", ("success", readiness),
                    **{"needs.release-gate.result": "success",
                       "needs.release-gate.outputs.checked_main": TARGET,
                       "needs.release-readiness.result": readiness}))
                self.assertTrue(self.condition("build", ("success", readiness, "success"),
                    **{"needs.prepare.result": "success"}))
                self.assertTrue(self.condition("sign-appcast", ("success", readiness, "success", "success"),
                    **{"needs.prepare.result": "success", "needs.build.result": "success",
                       "needs.build.outputs.sparkle": "true"}))
                self.assertTrue(self.condition("publish", ("success", readiness, "success", "success", "success"),
                    **{"needs.prepare.result": "success", "needs.build.result": "success",
                       "needs.build.outputs.sparkle": "true", "needs.sign-appcast.result": "success",
                       "needs.prepare.outputs.legacy_updater": "false"}))

    def test_stage_chain_fails_closed(self):
        for gate, readiness, proof in itertools.product(self.statuses, self.statuses, ("", TARGET, BASE)):
            allowed = gate == "success" and (readiness == "success" or (readiness == "skipped" and proof == TARGET))
            self.assertEqual(self.condition("prepare", (gate, readiness),
                    **{"needs.release-gate.result": gate,
                       "needs.release-gate.outputs.checked_main": proof,
                       "needs.release-readiness.result": readiness}), allowed)
        for prepare, build, sign, sparkle, legacy in itertools.product(
                self.statuses, self.statuses, self.statuses, ("true", "false", ""), ("true", "false")):
            with self.subTest(prepare=prepare, build=build, sign=sign, sparkle=sparkle, legacy=legacy):
                self.assertEqual(self.condition("build", ("skipped", prepare),
                     **{"needs.prepare.result": prepare}), prepare == "success")
                ctx = {"needs.prepare.result": prepare, "needs.build.result": build,
                       "needs.build.outputs.sparkle": sparkle,
                       "needs.sign-appcast.result": sign, "needs.prepare.outputs.legacy_updater": legacy}
                self.assertEqual(self.condition("sign-appcast", ("skipped", prepare, build), **ctx),
                    prepare == build == "success" and sparkle == "true")
                self.assertEqual(self.condition("publish", ("skipped", prepare, build, sign), **ctx),
                    prepare == build == "success" and (
                        (sparkle == "true" and sign == "success") or
                        (sparkle == "false" and legacy == "true" and sign == "skipped")))
                for job in ("build", "sign-appcast", "publish"):
                    self.assertFalse(self.condition(job, ("success",), cancelled=True, **ctx))

    def test_staging_cannot_report_green_without_publication(self):
        job = self.job("stage-completion")
        self.assertIn("needs: [publish]", job)
        command = textwrap.dedent(job.split("run: |\n", 1)[1])
        for result in self.statuses:
            self.assertTrue(self.condition("stage-completion", (result,)))
            passed = subprocess.run(["bash", "-e", "-c", command],
                env=dict(os.environ, PUBLISH_RESULT=result),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
            self.assertEqual(passed, result == "success", result)
        for context in ({"inputs.operation": "promote"}, {"inputs.dry_run": True},
                        {"github.ref": "refs/heads/other"}, {"github.event_name": "push"}):
            self.assertFalse(self.condition("stage-completion", ("skipped",), **context))


if __name__ == "__main__":
    unittest.main()
