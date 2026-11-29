#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail
WORK="${1:?missing scratch directory}"
mkdir -p "$WORK/tools"
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 120 --output "$WORK/sparkle.tar.xz" \
    https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz
printf '%s  %s\n' \
    '1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27' \
    "$WORK/sparkle.tar.xz" | shasum -a 256 --check
tar -xf "$WORK/sparkle.tar.xz" -C "$WORK/tools"
