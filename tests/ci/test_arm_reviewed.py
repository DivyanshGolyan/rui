import unittest

import arm_reviewed


def pr(number, base="main", draft=False, armed=False, author="DivyanshGolyan"):
    return {"number": number, "base": {"ref": base}, "draft": draft,
            "auto_merge": {"merge_method": "squash"} if armed else None, "user": {"login": author}}


class ArmReviewedTest(unittest.TestCase):
    def test_arms_only_ready_unarmed_owner_prs_into_main_with_a_clean_review(self):
        prs = [pr(1), pr(2, base="parent"), pr(3, draft=True), pr(4, armed=True),
               pr(5, author="someone"), pr(6)]
        asked = []
        refusal = lambda number: asked.append(number) or ("findings" if number == 6 else None)
        self.assertEqual(arm_reviewed.to_arm(prs, refusal), [1])
        self.assertEqual(asked, [1, 6])


if __name__ == "__main__":
    unittest.main()
