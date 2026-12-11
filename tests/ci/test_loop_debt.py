import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from loop_debt import MESSAGE, debt_growth, growth, marks


class LoopDebtTest(unittest.TestCase):
    def test_repository_debt_does_not_grow_from_trusted_base(self):
        self.assertEqual(debt_growth(), [])

    def test_debt_may_shrink_or_hold_but_never_grow(self):
        for trusted, current, grows in ((5, 4, False), (5, 5, False), (0, 0, False), (5, 6, True), (0, 1, True)):
            with self.subTest(trusted=trusted, current=current):
                expected = [MESSAGE.format(trusted=trusted, current=current)] if grows else []
                self.assertEqual(growth(trusted, current), expected)

    def test_a_mark_counts_once_per_statement_line(self):
        self.assertEqual(marks("const a = rsql.Read(.{\n    .loop_debt = true,\n});\n"), 1)
        self.assertEqual(marks("const a = rsql.Read(.{ .loop_debt = true, .sql = \"SELECT 1\" });\n"), 1)
        self.assertEqual(marks("const a = rsql.Read(.{\n    .loop_debt = false,\n});\n"), 0)
        self.assertEqual(marks("const a = rsql.Read(.{\n    .loop_debt = true,\n});\nconst b = rsql.Write(.{\n    .loop_debt = true,\n});\n"), 2)


if __name__ == "__main__":
    unittest.main()
