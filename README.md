# Vidp

A minimal, keyboard-driven macOS video player built on [libmpv](https://mpv.io), written in Swift/AppKit.
No Electron, no bloat — just a fast native player that plays nearly anything mpv can.

<img src="https://vidplabs.github.io/screenshots/paused.png" alt="Vidp playing a video, with the transport controls and the film title at the bottom" width="300">

## Install

### via Homebrew (recommended)

```sh
brew tap vidplabs/vidp
brew install --cask vidp
```

Installed from the old `mdopeace` tap? Run `brew untap mdopeace/vidp` first, or
Homebrew reports the cask in multiple taps.

Installs `vidp.app` to `/Applications`. The `--cask` flag is optional — plain
`brew install vidp` finds it too.

There is no manual copy step and no compiler: a cask writes to `/Applications`
directly, and the app bundles its own libmpv and FFmpeg, so `brew install mpv`
is not needed to run it.

To update to a newer release:

```sh
brew update && brew upgrade vidp
```

Then launch:

```sh
open /Applications/vidp.app
```

Or let the app update itself with **Check for Updates**. Both routes install the
same build, and Homebrew tracks its own record of the installed version, so that
record can fall out of step with an in-app update. `brew reinstall --cask vidp`
re-points it at the tap's version — which rolls the app back if the tap hasn't
published that version yet, so check `brew info --cask vidp` first if you just
updated in-app. After an in-app update is installed, choose **Restart** to use
it immediately or **Later** to keep using the current session and restart when
convenient.

> **Apple Silicon only.** Releases are arm64, so the prebuilt binary won't run on
> Intel. Build from source below if you need x86_64.
>
> Because libmpv and FFmpeg are bundled, an update ships a new copy of them —
> expect a ~25 MB download per upgrade.

### Migrating from the formula

Releases before 0.13.0 shipped a formula, which installed under `opt/` and asked
you to copy the app into `/Applications` by hand. This tap now ships a cask.

On Homebrew 5.0.6+ `brew update` migrates the formula to the cask for you. It
fails if a copy is already sitting in `/Applications` — exactly what the old
manual step left behind — and the old formula keg keeps `mpv` pinned as a
dependency. Remove both first:

```sh
rm -rf /Applications/vidp.app
brew uninstall --formula vidp
brew install --cask vidp
```

### from source

Requires [Homebrew](https://brew.sh), Xcode Command Line Tools (`swiftc`, `sips`),
and libmpv:

```sh
brew install mpv pkg-config
./scripts/build.sh        # produces ./vidp.app
open vidp.app
```

#### Packaging a fork

The GPL grant for Vidp's application source does not cover the official Vidp
icon artwork. Before sharing a packaged fork, make these changes in the fork
checkout, not in the signed app bundle:

1. **Set your app identity.** In [`Info.plist`](Info.plist), replace
   `CFBundleDisplayName` and `CFBundleName` with your fork's name and
   `CFBundleIdentifier` (`com.vidp.vidp`) with a unique reverse-DNS identifier
   you control. In [`Sources/AppDelegate.swift`](Sources/AppDelegate.swift),
   also change the window title, the About, Quit, and Remove menu labels, and
   the app name in dialogs (including About, removal, and update messages).
   See [TRADEMARKS.md](TRADEMARKS.md) for the branding policy.
   Check both donation controls: the app menu in `AppDelegate.swift` and
   the heart button in [`Sources/HUDOverlay.swift`](Sources/HUDOverlay.swift).
   Both use `AppDelegate.supportURL`. To keep them, set the intended
   destination and identify the recipient in the menu title, overlay tooltip,
   and accessibility label. If retaining the upstream link, say explicitly
   that donations go to the upstream Vidp maintainer, not the fork. To
   remove donations, remove both controls and their action wiring.
2. **Replace the icon.** Replace the `resources/AppIcon*.png` files with
   same-size PNGs you have permission to redistribute. Keep them in your fork:
   the release workflow regenerates the `.icns` from these PNGs.
3. **Point both bundled notices to your source.** In
   [`SOURCE-OFFER.md`](SOURCE-OFFER.md), replace the upstream maintainer's
   name in the opening paragraph with the person or organization responsible
   for fulfilling your fork's source offer. Use your fork's release name and
   give that party's contact details or issue tracker for requests. In both
   `SOURCE-OFFER.md` and [`LICENSES.md`](LICENSES.md), replace references to
   the official Vidp repository and release tag for the app's source with the
   URL of the exact fork tag or commit that built the binary, including its
   build scripts. With the automated release workflow, keep both tracked
   notices as templates: remove stale version-specific links, keep your
   contact and attribution details, and let the build append the current
   commit and release links to both before signing. Supply a fresh component
   source index for every automated release (see [Releases](#releases)).
   For a manual release, update both notices before building and put the
   exact component source downloads or links on the release page as well
   as in the bundle. Keep applicable licenses and attribution notices.
4. **Use a distinct `.app` filename, even with updates disabled.** In
   [`scripts/build.sh`](scripts/build.sh), change the default bundle filename
   or set `VIDP_APP_BUNDLE=ForkPlayer.app` when invoking it. This
   keeps the fork from installing over `/Applications/vidp.app`. The outer
   bundle filename is separate from the executable and icon filenames
   inside it; leave those as-is unless you also update their references.
   - If you publish a ZIP, put the renamed `.app` at its root and name the
     ZIP after it (for example, `ForkPlayer.app.zip`). If you use
     [`release.yml`](.github/workflows/release.yml), set `BUNDLE=ForkPlayer.app`
     in the prepare job's build step. The workflow uses that filename for the build,
     version check, archive, checksum, and bundled release notes.
   - For a manual or generated Homebrew cask, choose a token distinct
     from `vidp` (such as `fork-player`). Match the `cask "fork-player"`
     declaration and `Casks/fork-player.rb` filename, including the output
     path in the generator if you use it. Match its download URL, checksum,
     and `app` entry to the fork's release and bundle. Update any postflight
     path that names the installed bundle. Follow the tap guidance below.
5. **Configure or disable updates.** If you don't ship your own updates,
   disable both the automatic launch check and the Check for Updates menu
   action. To keep updates enabled, change these together:
   - In [`Sources/AppDelegate.swift`](Sources/AppDelegate.swift), point the
     GitHub releases API at your fork. Change the expected `vidp.app.zip` and
     `vidp.app.zip.sha256` asset names, the temporary archive filename, and
     the extracted `vidp.app` bundle name to match your release.
   - Use a fork-specific installed bundle path instead of `/Applications/vidp.app`
     and a separate rollback path instead of `/Applications/.vidp.app.previous`.
     Update path references in messages too. The updater uses the install
     path to replace and relaunch the app. Keep the fork's
     bundle ID consistent across versions so updater validation succeeds.
     Publish the matching archive and SHA-256 file using the names set above.

**If you reuse Vidp's GitHub Release workflow:** Install your own GitHub App
on the fork with write access to Contents and Pull requests. In the fork,
set `RELEASE_APP_ID` and `RELEASE_APP_PRIVATE_KEY` for that App. In
[`release.yml`](.github/workflows/release.yml), update `owner` and
`repositories` in **both** **Create release App token** steps (in the
`prepare` and `publish` jobs). Also point the release-branch cleanup API
calls at your fork. In the **app repository**, create the `release-bump`
label and enable auto-merge and merge commits. The version-bump step calls
`gh pr merge --auto --merge`; if your fork is squash-only or rebase-only,
change the strategy flag to `--squash` or `--rebase`, respectively, and keep
the wait for the bump PR to merge before building. The app workflow uses
`main` when fetching, checking out, and opening that PR. If you use another
release branch, change all of those references and run the workflow for
that branch.

**How the automated workflow tags releases.** The `prepare` job records
`BUILD_SHA` from the checked-out commit before building and passes it to
`publish` as `build_commit`. The `publish` job checks out that SHA and
pushes a missing `v<VERSION>` tag directly at it. It verifies that the
remote tag, whether new or existing, resolves to the same SHA; it never
moves an existing tag. Only then does it run `gh release create --verify-tag`.
Keep that tag push and verification when adapting the workflow to a fork.

**Manual publishing (outside the workflow).** For a new tag,
[`gh release create --target "$BUILD_SHA"`](https://cli.github.com/manual/gh_release_create)
can create the tag at the commit you built rather than the default branch.
For an existing tag, verify that it resolves to the build commit and use
`--verify-tag`; stop if it points elsewhere. These steps keep the source
archive and bundled release notices tied to the binary.

- **Dedicated tap:** Use [`scripts/update-tap.sh`](scripts/update-tap.sh)
  only with a tap dedicated to this app and no unrelated formulae or
  migration entries. The script deletes the entire `Formula/` directory,
  overwrites `tap_migrations.json`, stages all changes, and queues the PR
  for auto-merge. Set `HOMEBREW_TAP_TOKEN` to credentials that can push to
  the dedicated tap and create its PRs. In the **tap repository**, enable
  **Allow auto-merge** under **Settings → General → Pull Requests**, and
  allow merge commits (the script uses `gh pr merge --auto --merge`).
  Otherwise, adapt the merge and wait logic for your tap's review process,
  or update the cask manually. A failed tap merge can leave Homebrew on the
  previous version even after the GitHub release is published. Update the
  preflight repository, tap checkout repository and path, and `TAP_DIR`
  in the workflow. The tap job checks out `main` (`ref: main`) and
  `scripts/update-tap.sh` opens the cask PR against `main` (`--base main`).
  If your tap uses a different release branch, update both references to
  the same branch and start any manual tap checkout from that branch.
  Adapt the script's app and tap repository references, generated cask,
  and any legacy migration to your fork.
- **Shared tap:** Do not run the stock updater against it. Update only your
  fork's cask via a reviewed PR that preserves unrelated formulae, casks,
  and migration mappings. The script's `--dry-run` can print the generated
  cask without touching the tap, but it does not preview the changes a
  real run would stage. If you automate this, replace the stock tap job
  with a cask-only update and review the diff before enabling auto-merge.
- **No automated tap update:** Remove both the `tap` job and the **Verify the
  tap token** step in `prepare`. This applies whether you manage a shared
  tap manually or publish without a tap. Removing only the job still stops
  the workflow before the build if the tap token is missing or invalid.

For a manual release, on macOS regenerate `resources/vidp.icns` with
`./scripts/make-icns.sh`. Commit the replacement PNGs, generated icon, and
other release changes before building. Then build from a clean checkout of
that commit and tag that exact commit. The icon comparison below checks
that the committed icon was packaged; it does not replace the commit step.

```sh
APP=ForkPlayer.app        # use your fork's bundle filename
VIDP_APP_BUNDLE="$APP" ./scripts/build.sh
cmp resources/vidp.icns "$APP/Contents/Resources/vidp.icns"
cmp Info.plist "$APP/Contents/Info.plist"
cmp SOURCE-OFFER.md "$APP/Contents/Resources/SOURCE-OFFER.md"
cmp LICENSES.md "$APP/Contents/Resources/LICENSES.md"
```

The `cmp` commands should produce no output. Verify that the fork installs
under its own filename alongside the official app, then launch it to check
its window and menu labels. If the donation controls remain, verify both
identify and open the intended recipient. Confirm the packaged source offer
names the party responsible for providing your fork's source and that both notices' source
links work for recipients. If updates are enabled, test an upgrade from a
previous fork build without replacing the official Vidp app.

## Requirements

- macOS 26+ (Apple Silicon for prebuilt releases; Intel can build from source)

Building from source additionally needs [Homebrew](https://brew.sh), the Xcode
Command Line Tools, libmpv, and pkg-config (`brew install mpv pkg-config`). Release builds bundle
libmpv into the app itself, so end users need none of this.

## Features

- Native AppKit UI rendering video via mpv/OpenGL
- Homepage navigation for Recently Watched, Home, Movies, TV Shows, and Others
- Compact, scroll-free native settings sidebar with bounded numeric controls
- Keyboard-driven controls and a minimal on-screen HUD, with a full-window
  paused title overlay after 10 seconds of inactivity
- Now-playing integration with macOS MediaPlayer
- Supports common video formats: mp4, m4v, mov, mkv, webm, avi
- Reads media from files or the Finder ("Open With")
- Check for updates via GitHub API (automatic on launch + manual menu item)
- Uninstall support with full cleanup or app-only removal

## Repository boundary

This repository is the official Vidp application. It owns the AppKit UI,
branding, navigation, settings, update flow, signing, and release packaging.

The reusable playback contract and engine logic live in
[Vingine](https://github.com/vidplabs/vingine). Its Swift package and module
remain `VidpEngine` for source compatibility. Vidp pins an exact engine
release, while this repository remains responsible for the app around it,
including the native renderer and bundled dependencies.

Future platform shells are planned around the same engine boundary. See the
[platform shell roadmap](docs/PLATFORM-ROADMAP.md).

## Notes

- The app is ad-hoc signed, not notarized. Cask installs strip the quarantine
  attribute automatically, so they open normally; a `.zip` you download and
  unzip by hand needs `xattr -dr com.apple.quarantine /Applications/vidp.app`
  (or right-click → Open) on first launch.
- macOS asks for permission the first time you open a video from **Desktop**,
  **Documents** or **Downloads**. Choose **Allow**, or playback will silently
  sit there doing nothing until you do. Files elsewhere aren't affected.
- Contributions and issues are welcome, but `main` is branch-protected —
  please open a pull request.

## License

The original Vidp application source and its build and packaging scripts in
this revision, including [`scripts/build.sh`](scripts/build.sh),
[`scripts/make-icns.sh`](scripts/make-icns.sh), and
[`scripts/mpv-pkg-config-path.sh`](scripts/mpv-pkg-config-path.sh), are available
under the [GNU General Public License, version 3 or any later version](LICENSE)
(GPL-3.0-or-later). Earlier release tags through v0.18.2 and their published
artifacts are unchanged; refer to the notices shipped with each release.
The official Vidp icon artwork (`resources/vidp.icns` and its source PNGs) is
not included in this grant. See [Packaging a fork](#packaging-a-fork) for how
to replace the icon before distributing a fork.

Third-party components remain
under their own licenses; see [LICENSES.md](LICENSES.md). The corresponding
Vidp source and build scripts are available from the matching Git tag in this
repository. The tag does not itself vendor the third-party source trees.
Release distribution must preserve the source-availability requirements of
each bundled component's license; see the upstream references in
[LICENSES.md](LICENSES.md) and the written [source offer](SOURCE-OFFER.md).

See [TRADEMARKS.md](TRADEMARKS.md) for the Vidp name, logo, and official-build
policy.

This project links against [libmpv](https://mpv.io), which remains under its own
[LGPL/GPL license](https://github.com/mpv-player/mpv/blob/master/Copyright).
Release builds ship copies of libmpv, FFmpeg and their dependencies inside the
app bundle; see [LICENSES.md](LICENSES.md) for those, and note that FFmpeg is
GPL-3.0-or-later and `rubberband`, `x264` and `x265` are GPL-2.0-or-later, which
puts the distributed app under GPL-3.0-or-later terms.

## Links

- Homepage: <https://vidplabs.github.io/>
- Homebrew tap: [vidplabs/homebrew-vidp](https://github.com/vidplabs/homebrew-vidp)
- Releases: <https://github.com/vidplabs/vidp/releases>

## Releases

Changes ship to Homebrew users as versioned releases, not per-commit.
Before running the workflow, commit `release-sources/v<VERSION>.tsv` on
the release branch. Use one tab-separated row per bundled Homebrew
package: package name, exact bundled keg version (including any revision
suffix), and a public HTTPS link to its corresponding source archive or
version-specific source index. Use a DNS hostname and a path, with an
optional numeric port (1–65535) and no embedded credentials. Include applicable patches and build material,
not just a project homepage. Verify recipients can download the source
without credentials. Compare the rows against
`Contents/Resources/licenses/VERSIONS.txt` from a trial build on the same
release environment. The release build fails before signing if this index
is missing, incomplete, or inconsistent with the actual bundle. It appends
release-specific directions to both bundled notices and publishes the
index links alongside the ZIP in the GitHub release notes. The release tag
must point to the exact build commit.

If source-index validation fails after the version-bump PR merges, correct
and commit the index, then rerun **Release** with the same exact version in
the `version` input. Do not choose another bump. If the version and icon
already match, the workflow skips the bump PR and builds the corrected
checkout.

If the build succeeded but publication failed before a release record was
created, use **Re-run failed jobs** on the **original workflow run**, not
**Re-run all jobs** or a new dispatch. The separate publish job downloads
the retained ZIP, checksum, and source notes from that run and rechecks
the ZIP and build commit without running Homebrew again. Assets are
available for the repository's configured artifact retention period.

If those assets expired, a new dispatch with the same exact version can
rebuild the verified unpublished tag only if the original dependencies
are available. Do not move the tag to work around dependency drift.
If a draft or published release already exists, recover it separately.
If only the published release's tap update failed, fix the tap PR instead.

To cut a
release, run the **Release** workflow from the Actions tab. Pick a Patch/Minor/
Major bump, or type an exact version to override the bump. The run reads the
current version from `Info.plist` and handles the full flow: version bump via
PR, tag, build on a macOS runner, GitHub Release, then the Homebrew tap cask.

From the terminal, `gh workflow run release.yml -f bump=minor` does the same.

One-time setup: the workflow pushes to the tap using the repository secret
`HOMEBREW_TAP_TOKEN` (Settings → Secrets and variables → Actions). It needs
write access to `vidplabs/homebrew-vidp` — the default `GITHUB_TOKEN` cannot
reach another repo. The release workflow checks this token before building
and stops if it is missing or cannot push to the tap.

Users then update with `brew update && brew upgrade vidp`.
