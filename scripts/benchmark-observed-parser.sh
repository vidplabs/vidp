#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

for arg in "$@"; do
    case "$arg" in
        --gate|--grouping) ;;
        *) echo "Usage: $0 [--gate] [--grouping]" >&2; exit 2 ;;
    esac
done

cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc Library/Sources/VidpLibrary/MediaNameParser.swift \
    Library/Sources/VidpLibrary/LibraryMediaName.swift \
    Library/Sources/VidpLibrary/LibraryLocalGrouping.swift \
    scripts/parser-benchmark/main.swift -o "$work/benchmark"
"$work/benchmark" scripts/parser-benchmark/observed-filenames.json --observed "$@"
