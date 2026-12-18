from pathlib import Path
import sys
import unittest

import formal_evidence

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "formal"))
import check  # noqa: E402


class FormalModelsTest(unittest.TestCase):
    def test_known_finding_requires_its_own_violation(self):
        self.assertIsNone(check.known_finding_failure("example", "SavedOnce", "SavedOnce"))
        self.assertEqual("example: known finding SavedOnce now holds; move it to the holding list",
                         check.known_finding_failure("example", "SavedOnce", None))
        for other in ("NoDeadlock", "NoGapInSavedWork", "a temporal property"):
            with self.subTest(other=other):
                self.assertEqual(f"example: expected SavedOnce to break, got {other}",
                                 check.known_finding_failure("example", "SavedOnce", other))

    def test_models_hold_findings_stand_and_mutations_fail(self):
        self.assertEqual([], formal_evidence.verify(check))


if __name__ == "__main__":
    unittest.main()
