#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: $0 /path/to/guessit [--full|--gate]" >&2
    exit 2
fi
fixtures="$(cd "$1" && pwd)/guessit/test"
scope=${2:---sample}
args=()
if [ "$scope" = "--sample" ]; then args=(--sample); fi
if [ "$scope" = "--gate" ]; then
    scope=--full
    args=(--gate)
fi
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ruby scripts/parser-benchmark/import-guessit.rb "$fixtures" "$scope" > "$work/rows.json"
swiftc Library/Sources/VidpLibrary/MediaNameParser.swift \
    Library/Sources/VidpLibrary/LibraryMediaName.swift \
    Library/Sources/VidpLibrary/LibraryLocalGrouping.swift \
    scripts/parser-benchmark/main.swift -o "$work/benchmark"
"$work/benchmark" "$work/rows.json" "${args[@]+"${args[@]}"}"
