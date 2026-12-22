import re
import unittest
from itertools import product
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/screens.yml"


class ScreensWorkflowTest(unittest.TestCase):
    def test_a_capture_with_a_failed_state_is_never_published(self):
        steps = re.split(r"(?m)^      - ", WORKFLOW.read_text())
        publish = next(step for step in steps if step.startswith("name: Publish the screens"))
        self.assertNotIn("always()", publish)
        self.assertNotIn("failure()", publish)
        self.assertNotIn("continue-on-error", "".join(step for step in steps if step.startswith("name: Capture")))

    def test_the_capture_starts_only_for_a_ready_pr_whose_body_can_name_states(self):
        condition = re.search(r"(?m)^    if: \$\{\{ (.*) \}\}$", WORKFLOW.read_text())[1]
        expression = (condition.replace("!github.event.pull_request.draft", "not draft")
                      .replace("github.event.pull_request.head.repo.full_name", "head_repo")
                      .replace("github.event.pull_request.body", "body")
                      .replace("github.event.changes.body != null", "body_edited")
                      .replace("github.event.action", "action")
                      .replace("github.repository", "'o/r'")
                      .replace("&&", "and").replace("||", "or"))
        bodies = {None: False, "": False, "No screen change: docs": False, "Goal\nScreens: overview": True,
                  "screens: overview": True}
        events = product(bodies, (False, True), ("o/r", "fork/r"),
                         ("opened", "synchronize", "reopened", "ready_for_review", "edited"), (False, True))
        for body, draft, head_repo, action, body_edited in events:
            with self.subTest(body=body, draft=draft, head_repo=head_repo, action=action, body_edited=body_edited):
                starts = eval(expression, {"__builtins__": {}, "draft": draft, "head_repo": head_repo,
                                           "body": body, "body_edited": body_edited, "action": action,
                                           "contains": lambda text, part: part.lower() in (text or "").lower()})
                self.assertEqual(starts, bodies[body] and not draft and head_repo == "o/r"
                                 and (action != "edited" or body_edited))


if __name__ == "__main__":
    unittest.main()
