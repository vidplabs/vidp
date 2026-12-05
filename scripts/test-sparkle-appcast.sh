#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail
BUNDLE="${1:?missing .app bundle}"
GENERATOR="${2:?missing generate_appcast executable}"
VERIFIER="${3:?missing appcast verifier executable}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
umask 077
mkdir "$WORK/input"
ditto "$BUNDLE" "$WORK/vidp.app"
PLIST="$WORK/vidp.app/Contents/Info.plist"
VERSION=999.0.1
ROOT=https://example.invalid/releases
FEED="$ROOT/latest/download/appcast.xml"
PREFIX="$ROOT/download/v$VERSION/"
ZIP="$WORK/input/vidp.app.zip"
APPCAST="$WORK/input/appcast.xml"

# This key exists only for this fixture; never use the release key in preflight.
cat > "$WORK/key.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
let keyFile = URL(fileURLWithPath: CommandLine.arguments[1])
try key.rawRepresentation.base64EncodedString().write(to: keyFile, atomically: true, encoding: .utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
PUB=$(swift "$WORK/key.swift" "$WORK/key")
plutil -replace CFBundleVersion -string "$VERSION" "$PLIST"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -replace SUPublicEDKey -string "$PUB" "$PLIST"
plutil -replace SUFeedURL -string "$FEED" "$PLIST"
plutil -replace SUVerifyUpdateBeforeExtraction -bool YES "$PLIST"
codesign --force --sign - "$WORK/vidp.app"
codesign --verify --deep --strict "$WORK/vidp.app"
ditto -c -k --keepParent "$WORK/vidp.app" "$ZIP"
"$GENERATOR" --ed-key-file - --maximum-deltas 0 --download-url-prefix "$PREFIX" "$WORK/input" < "$WORK/key"
rm -f "$WORK/key"
"$VERIFIER" "$APPCAST" "$ZIP" "${PREFIX}vidp.app.zip" "$VERSION" "$PLIST" "$FEED"

MINIMUM=$(plutil -extract LSMinimumSystemVersion raw "$PLIST")
plutil -replace LSMinimumSystemVersion -string 99.0 "$PLIST"
if "$VERIFIER" "$APPCAST" "$ZIP" "${PREFIX}vidp.app.zip" "$VERSION" "$PLIST" "$FEED" 2>/dev/null; then
    echo "error: appcast verifier accepted a mismatched minimum macOS version" >&2
    exit 1
fi
plutil -replace LSMinimumSystemVersion -string "$MINIMUM" "$PLIST"

cp "$ZIP" "$WORK/tampered.zip"
printf 'X' | dd of="$WORK/tampered.zip" bs=1 seek=0 conv=notrunc 2>/dev/null
if "$VERIFIER" "$APPCAST" "$WORK/tampered.zip" "${PREFIX}vidp.app.zip" "$VERSION" "$PLIST" "$FEED" 2>/dev/null; then
    echo "error: appcast verifier accepted a tampered archive" >&2
    exit 1
fi
plutil -replace SUPublicEDKey -string 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' "$PLIST"
if "$VERIFIER" "$APPCAST" "$ZIP" "${PREFIX}vidp.app.zip" "$VERSION" "$PLIST" "$FEED" 2>/dev/null; then
    echo "error: appcast verifier accepted the wrong key" >&2
    exit 1
fi
echo "Sparkle appcast: valid archive accepted; tampered archive and wrong key rejected."
