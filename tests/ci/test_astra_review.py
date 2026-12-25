import io
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

import astra_review

HEAD = "a1b2c3d4e" + "0" * 31


class AstraReviewTest(unittest.TestCase):
    def review(self, failing=None, answer="Verdict: clean"):
        out, calls, at_archive = io.StringIO(), [], []

        def run(argv, *, input="", cwd=None):
            calls.append(argv)
            if failing and failing in argv:
                raise subprocess.CalledProcessError(5, argv)
            if "--show-toplevel" in argv:
                return f"{checkout}\n"
            if "ls-remote" in argv:
                return f"{HEAD}\trefs/pull/7/head\n"
            if "start" in argv:
                return json.dumps({"context": {"session": "root", "key": "key-1"}})
            if "read-result" in argv:
                return answer
            if "archive" in argv:
                at_archive.append(out.getvalue())
            return ""

        with tempfile.TemporaryDirectory() as directory:
            checkout = Path(directory) / "rui"
            error = None
            try:
                astra_review.review(7, "rui", run, out)
            except RuntimeError as raised:
                error = str(raised)
        archived = [argv[-1] for argv in calls if argv[1:3] == ["session", "archive"]]
        removed = [Path(argv[-1]).name for argv in calls if argv[1:3] == ["worktree", "remove"]]
        self.assertEqual(removed, [] if error else ["review-7-a1b2c3d4e"])
        return out.getvalue(), archived, at_archive, error

    def test_the_result_is_printed_before_anything_is_archived(self):
        printed, archived, at_archive, error = self.review()
        self.assertIsNone(error)
        self.assertEqual(printed, "Verdict: clean\nroot\n")
        self.assertEqual(archived, ["root"])
        self.assertEqual(at_archive[0], "Verdict: clean\n")

    def test_an_answer_without_a_verdict_leaves_the_chat_and_the_worktree(self):
        printed, archived, _, error = self.review(answer="Tests are still running.")
        self.assertEqual((printed, archived), ("Tests are still running.\n", []))
        self.assertIn("no verdict", error)

    def test_the_reviewer_cannot_start_chats_of_its_own(self):
        self.assertNotIn("start_agent", astra_review.TOOLS.split(","))

    def test_an_unread_result_leaves_the_chat_and_the_worktree(self):
        for failing in ("wait", "read-result"):
            with self.subTest(failing):
                printed, archived, _, error = self.review(failing)
                self.assertEqual((printed, archived), ("", []))
                self.assertIn("Request key key-1", error)


if __name__ == "__main__":
    unittest.main()
