#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '# Bundled versions\nmpv 1.10\nffmpeg 8.0_1\n' > "$tmp/versions"
validate() { /usr/bin/awk -f scripts/validate-release-sources.awk "$tmp/versions" "$tmp/index"; }
reject() {
    if validate >/dev/null; then
        echo "Validator accepted $1" >&2
        exit 1
    fi
}
printf 'mpv\t1.10\thttps://example.org/src/mpv.tar.gz\nffmpeg\t8.0_1\thttps://example.org/src/ffmpeg.tar.gz\n' > "$tmp/valid"
cp "$tmp/valid" "$tmp/index"
validate > "$tmp/notes"
grep -Fxq -- '- mpv 1.10: <https://example.org/src/mpv.tar.gz>' "$tmp/notes"
grep -Fxq -- '- ffmpeg 8.0_1: <https://example.org/src/ffmpeg.tar.gz>' "$tmp/notes"
sed 's/1\.10/1.1/' "$tmp/valid" > "$tmp/index"
reject 'a numerically equal but textually different version'
sed 's/https:/http:/' "$tmp/valid" > "$tmp/index"
reject 'a non-HTTPS URL'
sed 's/example\.org/example.org:8443/' "$tmp/valid" > "$tmp/index"
validate > "$tmp/notes"
grep -Fxq -- '- mpv 1.10: <https://example.org:8443/src/mpv.tar.gz>' "$tmp/notes"
for authority in 'example.org:bad' 'example.org:' 'example.org:65536' 'example.org:0' \
    '-example.org' 'example..org' 'user@example.org' 'example.org?bad'; do
    sed "s/example\\.org/$authority/" "$tmp/valid" > "$tmp/index"
    reject "the malformed authority $authority"
done
head -n 1 "$tmp/valid" > "$tmp/index"
reject 'an incomplete source index'
{ cat "$tmp/valid"; head -n 1 "$tmp/valid"; } > "$tmp/index"
reject 'a duplicate component'
echo "Release-source validation checks passed."
