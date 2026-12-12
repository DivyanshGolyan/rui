import unittest
from pathlib import Path

import generated_pr


def publish(open_prs):
    return generated_pr.commands("o/r", "bot/main", "Regenerate", "body.md", ["a.zig", "b.zig"], "t", open_prs)


class GeneratedPrTest(unittest.TestCase):
    def test_a_first_run_opens_the_pr_and_a_later_run_only_updates_its_branch(self):
        for open_prs, creates in ((0, True), (1, False)):
            with self.subTest(open_prs=open_prs):
                steps = publish(open_prs)
                self.assertIn(["git", "add", "a.zig", "b.zig"], steps)
                self.assertIn(["git", "push", "--force", "https://x-access-token:t@github.com/o/r.git", "bot/main"], steps)
                self.assertEqual(any(step[:3] == ["gh", "pr", "create"] for step in steps), creates)
                self.assertEqual(steps[-2:], [["gh", "pr", "ready", "bot/main", "--repo", "o/r"],
                                              ["gh", "pr", "merge", "bot/main", "--repo", "o/r", "--auto", "--squash"]])

    def test_every_generated_file_workflow_publishes_through_it(self):
        for name in ("statement-table.yml", "model-catalog.yml"):
            with self.subTest(workflow=name):
                text = (Path(__file__).resolve().parents[2] / ".github/workflows" / name).read_text()
                self.assertIn("python3 -B tests/ci/generated_pr.py", text)
                self.assertNotIn("gh pr create", text)


if __name__ == "__main__":
    unittest.main()
