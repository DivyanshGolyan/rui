import json
import tempfile
import unittest
from pathlib import Path

import carry_results
from ci_plan import plan
from docs_only import ChangeKind


class CarriedTest(unittest.TestCase):
    def carried(self, fast, passed, since):
        entry = {"head": "h", "main": "m", "targets": passed}
        return carry_results.carried(entry, fast, lambda base: {"fast_targets": since}, tested=lambda e: "tested")

    def test_carries_passed_targets_the_new_diff_cannot_reach(self):
        self.assertEqual(self.carried(["check", "a-integration", "b-integration"],
                                      ["check", "a-integration", "b-integration"], ["check"]),
                         ["a-integration", "b-integration"])

    def test_never_carries_what_the_earlier_run_did_not_pass(self):
        self.assertEqual(self.carried(["check", "a-integration"], ["check"], []), ["check"])
        self.assertEqual(self.carried(["check"], ["check"], ["check"]), [])

    def test_never_carries_a_target_outside_this_push(self):
        self.assertEqual(self.carried(["check"], ["check", "old-integration"], []), ["check"])

    def test_record_keeps_ran_and_carried_targets(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "pr-results.json"
            carry_results.record(path, 7, "h", "m", {"b", "a"})
            self.assertEqual(json.loads(path.read_text()), {"pr": 7, "head": "h", "main": "m", "targets": ["a", "b"]})


class CarryPlanTest(unittest.TestCase):
    def test_a_ready_pr_runs_only_what_it_cannot_carry(self):
        from test_ci_plan import selection
        chosen = selection()
        fast = list(chosen["fast_targets"])
        result = plan(chosen, event_name="pull_request", draft=False, promotion=False,
                      change_kind=ChangeKind.NORMAL, carried=fast[1:] + ["not-selected"])
        self.assertEqual(result.outputs["targets"], fast[:1])
        self.assertEqual(result.outputs["carried"], sorted(fast[1:]))

    def test_promotion_never_carries(self):
        from test_ci_plan import selection
        chosen = selection()
        result = plan(chosen, event_name="workflow_dispatch", draft=False, promotion=True,
                      change_kind=ChangeKind.NORMAL, carried=list(chosen["fast_targets"]))
        self.assertEqual(result.outputs["carried"], [])


def run(number, repo="o/r"):
    # GitHub: the workflow runs list leaves pull_requests empty, even for same-repository PRs.
    return {"id": number, "head_repository": {"full_name": repo}, "pull_requests": []}


def lookup(runs, recorded, expired=()):
    def api(path):
        if "/workflows/" in path:
            return {"workflow_runs": runs}
        found = int(path.split("/runs/")[1].split("/")[0])
        return {"artifacts": [{"expired": found in expired, "archive_download_url": f"u{found}"}]
                if found in recorded else []}
    return carry_results.previous(api, "o/r", "b", 9)


class PreviousTest(unittest.TestCase):
    def test_newest_earlier_recorded_run_of_this_pr(self):
        self.assertEqual(lookup([run(9), run(3), run(2), run(1)], {9, 2, 1}), ("u2", 2))

    def test_never_a_fork(self):
        self.assertEqual(lookup([run(2, repo="fork/r")], {2}), (None, None))

    def test_never_another_prs_record(self):
        with self.assertRaises(ValueError):
            carry_results.owned({"pr": 8, "head": "h", "main": "m", "targets": []}, 7)
        self.assertEqual(carry_results.owned({"pr": 7}, 7), {"pr": 7})

    def test_never_an_expired_record(self):
        self.assertEqual(lookup([run(2)], {2}, expired={2}), (None, None))

    def test_a_record_must_name_commits(self):
        with self.assertRaises(ValueError):
            carry_results.candidate({"head": "--upload-pack=x", "main": "0" * 40})


if __name__ == "__main__":
    unittest.main()
