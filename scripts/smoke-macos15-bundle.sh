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

# Start the bundled executable on the hosted GUI session. This exercises
# dyld and initial AppKit setup; it does not stand in for a playback test.
launch_log=$(mktemp)
"$executable" > "$launch_log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -f "$inventory" "$launch_log"' EXIT
for (( tick = 0; tick < 8; tick++ )); do
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null; then
        cat "$launch_log"
        echo "::error::Vidp exited during launch on macOS $host"
        exit 1
    fi
done
echo "Vidp stayed running for 8 seconds on macOS $host after checking $checked Mach-O files."
