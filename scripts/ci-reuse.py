#!/usr/bin/env python3
"""Reuse successful PR native checks for an exactly identical merged tree.

Only the protected main push runs this verifier. GitHub API metadata and
immutable per-run evidence must agree; every unknown case runs full CI.
"""
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import zipfile
from datetime import datetime

RUNNERS = {"macos-15": "macOS Legacy", "macos-latest": "macOS Latest"}
WORKFLOW = ".github/workflows/ci.yml"
# Any CI, packaging, dependency, or release infrastructure edit gets the
# independent post-merge run, rather than relying on its own new verifier.
SENSITIVE = (".github/", "scripts/", "Package.swift", "Package.resolved", "Info.plist")
MAX_PROOF = 32768


def require(condition, why):
    if not condition:
        raise ValueError(why)


def sha(value):
    require(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value), "invalid SHA")
    return value


def git(*args):
    return subprocess.check_output(["git", *args], text=True, timeout=30).strip()


def api(endpoint, binary=False):
    raw = subprocess.check_output(["gh", "api", endpoint], timeout=60)
    return raw if binary else json.loads(raw)


def instant(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def repo_id(record):
    return record["id"]


def only(items, why):
    require(len(items) == 1, why)
    return items[0]


def full_page(response, key):
    rows = response[key]
    require(response["total_count"] == len(rows), "incomplete API page")
    return rows


def read_proof(archive, digest):
    require(len(archive) <= MAX_PROOF, "oversized proof archive")
    require(digest == "sha256:" + hashlib.sha256(archive).hexdigest(), "artifact digest differs")
    with zipfile.ZipFile(io.BytesIO(archive)) as z:
        member = only(z.infolist(), "unexpected artifact contents")
        require(member.filename == "ci-proof.json" and member.file_size <= MAX_PROOF,
                "unexpected proof file")
        return json.loads(z.read(member))


def write_proof(env):
    # The actual checkout SHA/tree is captured only following successful native
    # tests, audit, and platform smoke. Do not trust a caller-supplied tree.
    commit = sha(git("rev-parse", "HEAD"))
    require(commit == env["GITHUB_SHA"], "unexpected checkout")
    require(not git("diff", "--name-only", "HEAD", "--"), "tracked checkout changed during CI")
    result = {
        "schema": 1, "repo": env["GITHUB_REPOSITORY"],
        "repo_id": int(env["GITHUB_REPOSITORY_ID"]),
        "run_id": int(env["GITHUB_RUN_ID"]), "attempt": int(env["GITHUB_RUN_ATTEMPT"]),
        "pr": int(env["PR_NUMBER"]), "runner": env["CI_RUNNER"],
        "base": sha(env["PR_BASE"]), "head": sha(env["PR_HEAD"]),
        "commit": commit, "tree": sha(git("rev-parse", "HEAD^{tree}")),
        "workflow_blob": sha(git("rev-parse", f"HEAD:{WORKFLOW}")),
    }
    require(result["runner"] in RUNNERS, "unexpected runner")
    with open(env["PROOF_PATH"], "w", encoding="utf-8") as f:
        json.dump(result, f, sort_keys=True)


def verify(env, request=api, git_read=git):
    require(env["GITHUB_EVENT_NAME"] == "push" and env["GITHUB_REF"] == "refs/heads/main",
            "not a protected main push")
    repo = env["GITHUB_REPOSITORY"]
    rid = int(env["GITHUB_REPOSITORY_ID"])
    current, before = sha(env["GITHUB_SHA"]), sha(env["PUSH_BEFORE"])
    prefix = f"repos/{repo}"
    def get(path):
        return request(f"{prefix}/{path}")

    require(git_read("rev-parse", "HEAD") == current, "checkout mismatch")
    current_tree = sha(git_read("rev-parse", "HEAD^{tree}"))
    workflow_blob = sha(git_read("rev-parse", f"HEAD:{WORKFLOW}"))
    # A single, ordinary merge/squash only; batched/direct pushes are not reused.
    parents = git_read("show", "-s", "--format=%P", current).split()
    require(len(parents) in (1, 2) and parents[0] == before, "unexpected main parent")
    changes = git_read("diff", "--name-only", "-z", "--no-renames", before, current).split("\0")
    require(any(changes) and not any(p.startswith(SENSITIVE) for p in changes),
            "infrastructure, dependencies or version changed")

    prs = get(f"commits/{current}/pulls?per_page=100")
    pr = only([p for p in prs if p.get("merged_at") and p.get("merge_commit_sha") == current
               and p["base"]["ref"] == "main" and repo_id(p["base"]["repo"]) == rid
               and p["head"]["repo"] and repo_id(p["head"]["repo"]) == rid], "no unique same-repo merged PR")
    pr_num = pr["number"]
    head, base = sha(pr["head"]["sha"]), sha(pr["base"]["sha"])
    require(base == before and (len(parents) == 1 or parents[1] == head), "PR base changed")
    merged_at = instant(pr["merged_at"])
    workflow = get("actions/workflows/ci.yml")
    require(workflow["path"] == WORKFLOW, "unexpected CI workflow")
    runs = full_page(get(f"actions/workflows/{workflow['id']}/runs?event=pull_request&head_sha={head}&per_page=100"),
                     "workflow_runs")
    require(runs, "missing PR CI run")
    # Never choose an older green result over a newer failed/queued run.
    run = max(runs, key=lambda r: (instant(r["created_at"]), r["id"]))
    require(run["event"] == "pull_request" and run["head_sha"] == head
            and run["path"] == WORKFLOW and run["workflow_id"] == workflow["id"]
            and repo_id(run["head_repository"]) == rid and repo_id(run["repository"]) == rid
            and run["status"] == "completed" and run["conclusion"] == "success"
            and instant(run["updated_at"]) <= merged_at, "PR CI not verified before merge")
    run_id = run["id"]
    jobs = full_page(get(f"actions/runs/{run_id}/jobs?filter=latest&per_page=100"), "jobs")
    artifacts = full_page(get(f"actions/runs/{run_id}/artifacts?per_page=100"), "artifacts")

    def job(name):
        j = only([x for x in jobs if x["name"] == name], f"missing/ambiguous {name}")
        require(j["status"] == "completed" and j["conclusion"] == "success"
                and instant(j["completed_at"]) <= merged_at, f"{name} did not pass")
        return j

    for name in ("classify-changes", "dco / DCO sign-off", "test"):
        job(name)
    tested_commits = set()
    for runner, name in RUNNERS.items():
        j = job(name)
        steps = {s["name"]: s["conclusion"] for s in j["steps"]}
        for step in ("Test app accessibility contracts", "Audit the bundled libraries and notices",
                     "Check release bundle readiness", "Record tested tree", "Upload tested tree"):
            require(steps.get(step) == "success", f"missing successful {step} for {name}")
        if runner == "macos-15":
            require(steps.get("Release packaging fixtures") == "success", "missing release fixtures")
            require(steps.get("Verify bundled binaries and launch on macOS 15") == "success",
                    "missing legacy launch check")
        if runner == "macos-latest":
            require(steps.get("Build the Library target with resolved dependencies") == "success",
                    "missing independent Library build")

        artifact = only([a for a in artifacts if a["name"] == f"ci-proof-{runner}"],
                        f"missing/ambiguous {runner} proof")
        arun = artifact["workflow_run"]
        require(0 < artifact["size_in_bytes"] <= MAX_PROOF and not artifact["expired"] and arun["id"] == run_id
                and arun["head_sha"] == head and arun["repository_id"] == rid
                and arun["head_repository_id"] == rid
                and instant(j["started_at"]) <= instant(artifact["created_at"]) <= instant(j["completed_at"]),
                "artifact was not created in successful native job")
        raw = request(f"{prefix}/actions/artifacts/{artifact['id']}/zip", binary=True)
        evidence = read_proof(raw, artifact["digest"])
        require(evidence == {
            "schema": 1, "repo": repo, "repo_id": rid, "run_id": run_id,
            "attempt": evidence["attempt"], "pr": pr_num, "runner": runner,
            "base": before, "head": head, "commit": sha(evidence["commit"]),
            "tree": current_tree, "workflow_blob": workflow_blob,
        } and isinstance(evidence["attempt"], int) and 1 <= evidence["attempt"] <= run["run_attempt"],
                "native proof mismatch")
        tested_commits.add(evidence["commit"])
    tested = only(list(tested_commits), "native jobs tested different commits")
    commit = get(f"git/commits/{tested}")
    require(commit["sha"] == tested and commit["tree"]["sha"] == current_tree
            and [p["sha"] for p in commit["parents"]] == [before, head],
            "GitHub's actual tested merge tree differs")
    return run_id


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "record":
        write_proof(os.environ)
    else:
        # Any missing, expired, malformed, or API-unavailable evidence falls
        # back to full native CI. No branch protection bypass or success spoof.
        try:
            run_id = verify(os.environ)
        except Exception as exc:
            print(f"Full native CI required: {exc}", file=sys.stderr)
            print("reuse_native=false")
        else:
            print(f"Verified identical merge tree from successful PR CI run {run_id}", file=sys.stderr)
            print("reuse_native=true")
