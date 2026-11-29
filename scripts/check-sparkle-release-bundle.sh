#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail
BUNDLE="${1:?missing app bundle}"
FEED="${2:?missing expected appcast URL}"
python3 - "$BUNDLE" "$FEED" <<'PY'
import base64
import binascii
from pathlib import Path
import plistlib
import sys

app, feed = Path(sys.argv[1]), sys.argv[2]
try:
    with (app / "Contents/Info.plist").open("rb") as plist:
        info = plistlib.load(plist)
    key = base64.b64decode(info.get("SUPublicEDKey", ""), validate=True)
    ready = (
        len(key) == 32
        and info.get("SUFeedURL") == feed
        and info.get("SUVerifyUpdateBeforeExtraction") is True
        and (app / "Contents/Frameworks/Sparkle.framework/Sparkle").is_file()
    )
except (OSError, ValueError, TypeError, binascii.Error):
    ready = False
if not ready:
    sys.exit("Sparkle isn't ready in the built app: expected feed, public key, verification enabled, and embedded framework.")
PY
