import unittest

import screens_recheck
from pr_run import Attempt
from test_admission_notice import ADMISSION, HEAD, REPO, SCREEN_RETRY, job, plan, pull, run


class ScreensRecheckTest(unittest.TestCase):
    def execute(self, *attempts, clock=lambda: 0):
        snapshots = iter(attempts)
        self.posts = []

        def read(repo, number, head):
            return pull(number), next(snapshots, attempts[-1]), []

        def api(method, path):
            self.assertEqual(method, "POST")
            self.posts.append(path)

        return screens_recheck.recheck(REPO, 5, HEAD, read=read, api=api, sleep=lambda _: None, clock=clock)

    def test_admission_decisions_depend_on_status_and_deadline(self):
        for status, conclusion, expired, expected in (("queued", None, False, "stop"),
                                                       ("in_progress", None, False, "wait"),
                                                       ("in_progress", None, True, "stop"),
                                                       ("completed", "success", False, "stop"),
                                                       ("completed", "failure", False, "rerun")):
            with self.subTest(status=status, conclusion=conclusion, expired=expired):
                attempt = Attempt(run(51, 5), [plan(5), dict(ADMISSION, status=status, conclusion=conclusion)])
                actual, _ = screens_recheck.decide(pull(5), REPO, HEAD, attempt, [], expired)
                self.assertEqual(actual, expected)

    def test_scr_11_publication_rechecks_only_the_current_admission(self):
        failed = Attempt(run(51, 5), [ADMISSION])
        queued = dict(ADMISSION, id=17, status="queued", conclusion=None)
        for fresh in (Attempt(run(62, 5, status="in_progress"), [queued]),
                      Attempt(run(51, 5, status="in_progress", run_attempt=2), [queued]),
                      Attempt(run(51, 5), [dict(ADMISSION, conclusion="success")])):
            with self.subTest(fresh=fresh):
                self.execute(failed, fresh)
                self.assertEqual(self.posts, [])

    def test_admission_that_already_started_is_observed_to_completion(self):
        pending = Attempt(run(51, 5, status="in_progress"), [dict(ADMISSION, status="in_progress", conclusion=None)])
        for conclusion, expected in (("failure", [f"repos/{REPO}/{SCREEN_RETRY}"]), ("success", [])):
            with self.subTest(conclusion=conclusion):
                self.execute(pending, Attempt(run(51, 5), [dict(ADMISSION, conclusion=conclusion)]))
                self.assertEqual(self.posts, expected)

    def test_pending_or_missing_admission_will_read_published_screens(self):
        for jobs in ([], [dict(ADMISSION, status="queued", conclusion=None)]):
            self.execute(Attempt(run(51, 5, status="in_progress"), jobs))
            self.assertEqual(self.posts, [])

    def test_timeout_warns_without_retry(self):
        pending = Attempt(run(51, 5, status="in_progress"), [dict(ADMISSION, status="in_progress", conclusion=None)])
        ticks = iter((0, 421))
        self.assertIn("::warning::", self.execute(pending, clock=lambda: next(ticks)))
        self.assertEqual(self.posts, [])

    def test_published_screens_resume_a_plan_that_missed_them(self):
        screen = screens_recheck.PLAN_SCREEN_CHECK
        running = job(12, "plan", None, "PR admission trigger 5 ready", screen)
        running["status"] = running["steps"][-1]["status"] = "in_progress"
        pending = Attempt(run(51, 5, status="in_progress"), [running])
        for conclusion, expected in (("failure", [f"repos/{REPO}/actions/jobs/12/rerun"]), ("success", [])):
            with self.subTest(conclusion=conclusion):
                finished = job(12, "plan", conclusion, "PR admission trigger 5 ready", screen)
                result = self.execute(pending, Attempt(run(51, 5), [finished]))
                self.assertEqual(self.posts, expected)
                if expected:
                    self.assertEqual(result, "Rerun plan in run 51")


if __name__ == "__main__":
    unittest.main()
