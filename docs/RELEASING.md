# Releasing Vidp

A GitHub prerelease is public for direct download, but is not GitHub Latest.
Sparkle, the 0.18.x updater, and the Homebrew cask should stay on the stable
release until promotion. Only stage or promote with the maintainer's approval.

## CI and release readiness

All native application changes still run the macOS Legacy and Latest jobs,
including packaging, licence, Sparkle and disposable-key tests. On a
protected main push, the required aggregate check may reuse those results
only when GitHub identifies the exact merged same-repository PR, each
required job passed before merge, and both native jobs' retained proofs
match the merged Git tree, workflow, and PR base/head. A missing, expired,
mismatched or ambiguous proof, a direct/batched push, or changes to CI,
scripts, dependencies or bundle configuration run the full native matrix.

A version bump may use the Ubuntu-only gate when the only byte changes
are the two canonical increasing version strings in Info.plist and the
exact base has certified main CI. The committed icon is regenerated and
verified by native CI; icon-source edits belong in their own tested PR.
The release workflow verifies main's explicit readiness certification
before preparing the version bump on Ubuntu. Older or unverifiable CI,
exact-tag recovery and interrupted bumps retain the independent native
readiness path. The final release build always packages the exact tagged
source commit with licence and source manifests, checks bundle signing,
compatibility and Sparkle configuration, and attests the archive before
isolated protected Sparkle signing and publication. No PR executable is
reused as a release artifact. Promotion still needs the maintainer's
approval and the exact tested archive checksum.

## Release checklist

1. On [Actions → Release](https://github.com/vidplabs/vidp/actions/workflows/release.yml),
   select `main` and `operation=stage`. Choose a bump or enter an exact
   version (`0.19.0`, not `v0.19.0`). Leave `dry_run` off for staging; turn it
   on for packaging-only checks. Review the protected `release` approval before
   signing. Record the previous GitHub Latest tag and current Homebrew cask
   version and checksum.

   If staging is interrupted, inspect the original run and the exact tag
   in GitHub Releases while signed in, including drafts. If the release
   is already a public prerelease, verify its assets in step 2 instead of
   creating another release. Once the interrupted run has stopped, check
   for an unpublished draft for that tag, even if all assets uploaded.
   Verify it belongs to the interrupted run before removing just the draft
   release. Keep the Git tag, and never delete a published release as part
   of this retry. If you cannot verify the draft, stop and investigate.
   If the build artifacts (and signed appcast, when required) from the
   original run are still available, use **Re-run failed jobs** on that
   run to reuse them. If they are no longer available, check again that
   no draft or published release exists before dispatching a fresh
   `operation=stage` with the exact same version. The workflow checks
   the existing tag before proceeding.
2. Open the staged release from the run summary. Confirm it is marked
   **Pre-release**, GitHub Latest and Homebrew have not changed, and the
   ZIP, SHA-256 sidecar, appcast, and source assets are attached. Review any
   bundled-library changes before testing.
3. Download the ZIP and its checksum to an isolated test location. From the
   download directory, run `shasum -a 256 -c vidp.app.zip.sha256`. Record the
   digest of the exact ZIP you test. Verify the extracted app with
   `codesign --verify --deep --strict vidp.app`; test launch, playback, and
   **Check for Updates** on a supported Mac. Use the separate update smoke
   fixture to test the legacy and Sparkle install hops before promotion:
   production **Check for Updates** does not offer a staged prerelease.
4. After Md signs off on the smoke test, run `operation=promote` on `main`
   with the same exact version and `tested_sha256`. The protected approval
   covers making that release Latest and then updating the tap. The workflow
   verifies and promotes the same assets without rebuilding or retagging.
   If interrupted, retry promotion with the same inputs; if it already
   opened a tap PR, inspect that PR before retrying.
5. Verify GitHub Latest and Sparkle as soon as promotion sets the release
   as Latest. Do not wait for the Homebrew tap PR:
   - **GitHub:** `gh api repos/vidplabs/vidp/releases/latest --jq .tag_name`
     returns the promoted tag.
   - **Sparkle:** Fetch
     [the live appcast](https://github.com/vidplabs/vidp/releases/latest/download/appcast.xml).
     Confirm its version and ZIP URL name the promoted tag, the enclosure
     retains its EdDSA signature, and the downloaded ZIP matches the tested
     SHA-256. Use **Check for Updates** on a supported earlier build.
6. Verify **Homebrew** after the tap PR merges, or immediately if the
   workflow skips the tap update because the version and checksum
   already match:
   - Run `brew update` then `brew info --cask vidp`. Inspect
     [the cask](https://github.com/vidplabs/homebrew-vidp/blob/main/Casks/vidp.rb)
     for the same version and ZIP checksum. If the cask declares
     `auto_updates true`, use `brew upgrade --cask --greedy vidp` to exercise
     the Homebrew upgrade path.

## If something goes wrong

Pause promotion and follow-up releases first. Record the affected tag, ZIP
SHA-256, run URL, previous good release, and last known good tap commit.
Never overwrite a published ZIP, move a tag, or treat a GitHub rollback as
an automatic downgrade on machines that have already installed the update.

For any withdrawn build, put **Withdrawn: do not install** at the top of
its GitHub release notes and link to the known-good version or recovery
instructions. A prerelease is still public: a direct ZIP link can bypass
the notice, so remove or replace links to the bad build that we control.

| Incident | What to do |
| --- | --- |
| Bad prerelease | Do not promote it. Add the withdrawal notice above. Fix the issue and stage a new version. Leave stable Latest and Homebrew alone. |
| Bad promoted release | Roll forward with a higher, tested version. Add the withdrawal notice, mark the bad release as a prerelease, and explicitly set the known-good stable release as Latest. This redirects GitHub Latest, the 0.18.x update check and the Sparkle feed, but does not disable direct downloads of the bad build. Verify the public Latest API and appcast rather than relying on automatic selection. If the fallback is pre-Sparkle, its missing appcast temporarily stops Sparkle checks; it can't repair existing bridge installs. If the cask points to the bad build, revert the tap separately and verify its version and checksum. |
| Bad legacy → Sparkle bridge hop | There is no supported on-device downgrade through Sparkle. Give affected users a direct, verified ZIP for manual reinstall. For Homebrew installs, restore the known-good cask first if needed. This is why the bridge must be tested while staged. |
| Wrong Homebrew version or checksum | Revert the tap PR to the known-good version **and** SHA-256, verify its download, then run `brew update`. Users who need that exact tap version can run `brew reinstall --cask vidp`; this replaces the installed app, so verify it is the intended version first. |
| Wrong appcast or enclosure | Stop rollout. Compare the live appcast, versioned appcast, archive digest and signature against the reviewed release. Restore a known-good Latest if necessary and stage a fixed higher release. Do not bypass signature validation, replace assets in place, or point the cask at an unverified ZIP. |
| Signing key lost | Pause releases and restore the owner-controlled encrypted backup to a safe machine. Verify its public key matches the installed app before using it again. If no trusted copy survives, plan a manual reinstall with a new key. Vidp's ad-hoc signed ZIP does not provide the Apple Developer ID signed disk-image recovery path required for key rotation with verification before extraction. |
| Signing key leaked or suspected leaked | Stop release jobs and approvals. Remove the compromised secret from the protected environment, revoke any exposed GitHub credentials, restrict release writes and audit recent runs, releases and tap changes. Do not use the compromised key to sign more updates. Generate a new key in a trusted environment, embed only its public key, and distribute a verified replacement via manual reinstall after containment. An existing installation still trusts the old key until replaced. |

GitHub documents which [release fields can still be edited](https://docs.github.com/en/repositories/releasing-projects-on-github/managing-releases-in-a-repository),
and Sparkle documents [key backups and rotation constraints](https://sparkle-project.org/documentation/#rotating-signing-keys).
Never put a private key, backup contents, or secret value in a PR, log, or
chat. Only the public key belongs in `Info.plist`.

## Bridge freeze and release changes

From the production Sparkle key integration until the bridge and the first
Sparkle-to-Sparkle follow-up are live and verified, merge only changes needed
for those releases. Park unrelated features until the follow-up is confirmed.

Before merging changes to release workflows or scripts:

- [ ] Review the exact PR head and verify both native CI jobs and the
  integrated packaging-only release fixtures are green. When changing
  a release gate, additionally exercise the manual dry-run path.
  Keep credentials and publishing steps out of PR jobs.
- [ ] Exercise affected fresh, retry and failure paths using fixtures. Keep
  signing and promotion protected, and test with a disposable signing key.
- [ ] Keep the tag, tested archive, appcast and source files tied to the same
  commit. Check that staging leaves Latest and the tap alone and that
  promotion cannot advance the tap before Latest is verified.
- [ ] For bridge changes, test both legacy → Sparkle and Sparkle → Sparkle,
  including playback restart and rejection of altered or wrongly signed ZIPs.
- [ ] Record what was tested and what still requires a live smoke check.
