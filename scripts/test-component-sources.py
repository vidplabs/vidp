import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

import component_sources as sources

RECIPE = b"# test Homebrew recipe\n"
RECIPE_SHA = hashlib.sha256(RECIPE).hexdigest()
SOURCE = "https://example.org/mpv.tar.gz"
PATCH = "https://example.org/fix.patch"
PIN = "2" * 40


class ComponentSourceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.keg = self.root / "mpv/1.2.3/.brew"
        self.keg.mkdir(parents=True)
        (self.keg / "mpv.rb").write_bytes(RECIPE)
        self.output = self.root / "out"
        self.output.mkdir()
        self.package = self.root / "Package.resolved"
        self.package.write_text(json.dumps({"pins": [{"identity": "vingine",
            "location": "https://github.com/vidplabs/vingine.git",
            "state": {"revision": PIN, "version": "0.2.3"}}]}))
        self.receipt = {}
        self.formula = {"source": {"url": SOURCE, "checksum": "a" * 64},
                        "recipe_sha256": RECIPE_SHA,
                        "patches": [{"data": True}, {"url": PATCH, "sha256": "b" * 64}],
                        "resources": [], "submodules": False}

    def generate(self):
        sources.generate({"mpv": "1.2.3"}, {"mpv": self.formula},
                         {"mpv": self.receipt}, self.root,
                         self.output, self.package, "https://github.com/vidplabs/vidp",
                         "v0.18.3", "3" * 40)

    def test_generates_verified_notes_and_exact_recipe_archive(self):
        def simulated_downloads(inputs, directory):
            self.assertEqual(inputs[SOURCE], "a" * 64)
            self.assertEqual(inputs[PATCH], "b" * 64)
            self.assertIn(f"https://github.com/vidplabs/vingine/archive/{PIN}.tar.gz", inputs)
            return {u: (v or "d" * 64, directory / str(i))
                    for i, (u, v) in enumerate(inputs.items())}

        with patch.object(sources, "verify_inputs", side_effect=simulated_downloads):
            self.generate()
        notes = (self.output / "COMPONENT-SOURCES.md").read_text()
        self.assertIn(SOURCE, notes)
        self.assertIn(PATCH, notes)
        self.assertIn("releases/download/v0.18.3/SOURCE-RECIPES.zip", notes)
        self.assertIn("/tree/" + "3" * 40, notes)
        self.assertIn(PIN, notes)
        with ZipFile(self.output / "SOURCE-RECIPES.zip") as kit:
            self.assertEqual(kit.read("recipes/mpv.rb"), RECIPE)

    def test_unknown_local_patch_fails_before_download(self):
        self.formula["patches"] = [{"file": "Patches/mpv/fix.diff"}]
        with patch.object(sources, "verify_inputs") as downloader:
            with self.assertRaisesRegex(ValueError, "cannot verify local patch"):
                self.generate()
            downloader.assert_not_called()
        self.assertFalse((self.output / "COMPONENT-SOURCES.md").exists())

    def test_audited_bottle_ignores_only_bottle_metadata(self):
        file = "Patches/mpv/fix.diff"
        key = ("mpv", RECIPE_SHA, file)
        receipt = {"poured_from_bottle": True, "source": {
            "tap": "homebrew/core", "tap_git_head": PIN,
        }}
        patch_ref = (PATCH, "b" * 64)
        # Homebrew aligns checksums in the pinned glib recipe.
        recipe = (
            RECIPE + b"  bottle do\n    rebuild 3\n"
            + b'    manifest_sha256 "' + b"5" * 64 + b'"\n'
            + b'    sha256 arm64_golden_gate: "' + b"1" * 64 + b'"\n'
            + b'    sha256 arm64_tahoe:       "' + b"2" * 64 + b'"\n'
            + b'    sha256 cellar: :any, arm64_sonoma: "' + b"3" * 64 + b'",\n'
            + b'                        x86_64_linux:  "' + b"4" * 64 + b'"\n'
            + b"  end\n"
        )
        with patch.dict(sources.LOCAL_PATCHES, {key: patch_ref}), patch.object(sources, "download") as download:
            self.assertEqual(sources.local_patch_source("mpv", file, recipe, receipt), patch_ref)
            with self.assertRaisesRegex(ValueError, "cannot verify local patch"):
                sources.local_patch_source("mpv", file, recipe + b"# changed recipe\n", receipt)
            download.assert_not_called()

    def test_source_build_uses_matching_recipe_at_receipt_revision(self):
        file = "Patches/mpv/fix.diff"
        self.formula["patches"] = [{"file": file}]
        self.receipt = {"poured_from_bottle": False, "source": {
            "tap": "homebrew/core", "tap_git_head": PIN,
        }}
        base = f"{sources.CORE_RAW}/{PIN}"
        patch_data = b"--- a/file\n+++ b/file\n@@ -1 +1 @@\n-old\n+new\n"

        def download(url, destination):
            self.assertIn(url, (f"{base}/Formula/m/mpv.rb", f"{base}/{file}"))
            destination.write_bytes(RECIPE if url.endswith(".rb") else patch_data)

        with patch.object(sources, "download", side_effect=download), patch.object(sources, "verify_inputs",
            side_effect=lambda inputs, directory: {u: ("a" * 64, directory) for u in inputs}):
            self.generate()
        with ZipFile(self.output / "SOURCE-RECIPES.zip") as kit:
            self.assertEqual(kit.read(f"recipes/mpv/{file}"), patch_data)
        with patch.object(sources, "download", side_effect=lambda _, dest: dest.write_bytes(b"wrong recipe")):
            with self.assertRaisesRegex(ValueError, "does not match recorded tap revision"):
                sources.local_patch_source("mpv", file, RECIPE, self.receipt)

    def test_invalid_pinned_patch_is_rejected(self):
        with patch.object(sources, "download", side_effect=lambda _, dest: dest.write_bytes(b"<html>")):
            with self.assertRaisesRegex(ValueError, "not a unified build patch"):
                sources.verify_pinned_patch(PATCH, self.output / "patch")

    def test_invalid_source_fails(self):
        for spec in [
            {"url": "http://example.org/mpv", "checksum": "a" * 64},
            {"url": "https://user@example.org/mpv", "checksum": "a" * 64},
            {"url": "https://github.com/user/repo.git", "revision": "main"},
            {"url": "https://github.com/user/repo.git", "revision": PIN, "submodules": True},
        ]:
            with self.subTest(spec=spec), self.assertRaises(ValueError):
                sources.source_download(spec, "test")

    def test_checksum_mismatch_fails(self):
        path = self.output / "download"
        with patch.object(sources.subprocess, "run", side_effect=lambda *_, **__: path.write_bytes(b"tampered")):
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                sources.fetch_verified(SOURCE, "a" * 64, path)

    def test_failed_download_never_writes_success_outputs(self):
        with patch.object(sources, "verify_inputs", side_effect=ValueError("missing")):
            with self.assertRaisesRegex(ValueError, "missing"):
                self.generate()
        self.assertEqual(list(self.output.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
