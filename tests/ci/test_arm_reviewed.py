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

    def test_a_retargeted_pr_is_armed_only_when_it_holds_each_merged_parents_final_head(self):
        commits = {"c1": [{"number": 7, "merged_at": None, "head": {"sha": "h7"}},
                          {"number": 5, "merged_at": "2026-12-07T10:00:00Z", "head": {"sha": "p5"}}],
                   "c2": [{"number": 7, "merged_at": None, "head": {"sha": "h7"}},
                          {"number": 4, "merged_at": "2026-12-07T09:00:00Z", "head": {"sha": "p4"}}]}
        for contained, missing in (({"p5", "p4"}, []), ({"p4"}, [5]), (set(), [4, 5])):
            with self.subTest(contained=contained):
                def api(method, path):
                    if path.startswith("repos/DivyanshGolyan/rui/pulls/7/commits?"):
                        return [{"sha": "c1"}, {"sha": "c2"}] if "page=1" in path else []
                    if "/commits/" in path:
                        return commits[path.rsplit("/", 2)[1]]
                    base = path.rsplit("/", 1)[1].split("...")[0]
                    return {"status": "ahead" if base in contained else "diverged"}
                self.assertEqual(arm_reviewed.missing_parents(api, {"number": 7, "head": {"sha": "h7"}}), missing)
        lone = lambda method, path: [{"sha": "c1"}] if "page=1" in path else [{"number": 7, "merged_at": None}]
        self.assertEqual(arm_reviewed.missing_parents(lone, {"number": 7, "head": {"sha": "h7"}}), [])


if __name__ == "__main__":
    unittest.main()
