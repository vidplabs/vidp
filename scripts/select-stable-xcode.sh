#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Hosted runner images give stable Xcode bundles a numeric name. Ignore
# unsuffixed Xcode.app (the runner default) and beta/RC bundle names.
set -euo pipefail

DEVELOPER_DIR=$(python3 - "${1:-/Applications}" <<'PYSEL'
import re
import sys
from pathlib import Path

candidates = []
for path in Path(sys.argv[1]).glob("Xcode_*.app"):
    match = re.fullmatch(r"Xcode_(\d+(?:\.\d+){0,2})\.app", path.name)
    developer = path / "Contents/Developer"
    if match and (developer / "usr/bin/xcodebuild").is_file():
        version = tuple(int(field) for field in match[1].split("."))
        candidates.append((version + (0,) * (3 - len(version)), str(developer)))
if not candidates:
    sys.exit("No stable versioned Xcode installation found on this runner")
print(max(candidates)[1])
PYSEL
)
export DEVELOPER_DIR
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
printf 'DEVELOPER_DIR=%s\n' "$DEVELOPER_DIR" >> "${GITHUB_ENV:?GITHUB_ENV is required}"
