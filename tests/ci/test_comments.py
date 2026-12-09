import contextlib
import io
import os
from collections import Counter
from pathlib import Path
import subprocess
import tempfile
import unittest

import comment_rule as rule
import comments

APP = "app.py"
CLEAN = "x = 1\n"
UNLISTED = "# The retry count is three.\nx = 1\n"
NOTE = "# Linux: the socket buffer is capped at 4 KiB.\nx = 1\n"
OTHER = "other.py"


def key_of(source):
    ((found, _),) = rule.refused(APP, "python", source)
    return rule.key(found)


KEY = key_of(UNLISTED)


def run_git(root, *args):
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
               GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid")
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True,
                          env=env).stdout.strip()


class CommentsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run_git(self.root, "init", "-q")

    def commit(self, files):
        for path, text in files.items():
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8")
        run_git(self.root, "add", "-A")
        run_git(self.root, "commit", "-q", "-m", "change")

    def base(self, files):
        self.commit(files)
        run_git(self.root, "update-ref", "refs/remotes/origin/main", "HEAD")

    def change(self, files, remove=()):
        for path in remove:
            (self.root / path).unlink()
        self.commit(files)

    def lint(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = comments.main(list(argv), root=self.root)
        return status, out.getvalue(), err.getvalue()

    def allowance(self):
        return (self.root / rule.ALLOWANCE).read_text(encoding="utf-8")


class RunTest(CommentsTest):
    def test_a_clean_tree_passes(self):
        self.base({APP: CLEAN, rule.ALLOWANCE: rule.render(Counter())})
        status, out, err = self.lint()
        self.assertEqual((status, err), (0, ""))
        self.assertIn("no comment outside the four allowed forms", out)

    def test_an_unlisted_comment_fails_with_its_line(self):
        self.base({APP: CLEAN, rule.ALLOWANCE: rule.render(Counter())})
        self.change({APP: UNLISTED})
        status, _, err = self.lint()
        self.assertEqual(status, 1)
        self.assertIn("app.py:1: comment refused (untagged)", err)

    def test_a_stale_entry_fails(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({APP: CLEAN})
        status, _, err = self.lint()
        self.assertEqual(status, 1)
        self.assertIn(f"{rule.ALLOWANCE}: app.py {KEY} is stale; run tests/ci/comments.py --update-allow.", err)

    def test_a_grown_entry_fails_even_when_every_comment_is_listed(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({APP: UNLISTED + UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 2}))})
        status, _, err = self.lint()
        self.assertEqual(status, 1)
        self.assertIn(f"{KEY} grew from 1 to 2", err)
        self.assertNotIn("comment refused", err)

    def test_a_base_without_the_allowance_bootstraps(self):
        self.base({APP: CLEAN})
        self.change({rule.ALLOWANCE: rule.render(Counter())})
        status, out, err = self.lint()
        self.assertEqual((status, err), (0, ""))
        self.assertIn("bootstrap run, nothing to compare", out)

    def test_a_new_constraint_note_is_reported_with_its_line(self):
        self.base({APP: CLEAN, rule.ALLOWANCE: rule.render(Counter())})
        self.change({APP: NOTE})
        status, out, err = self.lint()
        self.assertEqual((status, err), (0, ""))
        self.assertIn("app.py:1: constraint note added: Linux: the socket buffer is capped at 4 KiB.", out)


class UpdateAllowTest(CommentsTest):
    def test_rewrites_the_allowance_from_the_whole_tree(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter())})
        status, out, err = self.lint("--update-allow")
        self.assertEqual((status, err), (0, ""))
        self.assertIn("wrote 1 entries", out)
        self.assertEqual(self.allowance(), rule.render(Counter({(APP, KEY): 1})))
        status, _, err = self.lint()
        self.assertEqual(status, 1)
        self.assertIn(f"{KEY} grew from 0 to 1", err)

    def test_refuses_paths_with_it(self):
        self.base({APP: UNLISTED})
        with self.assertRaises(SystemExit):
            self.lint("--update-allow", APP)


class RenameTest(CommentsTest):
    def base_and_rename(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({OTHER: UNLISTED}, remove=[APP])

    def test_a_moved_comment_fails_and_names_its_old_path(self):
        self.base_and_rename()
        status, _, err = self.lint()
        self.assertEqual(status, 1)
        self.assertIn(f"{OTHER}:1: comment listed under {APP}; run tests/ci/comments.py --update-allow.", err)
        self.assertNotIn("is stale", err)
        self.assertNotIn("grew", err)

    def test_a_moved_comment_passes_after_update_allow(self):
        self.base_and_rename()
        status, _, err = self.lint("--update-allow")
        self.assertEqual((status, err), (0, ""))
        self.assertEqual(self.allowance(), rule.render(Counter({(OTHER, KEY): 1})))
        status, _, err = self.lint()
        self.assertEqual((status, err), (0, ""))

    def test_a_moved_comment_is_named_when_the_old_path_is_given(self):
        self.base_and_rename()
        status, _, err = self.lint(APP, OTHER)
        self.assertEqual(status, 1)
        self.assertIn(f"{OTHER}:1: comment listed under {APP}; run tests/ci/comments.py --update-allow.", err)

    def test_a_copied_comment_is_refused(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({OTHER: UNLISTED})
        status, _, err = self.lint()
        self.assertEqual(status, 1)
        self.assertIn(f"{OTHER}:1: comment refused (untagged)", err)
        self.assertNotIn("listed under", err)


class PathFormTest(CommentsTest):
    def test_a_refused_comment_in_a_given_path_fails(self):
        self.base({APP: CLEAN, OTHER: CLEAN, rule.ALLOWANCE: rule.render(Counter())})
        self.change({APP: UNLISTED})
        status, _, err = self.lint(APP)
        self.assertEqual(status, 1)
        self.assertIn("app.py:1: comment refused (untagged)", err)

    def test_a_refused_comment_in_a_path_not_given_is_not_reported(self):
        self.base({APP: CLEAN, OTHER: CLEAN, rule.ALLOWANCE: rule.render(Counter())})
        self.change({APP: UNLISTED})
        status, _, err = self.lint(OTHER)
        self.assertEqual((status, err), (0, ""))

    def test_a_stale_entry_for_a_path_not_given_is_not_reported(self):
        self.base({APP: UNLISTED, OTHER: CLEAN, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({APP: CLEAN})
        status, _, err = self.lint(OTHER)
        self.assertEqual((status, err), (0, ""))

    def test_a_deleted_file_whose_entry_is_removed_passes(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({rule.ALLOWANCE: rule.render(Counter())}, remove=[APP])
        status, _, err = self.lint(APP)
        self.assertEqual((status, err), (0, ""))

    def test_a_deleted_file_whose_entry_stays_is_stale(self):
        self.base({APP: UNLISTED, rule.ALLOWANCE: rule.render(Counter({(APP, KEY): 1}))})
        self.change({}, remove=[APP])
        status, _, err = self.lint(APP)
        self.assertEqual(status, 1)
        self.assertIn(f"{rule.ALLOWANCE}: app.py {KEY} is stale; run tests/ci/comments.py --update-allow.", err)


class ConstraintNoteScopeTest(CommentsTest):
    def test_a_constraint_note_is_reported_only_for_a_modified_file(self):
        self.base({APP: CLEAN, OTHER: NOTE, rule.ALLOWANCE: rule.render(Counter())})
        self.change({APP: NOTE})
        status, out, err = self.lint(APP, OTHER)
        self.assertEqual((status, err), (0, ""))
        self.assertIn("app.py:1: constraint note added: Linux: the socket buffer is capped at 4 KiB.", out)
        self.assertNotIn(OTHER, out)
