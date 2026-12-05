#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail
VERIFIER="${1:?missing appcast verifier}"
: "${TAP_CASK:?missing Homebrew cask path}"

fail() {
    printf '::error::%s\n' "$*" >&2
    exit 1
}

# shellcheck source=scripts/release-version.sh
source "$(dirname "${BASH_SOURCE[0]}")/release-version.sh"
valid_release_version "$VERSION" ||
    fail "Use an exact MAJOR.MINOR.PATCH version without leading zeroes."
[[ "$TESTED_SHA" =~ ^[0-9a-f]{64}$ ]] ||
    fail "Enter the SHA-256 of the ZIP used in the smoke test."

TAG="v$VERSION"
REF="refs/tags/$TAG"
API="repos/$GITHUB_REPOSITORY/releases"
ROOT="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/releases"
ZIP=vidp.app.zip
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

release() { gh api "$API/tags/$TAG"; }
latest() { gh api "$API/latest" --jq '.tag_name'; }
tag_commit() {
    git ls-remote origin "$REF" "$REF^{}" | awk -v ref="$REF" '
        $2 == ref { direct = $1 }
        $2 == ref "^{}" { peeled = $1 }
        END { print (peeled ? peeled : direct) }
    '
}
snapshot() {
    jq -ce '{id, tag_name, assets: [.assets[] |
        {id, name, size, state, digest}] | sort_by(.name)}'
}

RELEASE=$(release)
jq -e --arg tag "$TAG" '.draft == false and .tag_name == $tag' <<< "$RELEASE" >/dev/null ||
    fail "The exact tag must have a published prerelease, not a draft."
PRERELEASE=$(jq -er '.prerelease | tostring' <<< "$RELEASE")
SNAPSHOT=$(snapshot <<< "$RELEASE")
EXPECTED_BODY=$(jq -c '.body' <<< "$RELEASE")
# The receipt is written in the same PATCH that clears prerelease. A stable
# non-Latest release must carry the receipt for this exact tested archive.
RECEIPT="<!-- vidp-promoted-zip-sha256: $TESTED_SHA -->"
RECORDED_PROMOTION=$(jq -r '.body' <<< "$RELEASE" |
    sed -nE '/^<!-- vidp-promoted-zip-sha256: [0-9a-f]{64} -->$/p')
if [ "$PRERELEASE" = true ]; then
    [ -z "$RECORDED_PROMOTION" ] || fail "The prerelease already has a promotion receipt."
elif [ "$RECORDED_PROMOTION" != "$RECEIPT" ]; then
    fail "This stable release has no matching promotion receipt."
fi
BUILD_SHA=$(tag_commit)
RECORDED_SHA=$(jq -r '.body' <<< "$RELEASE" |
    sed -nE 's/^<!-- vidp-build-commit: ([0-9a-f]{40}) -->$/\1/p')
if ! [[ "$BUILD_SHA" =~ ^[0-9a-f]{40}$ ]] ||
   [ "$RECORDED_SHA" != "$BUILD_SHA" ] ||
   ! git merge-base --is-ancestor "$BUILD_SHA" HEAD; then
    fail "The staged tag no longer matches its recorded build commit on main."
fi

# Require a complete signed release, including its corresponding source
# assets. Download and verify the exact bytes instead of rebuilding.
ASSETS=("$ZIP" "$ZIP.sha256" appcast.xml SOURCES.txt SOURCE-RECIPES.zip)
PATTERNS=()
for asset in "${ASSETS[@]}"; do PATTERNS+=(--pattern "$asset"); done
gh release download "$TAG" --repo "$GITHUB_REPOSITORY" --dir "$WORK" "${PATTERNS[@]}"
for asset in "${ASSETS[@]}"; do
    [ -s "$WORK/$asset" ] || fail "Missing staged asset: $asset."
    digest=$(shasum -a 256 "$WORK/$asset" | awk '{print $1}')
    jq -e --arg name "$asset" --arg digest "sha256:$digest" '
        [.assets[] | select(.name == $name and .state == "uploaded" and .digest == $digest)] |
        length == 1
    ' <<< "$RELEASE" >/dev/null || fail "Staged asset does not match GitHub metadata: $asset."
done

if [ "$(shasum -a 256 "$WORK/$ZIP" | awk '{print $1}')" != "$TESTED_SHA" ] ||
   ! printf '%s  %s\n' "$TESTED_SHA" "$ZIP" | cmp -s - "$WORK/$ZIP.sha256"; then
    fail "The staged ZIP does not match the tested checksum."
fi
for asset in SOURCES.txt SOURCE-RECIPES.zip; do
    unzip -p "$WORK/$ZIP" "vidp.app/Contents/Resources/$asset" |
        cmp -s - "$WORK/$asset" || fail "The staged $asset does not match the bundle."
done
unzip -p "$WORK/$ZIP" vidp.app/Contents/Info.plist > "$WORK/Info.plist"
PUBLIC_KEY=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Info.plist)
[ "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$WORK/Info.plist")" = "$PUBLIC_KEY" ] ||
    fail "The staged ZIP does not use the app's configured Sparkle key."
"$VERIFIER" "$WORK/appcast.xml" "$WORK/$ZIP" "$ROOT/download/$TAG/$ZIP" \
    "$VERSION" "$WORK/Info.plist" "$ROOT/latest/download/appcast.xml"

# The release archive has already passed checksum and signature validation.
MINIMUM=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$WORK/Info.plist") ||
    fail "The staged ZIP does not declare a minimum macOS version."
case "$MINIMUM" in
    15.0) CASK_MACOS=sequoia ;;
    26.0) CASK_MACOS=tahoe ;;
    *) fail "Unsupported macOS minimum for the Homebrew cask: $MINIMUM." ;;
esac

# Compare numeric versions against all stable releases, not their dates or
# string order. Do not let a backfill replace a newer feed or tap.
STABLE=$(gh api --paginate "$API?per_page=100" \
    --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name')
CASK_EXISTS=false
CURRENT=
CURRENT_SHA=
if [ -e "$TAP_CASK" ] || [ -L "$TAP_CASK" ]; then
    [ -f "$TAP_CASK" ] || fail "Homebrew's cask path is not a regular file."
    CASK_EXISTS=true
    CURRENT=$(awk -F '"' '$1 ~ /^[[:space:]]*version[[:space:]]*$/ { print $2 }' "$TAP_CASK")
    CURRENT_SHA=$(awk -F '"' '$1 ~ /^[[:space:]]*sha256[[:space:]]*$/ { print $2 }' "$TAP_CASK")
fi
DECISION=$(python3 - "$TAG" "$CURRENT" "$TESTED_SHA" "$CURRENT_SHA" "$STABLE" "$CASK_EXISTS" <<'PY'
import re
import sys

tag, current, digest, current_digest, stable, cask_exists = sys.argv[1:]

def version(text):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", text):
        sys.exit(f"Cannot compare release version: {text!r}")
    return tuple(map(int, text.split(".")))

candidate = version(tag[1:])
published = stable.splitlines()
if any(not item.startswith("v") or version(item[1:]) >= candidate
       for item in published if item != tag):
    sys.exit("Cannot promote over a same-version or newer stable release.")
if cask_exists == "false":
    print("advance")
    sys.exit(0)
tap = version(current)
if tap > candidate:
    sys.exit("Cannot promote over a newer Homebrew version.")
if not re.fullmatch(r"[0-9a-fA-F]{64}", current_digest):
    sys.exit("Cannot read Homebrew's current checksum.")
print("advance" if tap < candidate else "skip" if current_digest.lower() == digest else "refresh")
PY
)

# A formula-only tap might not even have a Casks directory yet.
TAP_BASE=$(git -C "$(dirname "$(dirname "$TAP_CASK")")" rev-parse HEAD)
if [ "$DECISION" != skip ]; then
    [ -n "$TAP_TOKEN" ] && [ "$(GH_TOKEN=$TAP_TOKEN gh api repos/vidplabs/homebrew-vidp --jq '.permissions.push')" = true ] ||
        fail "Homebrew write access is required before promotion."
fi

BEFORE=$(release)
[ "$(snapshot <<< "$BEFORE")" = "$SNAPSHOT" ] &&
    [ "$(jq -c '.body' <<< "$BEFORE")" = "$EXPECTED_BODY" ] &&
    [ "$(jq -r '.prerelease' <<< "$BEFORE")" = "$PRERELEASE" ] &&
    [ "$(jq -r '.draft' <<< "$BEFORE")" = false ] &&
    [ "$(tag_commit)" = "$BUILD_SHA" ] || fail "The staged release changed during verification."
if [ "$PRERELEASE" = true ] || [ "$(latest)" != "$TAG" ]; then
    if [ "$PRERELEASE" = true ]; then
        EXPECTED_BODY=$(jq -c --arg receipt "$RECEIPT" '.body + "\n\n" + $receipt' <<< "$BEFORE")
    fi
    # Edit the verified release ID, not whatever now happens to use its tag.
    ID=$(jq -er '.id | numbers' <<< "$BEFORE")
    jq -n --argjson body "$EXPECTED_BODY" '{prerelease: false, make_latest: "true", body: $body}' |
        gh api --method PATCH "$API/$ID" --input - >/dev/null
fi

# GitHub can take a moment to reflect the new Latest. Keep Homebrew untouched
# unless Latest actually serves this exact release and its assets.
for attempt in 1 2 3 4 5; do
    if [ "$(latest)" = "$TAG" ]; then break; fi
    if [ "$attempt" -eq 5 ]; then fail "GitHub Latest did not advance to $TAG."; fi
    sleep 3
done
AFTER=$(release)
[ "$(snapshot <<< "$AFTER")" = "$SNAPSHOT" ] &&
    [ "$(jq -c '.body' <<< "$AFTER")" = "$EXPECTED_BODY" ] &&
    [ "$(jq -r '.prerelease' <<< "$AFTER")" = false ] &&
    [ "$(jq -r '.draft' <<< "$AFTER")" = false ] &&
    [ "$(tag_commit)" = "$BUILD_SHA" ] || fail "Latest does not match the tested release."
printf 'tap=%s\nsha=%s\ntap_base=%s\n' "$DECISION" "$TESTED_SHA" "$TAP_BASE" >> "$GITHUB_OUTPUT"
printf 'cask_macos=%s\n' "$CASK_MACOS" >> "$GITHUB_OUTPUT"
