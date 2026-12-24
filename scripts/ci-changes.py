"""Classify a PR using Git's exact event revisions, never a filename heuristic."""
import os
import re
import subprocess
import sys

# Known prose-only paths, outside app sources, release inputs and build notices.
DOCS = {
    b"README.md",
    b"docs/ACCESSIBILITY.md",
    b"docs/PLATFORM-ROADMAP.md",
    b"docs/RELEASING.md",
}


def git(*args):
    return subprocess.check_output(["git", *args])


def docs_only(event, base, head):
    if event != "pull_request":
        return False
    if not all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in (base, head)):
        raise ValueError("Invalid PR commit SHA")
    # GitHub's PR diff excludes changes solely on the base branch.
    bases = git("merge-base", "--all", base, head).splitlines()
    if len(bases) != 1:
        raise ValueError("Cannot establish a unique PR merge base")
    raw = git("diff", "--raw", "--no-abbrev", "-z", "--no-renames",
              bases[0].decode("ascii"), head, "--")
    if not raw:
        return False
    fields = raw.split(b"\0")
    if fields[-1] or len(fields) % 2 != 1:
        raise ValueError("Invalid Git diff")
    for header, path in zip(fields[0:-1:2], fields[1:-1:2]):
        old_mode, new_mode, _, _, status = header.removeprefix(b":").split()
        if path not in DOCS or (old_mode, new_mode, status) not in {
            (b"000000", b"100644", b"A"),
            (b"100644", b"100644", b"M"),
            (b"100644", b"000000", b"D"),
        }:
            return False
    return True


if __name__ == "__main__":
    try:
        result = docs_only(os.environ["EVENT_NAME"],
                           os.environ.get("BASE_SHA", ""),
                           os.environ.get("HEAD_SHA", ""))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"Documentation classification failed: {exc}", file=sys.stderr)
        sys.exit(1)
    print(f"docs_only={str(result).lower()}")
