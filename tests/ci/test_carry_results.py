import json
import tempfile
import unittest
from pathlib import Path

import carry_results
from ci_plan import plan
from docs_only import ChangeKind
from select_tests import FIXTURE_COVERS


class CarriedTest(unittest.TestCase):
    def carried(self, fast, passed, since):
        entry = {"head": "h", "main": "m", "targets": passed}
        return carry_results.carried(entry, fast, lambda base: {"fast_targets": since}, tested=lambda e: "tested")

    def test_carries_passed_targets_the_new_diff_cannot_reach(self):
        self.assertEqual(self.carried(["check", "a-integration", "b-integration"],
                                      ["check", "a-integration", "b-integration"], ["check"]),
                         ["a-integration", "b-integration"])

    def test_fixture_coverage_invalidates_passes_but_cannot_grant_them(self):
        for suite, covered in FIXTURE_COVERS.items():
            broad = [suite, "test-logic"]
            narrow = [*covered, "test-logic"]
            with self.subTest(suite=suite):
                self.assertEqual(self.carried(narrow, narrow, [suite]), ["test-logic"])
                self.assertEqual(self.carried(narrow, broad, []), ["test-logic"])
                self.assertEqual(self.carried(broad, narrow, []), ["test-logic"])
            for case in covered:
                with self.subTest(suite=suite, case=case):
                    self.assertEqual(self.carried(broad, broad, [case]), ["test-logic"])
                    self.assertEqual(self.carried(narrow, narrow, [case]), sorted(set(narrow) - {case}))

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

    def test_never_a_later_run(self):
        self.assertEqual(lookup([run(12), run(9)], {12}), (None, None))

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


class DownloadTest(unittest.TestCase):
    def serve(self, first_status):
        import http.server, io as stdio, threading, zipfile as zf
        archive = stdio.BytesIO()
        with zf.ZipFile(archive, "w") as z:
            z.writestr("pr-results.json", json.dumps({"pr": 7}))
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append((self.path, self.headers.get("Authorization")))
                if self.path == "/zip":
                    self.send_response(first_status)
                    self.send_header("Location", f"http://127.0.0.1:{server.server_port}/blob")
                    self.end_headers()
                    return
                self.send_response(200)
                self.end_headers()
                self.wfile.write(archive.getvalue())

            def log_message(self, *args):
                pass
        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        _, download = carry_results.github("secret")
        return lambda: download(f"http://127.0.0.1:{server.server_port}/zip"), seen

    def test_the_signed_download_never_sees_the_token(self):
        download, seen = self.serve(302)
        self.assertEqual(download(), {"pr": 7})
        self.assertEqual(seen, [("/zip", "Bearer secret"), ("/blob", None)])

    def test_any_other_answer_is_no_record(self):
        for status, error in ((404, OSError), (200, ValueError)):
            with self.subTest(status=status):
                download, _ = self.serve(status)
                with self.assertRaises(error):
                    download()
