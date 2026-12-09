import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/screens.yml"


class ScreensWorkflowTest(unittest.TestCase):
    def test_a_capture_with_a_failed_state_is_never_published(self):
        steps = re.split(r"(?m)^      - ", WORKFLOW.read_text())
        publish = next(step for step in steps if step.startswith("name: Publish the screens"))
        self.assertNotIn("always()", publish)
        self.assertNotIn("failure()", publish)
        self.assertNotIn("continue-on-error", "".join(step for step in steps if step.startswith("name: Capture")))


if __name__ == "__main__":
    unittest.main()
