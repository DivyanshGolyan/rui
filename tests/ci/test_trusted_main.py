from pathlib import Path
import subprocess
import tempfile
import unittest

import trusted_main


def tree_with_missing_blob(root, path):
    oid = trusted_main.git(root, "hash-object", path).decode().strip()
    trusted_main.git(root, "update-index", "--add", "--cacheinfo", "100644", oid, path)
    return trusted_main.git(root, "write-tree", "--missing-ok").decode().strip()


class TrustedMainTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q")

    def git(self, *args):
        return subprocess.check_output(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                                       cwd=self.root, text=True).strip()

    def test_single_and_batch_reads_preserve_the_common_ancestors_files(self):
        files = {"empty": "", "a b": "  café\r\n\n", "line\nbreak": "no newline", "replaced/file": "inside"}
        for path, text in files.items():
            (self.root / path).parent.mkdir(exist_ok=True)
            (self.root / path).write_bytes(text.encode())
        (self.root / "binary").write_bytes(b"\xff")
        self.git("add", ".")
        self.git("commit", "-qm", "base")
        ancestor = self.git("rev-parse", "HEAD")
        (self.root / "a b").write_text("main")
        self.git("commit", "-qam", "main")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("checkout", "-q", "-b", "candidate", ancestor)
        (self.root / "added").write_text("candidate")
        self.git("add", ".")
        self.git("commit", "-qm", "candidate")
        base = trusted_main.merge_base(self.root)
        self.assertEqual(base, ancestor)
        self.assertEqual(trusted_main.sources(self.root, base, lambda path: path != "binary"), files)
        for path, text in files.items():
            self.assertEqual(trusted_main.text(self.root, base, path), text)
        for absent in ("added", "replaced"):
            self.assertIsNone(trusted_main.text(self.root, base, absent))
        self.assertEqual(trusted_main.blob(self.root, base, "binary"), b"\xff")

    def test_an_unreadable_blob_is_not_an_absent_file(self):
        (self.root / "allowance").write_text("unavailable")
        tree = tree_with_missing_blob(self.root, "allowance")
        with self.assertRaises(subprocess.CalledProcessError):
            trusted_main.text(self.root, tree, "allowance")
        with self.assertRaisesRegex(ValueError, "allowance"):
            trusted_main.sources(self.root, tree, lambda path: True)
