#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

app=$(cd "${1:?usage: smoke-macos15-bundle.sh PATH.app}" && pwd -P)
executable="$app/Contents/MacOS/vidp"
host=$(sw_vers -productVersion)
[[ "$host" == 15.* && "$(uname -m)" == arm64 ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")" == 15.0 ]]
codesign --verify --deep --strict "$app"

inventory=$(mktemp)
trap 'rm -f "$inventory"' EXIT
find "$app/Contents" -type f -print0 > "$inventory"
checked=0
incompatible=0
while IFS= read -r -d '' binary; do
    kind=$(file -b "$binary")
    [[ "$kind" == Mach-O* ]] || continue
    checked=$((checked + 1))
    if ! metadata=$(xcrun vtool -arch arm64 -show-build "$binary" 2>&1); then
        echo "::error::No readable arm64 build metadata for ${binary#"$app/"}"
        printf '%s\n' "$metadata"
        incompatible=1
        continue
    fi
    minimums=$(awk '
        $1 == "cmd" { platform = ""; legacy = ($2 == "LC_VERSION_MIN_MACOSX") }
        $1 == "platform" { platform = $2 }
        $1 == "minos" && (platform == "MACOS" || platform == "1") { print $2 }
        $1 == "version" && legacy { print $2 }
    ' <<< "$metadata")
    if ! awk '
        /^[0-9]+(\.[0-9]+){0,2}$/ {
            seen = 1
            split($0, n, ".")
            if (n[1] > 15 || (n[1] == 15 && (n[2] > 0 || n[3] > 0))) bad = 1
            next
        }
        { bad = 1 }
        END { exit (!seen || bad) }
    ' <<< "$minimums"; then
        echo "::error::${binary#"$app/"} requires a macOS minimum other than 15.0 or earlier (found: ${minimums:-unknown})"
        incompatible=1
    else
        echo "${binary#"$app/"}: macOS minimum $minimums"
    fi
done < "$inventory"
[[ "$checked" -gt 0 && "$incompatible" -eq 0 ]]

# Open the bundle through Launch Services, like opening it in Finder.
# Match the exact executable path so an unrelated Vidp process cannot pass.
find_bundle_pid() {
    ps -ww -ax -o pid= -o command= | awk -v exe="$executable" '
        { pid = $1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "") }
        $0 == exe || index($0, exe " ") == 1 { if (!found++) print pid }
    '
}

if [[ -n "$(find_bundle_pid)" ]]; then
    echo "::error::The smoke-test bundle is already running"
    exit 1
fi
pid=''
cleanup() {
    if [[ -n "$pid" && "$(find_bundle_pid)" == "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
    fi
    rm -f "$inventory"
}
trap cleanup EXIT
if ! /usr/bin/open -n -g "$app"; then
    echo "::error::Launch Services could not open Vidp on macOS $host"
    exit 1
fi
for (( tick = 0; tick < 15; tick++ )); do
    pid=$(find_bundle_pid)
    [[ -z "$pid" ]] || break
    sleep 1
done
if [[ -z "$pid" ]]; then
    echo "::error::Launch Services did not start the expected Vidp bundle on macOS $host"
    exit 1
fi
for (( tick = 0; tick < 8; tick++ )); do
    sleep 1
    if [[ "$(find_bundle_pid)" != "$pid" ]]; then
        echo "::error::Vidp exited during launch on macOS $host"
        exit 1
    fi
done
echo "Launch Services opened Vidp (PID $pid), which stayed running for 8 seconds on macOS $host after checking $checked Mach-O files."
