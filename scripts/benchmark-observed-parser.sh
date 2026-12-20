#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--gate" ]; }; then
    echo "Usage: $0 [--gate]" >&2
    exit 2
fi

cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc Library/Sources/VidpLibrary/MediaNameParser.swift \
    Library/Sources/VidpLibrary/LibraryMediaName.swift \
    scripts/parser-benchmark/main.swift -o "$work/benchmark"
"$work/benchmark" scripts/parser-benchmark/observed-filenames.json --observed "$@"
