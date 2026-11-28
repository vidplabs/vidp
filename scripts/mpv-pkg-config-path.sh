#!/bin/bash
# Prints a PKG_CONFIG_PATH that covers Homebrew's mpv and all of its
# dependencies, including keg-only ones such as libarchive.
#
# mpv.pc lists those dependencies in Requires.private. Since pkgconf 3.0.11,
# `pkg-config --cflags mpv` fails when any of them cannot be found, and
# Homebrew keeps keg-only .pc files out of its default search path.
# Without this, SwiftPM reports "'mpv/client.h' file not found".
#
# Usage: export PKG_CONFIG_PATH="$(scripts/mpv-pkg-config-path.sh)"
set -euo pipefail

BREW_PREFIX="${HOMEBREW_PREFIX:-$(brew --prefix 2>/dev/null || echo /opt/homebrew)}"

paths=""
for formula in mpv $(brew deps mpv 2>/dev/null || true); do
    for sub in lib/pkgconfig share/pkgconfig; do
        dir="$BREW_PREFIX/opt/$formula/$sub"
        if [ -d "$dir" ]; then
            paths="${paths:+$paths:}$dir"
        fi
    done
done

echo "${paths}${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
