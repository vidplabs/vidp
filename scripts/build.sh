#!/bin/bash
# Builds vidp.app — minimal libmpv-based video player.
set -euo pipefail
cd "$(dirname "$0")/.."

MPV_PREFIX="${MPV_PREFIX:-$(brew --prefix mpv 2>/dev/null || echo /opt/homebrew/opt/mpv)}"
export PKG_CONFIG_PATH="$MPV_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
# mpv.pc needs its keg-only dependencies (libarchive) on the path too.
export PKG_CONFIG_PATH="$(scripts/mpv-pkg-config-path.sh)"
if [ ! -f "$MPV_PREFIX/lib/libmpv.dylib" ]; then
    echo "error: libmpv not found. Run: brew install mpv" >&2
    exit 1
fi

APP=${VIDP_APP_BUNDLE:-vidp.app}
APP_NAME_PATTERN='^[[:alnum:]][[:alnum:] ._-]*\.app$'
[[ "$APP" =~ $APP_NAME_PATTERN ]] || {
    echo "error: bundle must be a simple .app filename" >&2; exit 1; }
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Build before reading the output path.
swift build -c release
BIN_DIR=$(swift build -c release --show-bin-path)
cp "$BIN_DIR/Vidp" "$APP/Contents/MacOS/vidp"

cp Info.plist "$APP/Contents/"

# App icon is prebuilt (iconutil can't run inside the Homebrew sandbox).
# The Release workflow regenerates it on every run; to rebuild it by hand:
# ./scripts/make-icns.sh (on your Mac, then commit it).
if [ ! -f resources/vidp.icns ]; then
    echo "error: resources/vidp.icns missing. Run ./scripts/make-icns.sh on your Mac and commit it." >&2
    exit 1
fi
cp resources/vidp.icns "$APP/Contents/Resources/vidp.icns"

# License terms must travel with the distribution, and release builds copy
# libmpv/FFmpeg into the bundle -- so ship the notices and each bundled
# library's own licence files inside it.
mkdir -p "$APP/Contents/Resources/licenses"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp LICENSES.md "$APP/Contents/Resources/LICENSES.md"
cp SOURCE-OFFER.md "$APP/Contents/Resources/SOURCE-OFFER.md"
cp licenses/GPL-3.0-or-later.txt "$APP/Contents/Resources/licenses/GPL-3.0-or-later.txt"
cp licenses/LGPL-2.1-or-later.txt "$APP/Contents/Resources/licenses/LGPL-2.1-or-later.txt"

# SwiftPM supplies the statically linked engine. Ship its licence and any upstream notice.
VINGINE_CHECKOUT=.build/checkouts/vingine
VINGINE_NOTICES="$APP/Contents/Resources/licenses/vingine"
mkdir -p "$VINGINE_NOTICES"
cp "$VINGINE_CHECKOUT/LICENSE" "$VINGINE_NOTICES/LICENSE"
if [ -f "$VINGINE_CHECKOUT/NOTICE" ]; then
    cp "$VINGINE_CHECKOUT/NOTICE" "$VINGINE_NOTICES/NOTICE"
fi
git -C "$VINGINE_CHECKOUT" rev-parse HEAD > "$VINGINE_NOTICES/REVISION"

# The player now links GRDB. Ship its notice and SwiftPM privacy manifest.
GRDB_CHECKOUT=.build/checkouts/GRDB.swift
GRDB_NOTICES="$APP/Contents/Resources/licenses/grdb"
GRDB_RESOURCES="$BIN_DIR/GRDB_GRDB.bundle"
mkdir -p "$GRDB_NOTICES"
cp "$GRDB_CHECKOUT/LICENSE" "$GRDB_NOTICES/LICENSE"
git -C "$GRDB_CHECKOUT" rev-parse HEAD > "$GRDB_NOTICES/REVISION"
ditto "$GRDB_RESOURCES" "$APP/Contents/Resources/GRDB_GRDB.bundle"

# Bundle the libmpv closure so the app is self-contained. The cask ships a
# prebuilt binary, and a binary still linked to /opt/homebrew/... only launches
# on the machine that built it — so without this, `brew install vidp` would
# need a separate `brew install mpv` and would break on every other Mac.
FRAMEWORKS="$APP/Contents/Frameworks"
mkdir -p "$FRAMEWORKS"

# SwiftPM links Sparkle but does not embed it when building this executable.
SPARKLE_ARTIFACT=.build/artifacts/sparkle/Sparkle
SPARKLE="$FRAMEWORKS/Sparkle.framework"
SPARKLE_SOURCE="$SPARKLE_ARTIFACT/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [ ! -f "$SPARKLE_SOURCE/Sparkle" ] || [ ! -s "$SPARKLE_ARTIFACT/LICENSE" ]; then
    echo "error: SwiftPM Sparkle framework or licence not found" >&2
    exit 1
fi
# Keep the framework's versioned symlinks and nested code intact.
ditto "$SPARKLE_SOURCE" "$SPARKLE"
mkdir -p "$APP/Contents/Resources/licenses/sparkle"
cp "$SPARKLE_ARTIFACT/LICENSE" "$APP/Contents/Resources/licenses/sparkle/LICENSE"

# Collect each bundled library's licence files from its Homebrew package root
# and record the resolved versions, so the notices and source offer travel
# with the app.
PKGS=$(mktemp)
BUNDLED_DYLIBS=$(mktemp)
copy_licenses() {
    local dep=$1 root pkg
    root=$(dirname "$(dirname "$dep")")
    [ -d "$root" ] || return 0
    printf '%s\n' "$root" >> "$PKGS"
    case "$root" in
        */Cellar/*) pkg=$(basename "$(dirname "$root")") ;;
        *) pkg=$(basename "$root") ;;
    esac
    mkdir -p "$APP/Contents/Resources/licenses/$pkg"
    # shortcut: only root-level licence files are copied; if a Homebrew package
    # starts nesting its licence in a subdirectory, extend this find.
    find -L "$root" -maxdepth 1 -type f \
        \( -iname 'COPYING*' -o -iname 'COPYRIGHT*' -o -iname '*LICENCE*' \
           -o -iname '*LICENSE*' -o -iname 'NOTICE*' -o -iname 'LGPL*' \
           -o -iname 'GPL*' -o -iname 'MIT*' -o -iname 'BSD*' \
           -o -iname 'ISC*' -o -iname 'APACHE*' -o -iname 'ZLIB*' \
           -o -iname 'MPL*' \) ! -iname '*.cfg' \
        2>/dev/null | while read -r f; do
            cp -L "$f" "$APP/Contents/Resources/licenses/$pkg/" 2>/dev/null || true
        done || true
}

# libmpv alone pulls in ~47 more non-system dylibs (ffmpeg, libplacebo, x264,
# x265, rubberband, ...), so this has to recurse rather than copy one.
#
# The queue holds each dylib's path in the Cellar, not its copy in the bundle:
# a dependency recorded as @rpath/X (brotli does this for libbrotlicommon) has
# no absolute path to copy, but it ships beside its parent, so the parent's own
# directory is what resolves it. Queueing the bundle copy instead resolved
# @rpath against Contents/Frameworks and silently dropped the dylib.
QUEUE=$(mktemp)
trap 'rm -f "$QUEUE" "$QUEUE.next" "$PKGS" "$PKGS.versions" "$BUNDLED_DYLIBS"' EXIT
printf '%s\n' "$APP/Contents/MacOS/vidp" > "$QUEUE"
while [ -s "$QUEUE" ]; do
    : > "$QUEUE.next"
    while read -r cur; do
        otool -L "$cur" 2>/dev/null | tail -n +2 | awk '{print $1}' | while read -r dep; do
            case "$dep" in /System/* | /usr/lib/* | @rpath/Sparkle.framework/*) continue ;; esac
            case "$dep" in @rpath/*) dep="$(dirname "$cur")/${dep#@rpath/}" ;; esac
            [ -e "$dep" ] || { echo "warning: missing $dep, skipping" >&2; continue; }
            # Keep the symlink's own name (libavcodec.63.dylib) rather than the
            # versioned Cellar name — it's what LC_LOAD_DYLIB records, so the
            # -change below matches without a second lookup.
            name=$(basename "$dep")
            [ -f "$FRAMEWORKS/$name" ] && continue
            cp -L "$dep" "$FRAMEWORKS/$name"
            printf '%s\n' "$dep" >> "$BUNDLED_DYLIBS"
            copy_licenses "$dep"
            printf '%s\n' "$dep" >> "$QUEUE.next"
        done
    done < "$QUEUE"
    mv "$QUEUE.next" "$QUEUE"
done

# Record the resolved package versions so SOURCE-OFFER.md can identify the
# exact corresponding source for a release.
if [ -n "${VIDP_RELEASE_TAG:-}" ] || [ "${VIDP_WRITE_SOURCE_MANIFEST:-0}" = 1 ]; then
    # CI and releases share the same closed-world inventory: no guessed versions.
    SOURCE_ARGS=()
    if [ -n "${VIDP_RELEASE_TAG:-}${VIDP_RELEASE_REPO_URL:-}" ]; then
        : "${VIDP_RELEASE_TAG:?missing release tag}" "${VIDP_RELEASE_REPO_URL:?missing release repository URL}"
        [[ "$VIDP_RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$VIDP_RELEASE_REPO_URL" =~ ^https://[A-Za-z0-9./_-]+$ ]] || {
            echo "error: invalid release tag or repository URL" >&2; exit 1; }
        SOURCE_ARGS+=(--release-resources "$APP/Contents/Resources")
    fi
    VIDP_BUILD_SHA="$(git rev-parse HEAD)" python3 scripts/source-manifest.py "$BUNDLED_DYLIBS" \
        "$APP/Contents/Resources/licenses/VERSIONS.txt" ${SOURCE_ARGS[@]+"${SOURCE_ARGS[@]}"} \
        > "$APP/Contents/Resources/SOURCES.txt"
else
    brew list --versions > "$PKGS.versions" 2>/dev/null || true
    {
        printf '%s\n' "# Bundled library versions (resolved by Homebrew at build time)"
        sort -u "$PKGS" | while read -r root; do
            case "$root" in
                */Cellar/*) pkg=$(basename "$(dirname "$root")"); version=$(basename "$root") ;;
                *) pkg=$(basename "$root"); version=$(basename "$(readlink "$root" 2>/dev/null || true)") ;;
            esac
            # Fall back to the newest installed keg if the package root is not a
            # versioned Cellar path or a Homebrew opt symlink.
            [ -n "$version" ] || version=$(awk -v p="$pkg" '$1 == p {print $NF}' "$PKGS.versions")
            if [ -n "$version" ]; then
                printf '%s %s\n' "$pkg" "$version"
            fi
        done | sort -u
    } > "$APP/Contents/Resources/licenses/VERSIONS.txt"

fi

# Repoint every recorded reference at the bundled copy. Match on the literal
# string in LC_LOAD_DYLIB, not the symlink target, or the rewrite silently no-ops.
for f in "$FRAMEWORKS"/*.dylib "$APP/Contents/MacOS/vidp"; do
    while read -r dep; do
        case "$dep" in /System/* | /usr/lib/* | @rpath/Sparkle.framework/*) continue ;; esac
        install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f" 2>/dev/null || true
    done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
    case "$f" in *.dylib) install_name_tool -id "@rpath/$(basename "$f")" "$f" ;; esac
done

# The packaged executable must resolve Sparkle and the rewritten dylibs
# in Contents/Frameworks, not through SwiftPM's build or Homebrew directories.
BIN="$APP/Contents/MacOS/vidp"
APP_RPATH='@executable_path/../Frameworks'
RPATHS=$(otool -l "$BIN" | awk '/cmd LC_RPATH$/ {
    getline; getline
    sub(/^[[:space:]]*path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print
}')
while IFS= read -r rpath; do
    case "$rpath" in /*) install_name_tool -delete_rpath "$rpath" "$BIN" ;; esac
done <<< "$RPATHS"
if ! grep -Fxq "$APP_RPATH" <<< "$RPATHS"; then
    install_name_tool -add_rpath "$APP_RPATH" "$BIN"
fi
SPARKLE_LINK=$(otool -L "$BIN" | awk '$1 ~ /^@rpath\/Sparkle\.framework\// { print $1 }')
[ -n "$SPARKLE_LINK" ] && [ -f "$FRAMEWORKS/${SPARKLE_LINK#@rpath/}" ] || {
    echo "error: Vidp does not link to its embedded Sparkle framework" >&2; exit 1; }
otool -L "$BIN" "$FRAMEWORKS"/*.dylib | awk '$1 ~ /^@rpath\// { print $1 }' | sort -u |
    while IFS= read -r dep; do
        [ -f "$FRAMEWORKS/${dep#@rpath/}" ] || {
            echo "error: unresolved bundled dependency $dep" >&2; exit 1; }
    done

# Fail loudly rather than shipping a binary that only runs on the build machine.
if otool -L "$APP/Contents/MacOS/vidp" "$FRAMEWORKS"/*.dylib | grep -q "/opt/homebrew/"; then
    echo "error: unbundled Homebrew paths remain in the dylib closure" >&2
    otool -L "$APP/Contents/MacOS/vidp" "$FRAMEWORKS"/*.dylib | grep "/opt/homebrew/" >&2
    exit 1
fi

# Add release-specific source directions to both notices before signing.
# Local builds without release metadata keep the tracked notices unchanged.
if [ -n "${VIDP_RELEASE_TAG:-}" ]; then
    SOURCE_NOTES="$APP/Contents/Resources/COMPONENT-SOURCES.md"
    BUILD_SHA=$(git rev-parse HEAD)
    [ -s "$SOURCE_NOTES" ] && [ -s "$APP/Contents/Resources/SOURCE-RECIPES.zip" ] || {
        echo "error: release source evidence is incomplete" >&2; exit 1; }

    for notice in SOURCE-OFFER.md LICENSES.md; do
        dest="$APP/Contents/Resources/$notice"
        printf '\n' >> "$dest"
        cat "$SOURCE_NOTES" >> "$dest"
        grep -Fq "$VIDP_RELEASE_REPO_URL/tree/$BUILD_SHA" "$dest"
        grep -Fq "$VIDP_RELEASE_REPO_URL/releases/tag/$VIDP_RELEASE_TAG" "$dest"
    done
fi

# Ad-hoc signing is mandatory on Apple Silicon, and nested code must be signed
# inside-out — the dylibs before the bundle that contains them.
for f in "$FRAMEWORKS"/*.dylib; do
    codesign --force --sign - "$f"
done
SPARKLE_VERSION="$SPARKLE/Versions/Current"
# Keep both upstream XPC services until update installation is smoke-tested.
codesign --force --sign - --options runtime "$SPARKLE_VERSION/XPCServices/Installer.xpc"
codesign --force --sign - --options runtime --preserve-metadata=entitlements \
    "$SPARKLE_VERSION/XPCServices/Downloader.xpc"
codesign --force --sign - --options runtime "$SPARKLE_VERSION/Autoupdate"
codesign --force --sign - --options runtime "$SPARKLE_VERSION/Updater.app"
codesign --force --sign - --options runtime "$SPARKLE"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"

# Register with Launch Services so Finder offers vidp in "Open With".
# Best-effort: sandboxed builds (e.g. Homebrew) deny it; macOS registers
# the app automatically on first launch instead.
if [ "${VIDP_SKIP_LSREGISTER:-0}" != 1 ]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$PWD/$APP" 2>/dev/null || echo "warning: lsregister denied, skipping (registers on first launch)" >&2
fi

echo "Built $APP"
