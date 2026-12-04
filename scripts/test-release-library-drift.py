import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

SPEC = importlib.util.spec_from_file_location(
    "release_library_drift", Path(__file__).with_name("release-library-drift.py")
)
DRIFT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(DRIFT)


class LibraryDriftTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.current = self.archive("candidate.zip", b"# versions\nmpv 0.42.0_2\nzlib 1.3.1\n")
        self.previous = self.archive("old.zip", b"mpv 0.42.0_1\nbrotli 1.2.1\n")
        self.release = {"tag_name": "v0.18.3"}

    def archive(self, filename, contents):
        path = self.root / filename
        with ZipFile(path, "w") as bundle:
            if contents is not None:
                bundle.writestr(DRIFT.INVENTORY, contents)
        return path

    def compare(self, stable=True, candidate="v0.19.0", checksum=None):
        def fetch(_, release, name, target):
            self.assertIs(release, self.release)
            if name == DRIFT.ARCHIVE:
                target.write_bytes(self.previous.read_bytes())
            else:
                target.write_bytes(checksum or f"{DRIFT.digest(self.previous)}  {DRIFT.ARCHIVE}\n".encode())
        with patch.object(DRIFT, "latest", return_value=self.release if stable else None):
            with patch.object(DRIFT, "download_asset", side_effect=fetch):
                return DRIFT.compare("vidplabs/vidp", candidate, self.current)

    def test_changes_preserve_homebrew_revisions(self):
        text = self.compare()
        for word in ("v0.18.3", "0.42.0_1", "0.42.0_2", "Added", "zlib", "Removed", "brotli"):
            self.assertIn(word, text)

    def test_no_drift_is_not_no_baseline(self):
        self.previous = self.current
        self.assertIn("No bundled library changes relative to `v0.18.3`", self.compare())
        self.assertIn("no published stable", self.compare(stable=False))

    def test_staging_snapshot_does_not_claim_to_describe_intervening_release(self):
        self.previous = self.current
        staged = self.compare(candidate="v0.20.0")
        self.assertIn("staging snapshot", staged)
        self.assertIn("No bundled library changes relative to `v0.18.3`.", staged)
        self.assertIn("does not account for releases promoted after staging", staged)

        self.release = {"tag_name": "v0.19.0"}
        self.previous = self.archive(
            "intervening.zip", b"mpv 0.42.0_2\nzlib 1.3.1\nbrotli 1.2.1\n"
        )
        refreshed = self.compare(candidate="v0.20.0")
        self.assertIn("Removed `brotli`", refreshed)
        self.assertNotIn("v0.19.0", staged)

    def test_historical_recovery_does_not_compare_against_newer_stable(self):
        self.assertIn("not newer", self.compare(candidate="v0.18.2"))

    def test_legacy_archive_missing_inventory_is_explicit(self):
        self.previous = self.archive("legacy.zip", None)
        self.assertIn("has no bundled library inventory", self.compare())

    def test_missing_candidate_is_rejected(self):
        self.current = self.archive("missing.zip", None)
        with self.assertRaisesRegex(ValueError, "missing"):
            self.compare()

    def test_corrupt_checksum_and_invalid_sidecar_fail(self):
        with self.assertRaisesRegex(ValueError, "failed the published SHA-256"):
            self.compare(checksum=(b"9" * 64 + b"  vidp.app.zip\n"))
        with self.assertRaisesRegex(ValueError, "invalid stable archive checksum"):
            self.compare(checksum=b"invalid\n")

    def test_malformed_and_duplicate_rows_fail(self):
        for contents in (b"mpv 1\nmpv 2\n", b"mpv invalid version\n", b"# empty\n"):
            with self.subTest(contents=contents), self.assertRaises(ValueError):
                self.previous = self.archive("invalid.zip", contents)
                self.compare()

    def test_metadata_pins_asset_id_and_checks_returned_bytes(self):
        data = b"content"
        release = self.release | {"assets": [{"id": 42, "name": DRIFT.ARCHIVE,
            "size": len(data), "state": "uploaded", "digest": "sha256:" + "9" * 64}]}

        def fake_run(command, *, stdout, **kwargs):
            self.assertEqual(command[-1], "repos/vidplabs/vidp/releases/assets/42")
            stdout.write(data)

        with patch.object(DRIFT.subprocess, "run", side_effect=fake_run):
            with self.assertRaisesRegex(ValueError, "asset digest mismatch"):
                DRIFT.download_asset("vidplabs/vidp", release, DRIFT.ARCHIVE, self.root / DRIFT.ARCHIVE)


if __name__ == "__main__":
    unittest.main()
