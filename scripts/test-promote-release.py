#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

"""Exercise the promotion script with local fixtures and no network writes."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).with_name("promote-release.sh").resolve()
COMMIT = "a" * 40
TAG = "v1.10.0"
ZIP = "vidp.app.zip"
GITHUB = "https://github.com/vidplabs/vidp/releases"


def sha(data):
    return hashlib.sha256(data).hexdigest()


GH = r"""
import json, os, pathlib, shutil, sys

root = pathlib.Path(os.environ["FIXTURE"])
state_file = root / "state.json"
state = json.loads(state_file.read_text())
args = sys.argv[1:]
with (root / "calls").open("a") as log:
    log.write(json.dumps(args) + "\n")
tag_path = "repos/vidplabs/vidp/releases/tags/v1.10.0"
if args == ["api", tag_path]:
    print(json.dumps(state["release"]))
elif args == ["api", "repos/vidplabs/vidp/releases/latest", "--jq", ".tag_name"]:
    print(state["latest"])
elif args[:3] == ["api", "--paginate", "repos/vidplabs/vidp/releases?per_page=100"]:
    print("\n".join(state["stable"]))
elif args == ["api", "repos/vidplabs/homebrew-vidp", "--jq", ".permissions.push"]:
    print("true" if os.environ["GH_TOKEN"] == "test-tap" else "false")
elif args[:3] == ["release", "download", "v1.10.0"]:
    out = pathlib.Path(args[args.index("--dir") + 1])
    for i, value in enumerate(args):
        if value == "--pattern":
            name = args[i + 1]
            path = root / "assets" / name
            if path.exists():
                shutil.copy(path, out / name)
    if state.get("replace"):
        state["release"]["assets"][0]["id"] += 100
        state_file.write_text(json.dumps(state))
elif args == ["api", "--method", "PATCH", "repos/vidplabs/vidp/releases/42", "--input", "-"]:
    update = json.load(sys.stdin)
    assert update["prerelease"] is False and update["make_latest"] == "true"
    state["release"].update(prerelease=False, body=update["body"])
    if state["release"]["tag_name"] not in state["stable"]:
        state["stable"].append(state["release"]["tag_name"])
    if not state.get("hold_latest"):
        state["latest"] = state["release"]["tag_name"]
    state_file.write_text(json.dumps(state))
else:
    sys.exit(f"Unexpected gh call: {args!r}")
"""


@unittest.skipUnless(shutil.which("jq"), "jq is required")
class PromotionTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = root = Path(temp.name)
        self.paths = root / "bin"
        self.paths.mkdir()
        self.stub("gh", "#!/usr/bin/env python3\n" + GH)
        self.stub("git", f"""#!/bin/bash
case "$1" in
    ls-remote) printf '%s\\t%s\\n' '{COMMIT}' "$3" ;;
    merge-base) test "$3" = '{COMMIT}' ;;
    -C) [ -d "$2" ] && printf '%s\\n' '{COMMIT}' ;;
    *) exit 88 ;;
esac
""")
        self.stub("sleep", "#!/bin/bash\nexit 0\n")
        self.verifier = self.stub("verify", f"""#!/bin/bash
[ "$3" = '{GITHUB}/download/{TAG}/{ZIP}' ] &&
[ "$4" = '1.10.0' ] &&
[ "$6" = '{GITHUB}/latest/download/appcast.xml' ] &&
grep -q fixture-signed "$1"
""")
        # Isolate PlistBuddy from this mock. CryptoKit has separate signed
        # archive tests in test-sparkle-appcast.sh.
        self.promotion = root / SCRIPT.name
        self.promotion.write_text(SCRIPT.read_text().replace("/usr/libexec/PlistBuddy", "fixture-plist"))
        shutil.copy(SCRIPT.with_name("release-version.sh"), root)
        self.stub("fixture-plist", """#!/bin/bash
if [ "$2" = 'Print :LSMinimumSystemVersion' ]; then
    echo "${FIXTURE_MINIMUM:-26.0}"
else
    echo fixture-public-key
fi
""")

        assets = root / "assets"
        assets.mkdir()
        sidecars = {"SOURCES.txt": b"manifest", "SOURCE-RECIPES.zip": b"recipes"}
        with zipfile.ZipFile(assets / ZIP, "w") as archive:
            archive.writestr("vidp.app/Contents/Info.plist", "fixture")
            for name, data in sidecars.items():
                archive.writestr("vidp.app/Contents/Resources/" + name, data)
                (assets / name).write_bytes(data)
        self.digest = sha((assets / ZIP).read_bytes())
        (assets / (ZIP + ".sha256")).write_text(f"{self.digest}  {ZIP}\n")
        (assets / "appcast.xml").write_text("fixture-signed")
        self.state = {
            "latest": "v1.9.0", "stable": ["v1.9.0"],
            "release": {
                "id": 42, "tag_name": TAG, "draft": False, "prerelease": True,
                "body": f"What's Changed\n\n<!-- vidp-build-commit: {COMMIT} -->\n",
                "assets": [
                    {"id": idx, "name": file.name, "size": file.stat().st_size,
                     "state": "uploaded", "digest": f"sha256:{sha(file.read_bytes())}"}
                    for idx, file in enumerate(sorted(assets.iterdir()), 1)
                ],
            },
        }
        self.cask = root / "Casks" / "vidp.rb"
        self.cask.parent.mkdir()
        self.set_tap("1.9.0", "b" * 64)

    def stub(self, name, body):
        path = self.paths / name
        path.write_text(body)
        path.chmod(0o755)
        return path

    def set_tap(self, version, digest):
        self.cask.write_text(f'  version "{version}"\n  sha256 "{digest}"\n')

    def promote(self, **overrides):
        (self.root / "state.json").write_text(json.dumps(self.state))
        self.output = self.root / "output"
        self.log = self.root / "calls"
        self.log.touch()
        env = dict(os.environ, PATH=f"{self.paths}:{os.environ['PATH']}", FIXTURE=str(self.root),
                   GITHUB_SERVER_URL="https://github.com", GITHUB_REPOSITORY="vidplabs/vidp",
                   VERSION=TAG[1:], TESTED_SHA=self.digest, TAP_CASK=str(self.cask),
                   GH_TOKEN="test-app", TAP_TOKEN="test-tap", GITHUB_OUTPUT=str(self.output))
        return subprocess.run(["bash", str(self.promotion), str(self.verifier)], env=env | overrides,
                              cwd=self.root, capture_output=True, text=True, timeout=30)

    def assert_blocked(self, result, message):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertNotIn("PATCH", self.log.read_text())
        self.assertFalse(self.output.exists())

    def test_exact_prerelease_becomes_latest_before_tap(self):
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text()
        self.assertIn("PATCH", log)
        self.assertIn("/latest", log.split("PATCH")[1])
        self.assertIn("tap=advance", self.output.read_text())

    def test_verified_macos_minimum_drives_cask(self):
        for minimum, cask in (("15.0", "sequoia"), ("26.0", "tahoe")):
            with self.subTest(minimum=minimum):
                result = self.promote(FIXTURE_MINIMUM=minimum)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"cask_macos={cask}\n", self.output.read_text())
                generated = subprocess.run(
                    ["bash", str(SCRIPT.with_name("update-tap.sh")), TAG[1:], self.digest, "--dry-run"],
                    env=dict(os.environ, CASK_MACOS=cask), check=True,
                    capture_output=True, text=True,
                )
                self.assertIn(
                    f'depends_on macos: (MacOSRequirement.respond_to?(:parse)'
                    f' ? :{cask} : ">= :{cask}")\n',
                    generated.stdout,
                )

    def test_unsupported_bundle_macos_minimum_blocks_promotion(self):
        self.assert_blocked(self.promote(FIXTURE_MINIMUM="15.1"), "Unsupported macOS minimum")

    def test_mismatching_smoke_checksum(self):
        self.assert_blocked(self.promote(TESTED_SHA="b" * 64), "tested checksum")

    def test_canonical_version_validation(self):
        validator = SCRIPT.with_name("release-version.sh")
        for value in ("0.0.0", "1.10.3", "10.0.12"):
            result = subprocess.run(["bash", "-c", 'source "$1"; valid_release_version "$2"',
                                     "_", str(validator), value])
            self.assertEqual(result.returncode, 0, value)
        for value in ("1.02.3", "01.2.3", "1.2.03", "v1.2.3", "1.2", ""):
            result = subprocess.run(["bash", "-c", 'source "$1"; valid_release_version "$2"',
                                     "_", str(validator), value])
            self.assertNotEqual(result.returncode, 0, value)
        self.assert_blocked(self.promote(VERSION="1.02.3"), "without leading zeroes")
        self.assertEqual(self.log.read_text(), "")

    def test_missing_appcast_cannot_promote_legacy(self):
        (self.root / "assets" / "appcast.xml").unlink()
        self.assert_blocked(self.promote(), "Missing staged asset: appcast.xml")

    def test_older_prerelease_cannot_replace_stable(self):
        self.state["stable"].append("v1.11.0")
        self.assert_blocked(self.promote(), "newer stable")

    def test_newer_tap_version_blocks_before_edit(self):
        self.set_tap("1.11.0", self.digest)
        self.assert_blocked(self.promote(), "newer Homebrew")

    def test_asset_replacement_during_verification(self):
        self.state["replace"] = True
        self.assert_blocked(self.promote(), "changed during verification")

    def test_different_commit_is_not_promoted(self):
        self.state["release"]["body"] = self.state["release"]["body"].replace(COMMIT, "b" * 40)
        self.assert_blocked(self.promote(), "recorded build commit")

    def test_tap_write_access_is_checked_before_edit(self):
        self.assert_blocked(self.promote(TAP_TOKEN="read-only"), "Homebrew write access")

    def test_formula_only_tap_can_initialize_cask(self):
        self.cask.unlink()
        self.cask.parent.rmdir()
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text()
        self.assertIn(".permissions.push", log.split("PATCH")[0])
        self.assertIn("/latest", log.split("PATCH")[1])
        self.assertIn("tap=advance", self.output.read_text())

    def test_missing_cask_still_requires_tap_write_access(self):
        self.cask.unlink()
        self.assert_blocked(self.promote(TAP_TOKEN="read-only"), "Homebrew write access")

    def test_missing_cask_does_not_bypass_stable_version_order(self):
        self.cask.unlink()
        self.state["stable"].append("v1.11.0")
        self.assert_blocked(self.promote(), "newer stable")

    def test_empty_cask_is_not_treated_as_missing(self):
        self.cask.write_text("")
        self.assert_blocked(self.promote(), "Cannot compare release version")

    def test_draft_is_not_promoted(self):
        self.state["release"]["draft"] = True
        self.assert_blocked(self.promote(), "not a draft")

    def test_stable_backfill_cannot_replace_latest(self):
        self.state["release"]["prerelease"] = False
        self.assert_blocked(self.promote(), "no matching promotion receipt")

    def test_tap_retry_never_republishes(self):
        self.state["release"]["prerelease"] = False
        self.state["latest"] = TAG
        self.state["stable"].append(TAG)
        self.state["release"]["body"] += f"\n\n<!-- vidp-promoted-zip-sha256: {self.digest} -->"
        self.set_tap(TAG[1:], "b" * 64)
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("PATCH", self.log.read_text())
        self.assertIn("tap=refresh", self.output.read_text())

    def test_latest_not_updated_can_retry_without_rebuilding(self):
        self.state["hold_latest"] = True
        result = self.promote()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GitHub Latest did not advance", result.stderr)
        self.assertFalse(self.output.exists())
        self.state = json.loads((self.root / "state.json").read_text())
        self.assertFalse(self.state["release"]["prerelease"])
        self.assertEqual(self.state["latest"], "v1.9.0")
        self.assertIn(self.digest, self.state["release"]["body"])
        self.state["hold_latest"] = False
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("tap=advance", self.output.read_text())
        self.assertEqual(self.log.read_text().count("PATCH"), 2)

    def test_receipt_does_not_bypass_version_ordering(self):
        self.state["release"]["prerelease"] = False
        self.state["release"]["body"] += f"\n\n<!-- vidp-promoted-zip-sha256: {self.digest} -->"
        self.state["stable"] += [TAG, "v1.11.0"]
        self.assert_blocked(self.promote(), "newer stable")


if __name__ == "__main__":
    unittest.main()
