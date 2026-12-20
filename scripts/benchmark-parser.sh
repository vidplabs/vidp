#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 /path/to/guessit" >&2
    exit 2
fi
fixtures="$(cd "$1" && pwd)/guessit/test"
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ruby scripts/parser-benchmark/import-guessit.rb "$fixtures" > "$work/rows.json"
swiftc Library/Sources/VidpLibrary/MediaNameParser.swift \
    Library/Sources/VidpLibrary/LibraryMediaName.swift \
    scripts/parser-benchmark/main.swift -o "$work/benchmark"
"$work/benchmark" "$work/rows.json"
