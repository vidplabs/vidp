#!/usr/bin/env bash
# Point the Homebrew tap's cask at a published release binary and open the PR.
#
# A cask, not a formula: only a cask can install an .app to /Applications.
#
# Usage:
#   scripts/update-tap.sh <version> <sha256>
#   scripts/update-tap.sh <version> <sha256> --dry-run
#   scripts/update-tap.sh <version> <sha256> --checksum-only
#
# Set CASK_MACOS to the minimum derived from the verified bundle (sequoia or tahoe).
# --dry-run prints the cask to stdout and touches no git, so the generated
# file can be diffed against the live one.
#
# Set TAP_DIR to operate on an existing checkout (CI) instead of cloning one.
#
# Requires: gh (authenticated), push access to the tap repo.
set -euo pipefail

REPO=vidplabs/vidp           # app repo, for building the download URL
TAP=vidplabs/homebrew-vidp   # tap repo containing Casks/vidp.rb

VERSION=${1:?usage: update-tap.sh <version> <sha256> [--dry-run]}
SHA256=${2:?usage: update-tap.sh <version> <sha256> [--dry-run]}
MODE=${3:-}

if [ "$MODE" != --checksum-only ]; then
    case "${CASK_MACOS:-}" in
        sequoia|tahoe) ;;
        *) echo "error: a verified cask minimum (sequoia or tahoe) is required." >&2; exit 1 ;;
    esac
fi

CASK=$(cat <<EOF
# frozen_string_literal: true

cask "vidp" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/$REPO/releases/download/v#{version}/vidp.app.zip"
  name "Vidp"
  desc "Minimal keyboard-driven video player built on libmpv"
  homepage "https://vidplabs.github.io/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on arch: :arm64
  # Older Homebrew matches bare macOS symbols exactly.
  depends_on macos: (MacOSRequirement.respond_to?(:parse) ? :${CASK_MACOS:-} : ">= :${CASK_MACOS:-}")

  app "vidp.app"

  # Ad-hoc signed, not notarized, so Gatekeeper blocks the first launch.
  postflight_steps do
    run "/usr/bin/xattr",
        args:         ["-dr", "com.apple.quarantine", "{{appdir}}/vidp.app"],
        must_succeed: false
  end
end
EOF
)

if [ "$MODE" = "--dry-run" ]; then
    printf '%s\n' "$CASK"
    exit 0
fi

# Default to the clone path the .gitignore already excludes. TAP_DIR lets CI
# hand over an authenticated checkout instead of cloning one here.
TAP_DIR=${TAP_DIR:-$TAP}
CLONED=""
if [ ! -d "$TAP_DIR/.git" ]; then
    # rm -rf, not just clone: a leftover non-repo dir would make clone fail.
    rm -rf "$TAP_DIR"
    git clone "https://github.com/$TAP" "$TAP_DIR"
    CLONED=1
fi
# Also cleans the parent dir the clone path implies, so a mid-release failure
# doesn't leave an untracked dir in the repo root.
cleanup() {
    if [ -n "$CLONED" ]; then
        rm -rf "$TAP_DIR"
        rmdir "$(dirname "$TAP_DIR")" 2>/dev/null || true
    fi
    return 0
}
trap cleanup EXIT

if [ "$MODE" = --checksum-only ]; then
    UPDATED=$(python3 - "$TAP_DIR/Casks/vidp.rb" "$VERSION" "$SHA256" "$REPO" <<'PY'
import re
import sys
from pathlib import Path

path, version, checksum, repo = sys.argv[1:]
path = Path(path)
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or not re.fullmatch(r"[a-fA-F0-9]{64}", checksum):
    sys.exit("Invalid recovery version or checksum")
text = path.read_text()
versions = re.findall(r'^\s*version "([^"]+)"\s*$', text, re.MULTILINE)
urls = re.findall(r'^\s*url "([^"]+)"\s*$', text, re.MULTILINE)
root = f"https://github.com/{repo}/releases/download/"
allowed_urls = {root + 'v#{version}/vidp.app.zip', root + f'v{version}/vidp.app.zip'}
if versions != [version] or len(urls) != 1 or urls[0] not in allowed_urls:
    sys.exit("The cask does not point at the recovered release; refusing to change it")
pattern = r'(?m)^([ \t]*sha256 ")[0-9a-fA-F]{64}("[ \t]*)$'
matches = list(re.finditer(pattern, text))
if len(matches) != 1:
    sys.exit("Cannot identify a single cask checksum")
replacement = re.sub(pattern, lambda match: match[1] + checksum.lower() + match[2], text)
if replacement == text:
    print("false")
else:
    path.write_text(replacement)
    print("true")
PY
    )
    [ "$UPDATED" = true ] || { echo "Tap checksum already matches."; exit 0; }
else
    # The migration must land in the same commit as the Formula deletion, or
    # `brew upgrade` errors with "No available formula". Needs Homebrew >= 5.0.6.
    # Both already happened in 0.13.0, so this is a no-op on every release after.
    rm -rf "$TAP_DIR/Formula"
    printf '{\n  "vidp": "vidp"\n}\n' > "$TAP_DIR/tap_migrations.json"
    mkdir -p "$TAP_DIR/Casks"
    printf '%s\n' "$CASK" > "$TAP_DIR/Casks/vidp.rb"
fi

(
    cd "$TAP_DIR"
    BR="vidp-v$VERSION"
    git checkout -b "$BR"
    if [ "$MODE" = --checksum-only ]; then
        git add -- Casks/vidp.rb
    else
        git add -A
    fi
    git commit -m "vidp $VERSION"
    # Clear any branch a failed run left behind: a re-run for the same version
    # has a different commit, so a plain push would be rejected as
    # non-fast-forward.
    git push --quiet origin ":$BR" 2>/dev/null || true
    git push -u origin "$BR"
    # Keep the PR URL for status checks and recovery messages.
    TAP_PR_URL=$(gh pr create --base main --head "$BR" --title "vidp $VERSION" \
        --body "Releases vidp v$VERSION.")
    gh pr merge "$TAP_PR_URL" --auto --merge || {
        echo "error: could not queue the tap PR for auto-merge." >&2
        echo "       GitHub Release v$VERSION is published, but Homebrew is not updated." >&2
        echo "       Check auto-merge is enabled and inspect this PR:" >&2
        echo "         $TAP_PR_URL" >&2
        exit 1
    }

    for attempt in {1..60}; do
        STATE=$(gh pr view "$TAP_PR_URL" --json state --jq '.state')
        if [ "$STATE" = "MERGED" ]; then
            break
        elif [ "$STATE" = "CLOSED" ]; then
            echo "::error::Tap PR was closed without merging: $TAP_PR_URL" >&2
            exit 1
        fi
        echo "Waiting for tap PR CI and auto-merge (attempt $attempt/60)"
        sleep 30
    done

    STATE=$(gh pr view "$TAP_PR_URL" --json state --jq '.state')
    [ "$STATE" = "MERGED" ] || {
        echo "::error::Tap PR did not merge after waiting for CI: $TAP_PR_URL" >&2
        echo "       GitHub Release v$VERSION is already published; do not rerun the release workflow." >&2
        echo "       Fix the PR checks or auto-merge setting, then merge this PR to finish the tap update." >&2
        exit 1
    }

    # Auto-merge ignores --delete-branch, so remove the head ref after merge.
    if gh api "repos/$TAP/git/ref/heads/$BR" >/dev/null 2>&1; then
        gh api --method DELETE "repos/$TAP/git/refs/heads/$BR" || true
    fi
)

echo "Tap updated to vidp $VERSION"
