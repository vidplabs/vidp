#!/usr/bin/env python3
"""Certify protected main CI and strictly version-only changes."""
import importlib.util
import os
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


reuse = load("ci-reuse")
release_plist = load("release-plist")


def latest_run(repo, rid, sha, event, request=reuse.api):
    sha = reuse.sha(sha)
    prefix = f"repos/{repo}"
    workflow = request(f"{prefix}/actions/workflows/ci.yml")
    reuse.require(workflow["path"] == reuse.WORKFLOW, "wrong CI workflow")
    runs = reuse.full_page(request(f"{prefix}/actions/workflows/{workflow['id']}/runs?event={event}&head_sha={sha}&per_page=100"),
                           "workflow_runs")
    reuse.require(runs, "CI run missing")
    run = max(runs, key=lambda r: (reuse.instant(r["created_at"]), r["id"]))
    reuse.require(run["event"] == event and run["head_sha"] == sha and run["path"] == reuse.WORKFLOW
                  and run["workflow_id"] == workflow["id"] and run["repository"]["id"] == rid
                  and run["head_repository"]["id"] == rid and run["status"] == "completed"
                  and run["conclusion"] == "success" and (event != "push" or run["head_branch"] == "main"),
                  "exact CI run not green")
    jobs = reuse.full_page(request(f"{prefix}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100"), "jobs")
    job = reuse.only([j for j in jobs if j["name"] == "test"], "aggregate missing")
    reuse.require(job["status"] == "completed" and job["conclusion"] == "success",
                  "aggregate not green")
    return run, job


def certified_main(repo, rid, sha, request=reuse.api):
    run, job = latest_run(repo, rid, sha, "push", request)
    # Older CI versions never emitted this explicit certification; the old
    # native release-readiness gate must run instead.
    steps = {s["name"]: s["conclusion"] for s in job["steps"]}
    reuse.require(steps.get("Record release readiness") == "success", "release readiness not certified")
    return run["id"]


def git_bytes(*args):
    return subprocess.check_output(["git", *args], timeout=30)


def exact_version_only(base, target, read=git_bytes):
    # Raw diff requires exactly the same regular file, no renames, modes,
    # other files, whitespace changes, or extra plist fields.
    raw = read("diff", "--raw", "--no-abbrev", "-z", "--no-renames", base, target)
    fields = raw.split(b"\0")
    if len(fields) != 3 or fields[1:] != [b"Info.plist", b""]:
        return False
    header = fields[0].split()
    if len(header) != 5 or header[0] != b":100644" or header[1] != b"100644" or header[-1] != b"M":
        return False
    return release_plist.is_version_only(read("show", base + ":Info.plist"), read("show", target + ":Info.plist"))


def version_proof(env, request=reuse.api, git_read=reuse.git, raw=git_bytes):
    repo, rid = env["GITHUB_REPOSITORY"], int(env["GITHUB_REPOSITORY_ID"])
    target = reuse.sha(env["GITHUB_SHA"])
    reuse.require(git_read("rev-parse", "HEAD") == target, "checkout mismatch")
    event = env["GITHUB_EVENT_NAME"]
    if event == "pull_request":
        base, head = reuse.sha(env["PR_BASE"]), reuse.sha(env["PR_HEAD"])
        reuse.require(env["PR_HEAD_REPO"] == repo and env["PR_BASE_REF"] == "main"
                      and git_read("show", "-s", "--format=%P", target).split() == [base, head],
                      "not the exact same-repo prospective merge")
    elif event == "push" and env["GITHUB_REF"] == "refs/heads/main":
        base = reuse.sha(env["PUSH_BEFORE"])
        parents = git_read("show", "-s", "--format=%P", target).split()
        reuse.require(len(parents) in (1, 2) and parents[0] == base, "not a single main merge")
        prs = request(f"repos/{repo}/commits/{target}/pulls?per_page=100")
        pr = reuse.only([p for p in prs if p.get("merged_at") and p.get("merge_commit_sha") == target
                         and p["base"]["ref"] == "main" and p["base"]["repo"]["id"] == rid
                         and p["head"]["repo"] and p["head"]["repo"]["id"] == rid],
                        "no uniquely merged PR")
        head = reuse.sha(pr["head"]["sha"])
        reuse.require(pr["base"]["sha"] == base and (len(parents) == 1 or parents[1] == head), "base changed")
        run, job = latest_run(repo, rid, head, "pull_request", request)
        reuse.require(reuse.instant(run["updated_at"]) <= reuse.instant(pr["merged_at"])
                      and any(s["name"] == "Require successful classification and appropriate macOS checks"
                              and s["conclusion"] == "success" for s in job["steps"]), "PR CI not verified")
    else:
        raise ValueError("unexpected event")
    reuse.require(exact_version_only(base, target, raw), "not exactly two version fields")
    return certified_main(repo, rid, base, request)


if __name__ == "__main__":
    env = os.environ
    mode = sys.argv[1] if len(sys.argv) == 2 else ""
    try:
        if mode == "version":
            print(f"Certified base CI {version_proof(env)}", file=sys.stderr)
            print("version_only=true")
        elif mode == "readiness":
            ready = reuse.sha(env["GITHUB_SHA"])
            print(f"Certified main CI {certified_main(env['GITHUB_REPOSITORY'], int(env['GITHUB_REPOSITORY_ID']), ready)}",
                  file=sys.stderr)
            print(f"checked_main={ready}")
        else:
            raise ValueError("unexpected mode")
    except Exception as exc:
        print(f"Native validation required: {exc}", file=sys.stderr)
        if mode == "version":
            print("version_only=false")
