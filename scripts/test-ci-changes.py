"""Exercise the classifier against real commits, including ambiguous paths."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("ci_changes", Path(__file__).with_name("ci-changes.py"))
classifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(classifier)


class ClassificationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.old_cwd = Path.cwd()
        os.chdir(self.temp.name)
        self.addCleanup(os.chdir, self.old_cwd)
        self.git("init", "-q")
        self.git("config", "user.name", "CI Test")
        self.git("config", "user.email", "ci@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.filemode", "true")
        Path("docs").mkdir()
        Path("README.md").write_text("original")
        Path("docs/ACCESSIBILITY.md").write_text("original")
        Path("code.swift").write_text("original")
        Path("LICENSES.md").write_text("original")
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(["git", *args]).decode().strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "test fixture", "--allow-empty")
        return self.git("rev-parse", "HEAD")

    def classify(self):
        return classifier.docs_only("pull_request", self.base, self.commit())

    def test_docs_only(self):
        Path("README.md").write_text("updated")
        Path("docs/ACCESSIBILITY.md").unlink()
        Path("docs/PLATFORM-ROADMAP.md").write_text("added")
        self.assertTrue(self.classify())

    def test_mixed(self):
        Path("README.md").write_text("updated")
        Path("code.swift").write_text("updated")
        self.assertFalse(self.classify())

    def test_rename_into_docs(self):
        Path("README.md").unlink()
        Path("code.swift").rename("README.md")
        self.assertFalse(self.classify())

    def test_rename_out_of_docs(self):
        Path("README.md").rename("new.swift")
        self.assertFalse(self.classify())

    def test_code_deleted(self):
        Path("code.swift").unlink()
        self.assertFalse(self.classify())

    def test_release_notice(self):
        Path("LICENSES.md").write_text("updated")
        self.assertFalse(self.classify())

    def test_unknown_markdown(self):
        Path("docs/new.md").write_text("new")
        self.assertFalse(self.classify())

    def test_newline_path(self):
        Path("README.md\ncode.swift").write_text("new")
        self.assertFalse(self.classify())

    def test_symlink(self):
        Path("README.md").unlink()
        Path("README.md").symlink_to("code.swift")
        self.assertFalse(self.classify())

    def test_empty(self):
        self.assertFalse(self.classify())

    def test_main(self):
        self.assertFalse(classifier.docs_only("push", "", ""))

    def test_missing_sha(self):
        with self.assertRaises(ValueError):
            classifier.docs_only("pull_request", "", self.base)

    def test_missing_commit(self):
        with self.assertRaises(subprocess.CalledProcessError):
            classifier.docs_only("pull_request", "1" * 40, self.base)


if __name__ == "__main__":
    unittest.main()
