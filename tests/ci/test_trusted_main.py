import os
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

    def test_origin_main_reads_the_loose_ref_even_when_it_cannot_list_the_directory(self):
        ref = "refs/remotes/origin/main"
        self.git("commit", "--allow-empty", "-qm", "packed")
        self.git("update-ref", ref, "HEAD")
        self.git("pack-refs", "--all")
        self.assertEqual(trusted_main.origin_main(self.root), self.git("rev-parse", "HEAD"))
        self.git("commit", "--allow-empty", "-qm", "loose")
        tip = self.git("rev-parse", "HEAD")
        self.git("update-ref", ref, tip)
        loose = self.root / ".git" / ref
        if not loose.is_file():
            self.skipTest("requires loose refs")
        directory = loose.parent
        self.addCleanup(directory.chmod, directory.stat().st_mode)
        directory.chmod(0o111)
        if os.access(directory, os.R_OK):
            self.skipTest("requires directory read restrictions")
        with self.subTest(case="search allowed"):
            self.assertEqual(trusted_main.origin_main(self.root), tip)
        directory.chmod(0)
        with self.subTest(case="search denied"), self.assertRaises(subprocess.CalledProcessError):
            trusted_main.origin_main(self.root)

    def test_origin_main_rejects_a_dangling_symbolic_ref(self):
        self.git("symbolic-ref", "refs/remotes/origin/main", "refs/heads/missing")
        with self.assertRaises(subprocess.CalledProcessError):
            trusted_main.origin_main(self.root)

    def test_origin_main_distinguishes_broken_loose_refs_from_a_directory_of_other_refs(self):
        ref = "refs/remotes/origin/main"
        self.git("update-ref", ref + "/other", self.git("write-tree"))
        self.assertIsNone(trusted_main.origin_main(self.root))
        loose = self.root / ".git" / ref
        if not loose.is_dir():
            self.skipTest("requires loose refs")
        self.git("update-ref", "-d", ref + "/other")
        loose.parent.mkdir(parents=True, exist_ok=True)
        loose.write_text("not an object ID\n")
        with self.subTest(case="malformed"), self.assertRaises(subprocess.CalledProcessError):
            trusted_main.origin_main(self.root)
        loose.unlink()
        loose.symlink_to("missing")
        with self.subTest(case="broken link"), self.assertRaises(subprocess.CalledProcessError):
            trusted_main.origin_main(self.root)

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
