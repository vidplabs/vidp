import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("manifest", Path(__file__).with_name("source-manifest.py"))
manifest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manifest)


class ManifestTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.cellar = self.root / "Cellar"
        self.keg = self.cellar / "mpv" / "0.42.0_1"
        (self.keg / "lib").mkdir(parents=True)
        self.lib = self.keg / "lib/libmpv.dylib"
        self.lib.touch()
        self.recipe = self.keg / ".brew/mpv.rb"
        self.recipe.parent.mkdir()
        self.recipe.write_text("# exact installed recipe")
        self.receipt = {"source": {"tap": "homebrew/core", "spec": "stable",
                                   "versions": {"stable": "0.42.0"}},
                        "homebrew_version": "5.0.0"}
        (self.keg / "INSTALL_RECEIPT.json").write_text(json.dumps(self.receipt))
        self.formula = {
            "pkg_version": "0.42.0_1", "stable": "0.42.0", "revision": 1,
            "license": "GPL-2.0-or-later AND LGPL-2.1-or-later", "recipe_sha256": "1" * 64,
            "source": {"url": "https://example.org/mpv", "checksum": "a" * 64},
        }
        self.libraries = self.root / "libraries"

    def rows(self, name="mpv", version="0.42.0_1"):
        return list(manifest.spreadsheet({name: version}, {name: self.formula}, {name: self.receipt}))

    def test_opt_symlink_uses_actual_installed_recipe(self):
        opt = self.root / "mpv"
        opt.symlink_to(self.keg)
        self.libraries.write_text(str(opt / "lib/libmpv.dylib") + "\n")
        kegs = manifest.inventory(self.libraries, self.cellar)
        self.assertEqual(kegs, {"mpv": "0.42.0_1"})
        with patch.object(manifest.subprocess, "check_output", return_value=json.dumps({"mpv": self.formula})) as brew:
            recipes, receipts = manifest.installed_recipes(kegs, self.cellar)
        self.assertEqual(brew.call_args.args[0][:2], ["brew", "ruby"])
        self.assertEqual(json.loads(brew.call_args.kwargs["input"]), {"mpv": str(self.recipe)})
        self.assertEqual(recipes, {"mpv": self.formula})
        self.assertEqual(receipts, {"mpv": self.receipt})
        self.assertEqual(self.rows()[1][-4:], ["1" * 64, "homebrew/core", "5.0.0", "-"])

    def test_mixed_inventory_fails_if_one_library_has_no_keg(self):
        unknown = self.root / "outside.dylib"
        unknown.touch()
        self.libraries.write_text(f"{self.lib}\n{unknown}\n")
        with self.assertRaisesRegex(ValueError, "not in a Homebrew keg"):
            manifest.inventory(self.libraries, self.cellar)

    def test_missing_snapshot_fails_instead_of_querying_catalog(self):
        self.recipe.unlink()
        with self.assertRaisesRegex(ValueError, "missing regular keg evidence"):
            manifest.installed_recipes({"mpv": "0.42.0_1"}, self.cellar)

    def test_wrong_keg_or_receipt_version_fails(self):
        with self.assertRaisesRegex(ValueError, "does not match installed recipe"):
            self.rows(version="0.42.0")
        self.receipt["source"]["versions"]["stable"] = "0.43.0"
        with self.assertRaisesRegex(ValueError, "receipt and recipe disagree"):
            self.rows()

    def test_gpl2_only_fails(self):
        for license in ("GPL-2.0-only", "GPL-2.0", "MIT AND GPL-2.0-only"):
            self.formula["license"] = license
            with self.assertRaisesRegex(ValueError, "GPL-2.0-only"):
                self.rows()

    def test_zstd_bsd_alternative(self):
        expression = "(BSD-3-Clause OR GPL-2.0-only) AND BSD-2-Clause AND MIT"
        self.formula["license"] = expression
        self.assertEqual(self.rows(name="zstd")[1][2], expression)
        with self.assertRaisesRegex(ValueError, "GPL-2.0-only"):
            self.rows()

    def test_git_source_requires_ref(self):
        self.formula["source"]["checksum"] = None
        with self.assertRaisesRegex(ValueError, "no valid archive checksum or Git source ref"):
            self.rows()
        self.formula["source"]["revision"] = "2" * 40
        self.assertEqual(self.rows()[1][6], "2" * 40)


if __name__ == "__main__":
    unittest.main()
