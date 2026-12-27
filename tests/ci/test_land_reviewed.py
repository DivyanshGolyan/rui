from pathlib import Path
import subprocess
import unittest

import land_reviewed
import open_pr
from pr_timeline import REPO
from test_merge_review import pull_page, summary

HEAD = "e" * 40
NEXT = "f" * 40


class LandReviewedTest(unittest.TestCase):
    def setUp(self):
        self.pr = {"number": 7, "node_id": "PR_7", "state": "open", "base": {"ref": "main"}, "draft": False,
                   "head": {"repo": {"full_name": REPO}, "ref": "fix", "sha": HEAD}, "commits": 1,
                   "auto_merge": None, "user": {"login": "DivyanshGolyan"}}
        self.run = {"event": "pull_request", "name": "Selected checks", "head_sha": HEAD, "run_number": 7,
                    "id": 78, "run_attempt": 2, "status": "completed", "conclusion": "success",
                    "pull_requests": [{"number": 7, "head": {"sha": HEAD}}]}
        self.runs = [self.run]
        self.job = {"name": "admission", "id": 44, "head_sha": HEAD, "status": "completed",
                    "conclusion": "success", "completed_at": "2026-11-25T10:03:01Z"}
        self.check = self.job.copy()
        self.other = []
        self.writes = []
        self.current = HEAD
        self.open = True
        self.comments = [summary(HEAD)]
        self.review_reads = 0
        self.threads = []
        self.thread_reads = 0
        self.wakeups = []

    def api(self, method, path, fields=()):
        if method == "PUT":
            self.assertEqual(path, f"repos/{REPO}/pulls/7/merge")
            if not self.open or self.current != dict(fields)["sha"]:
                raise subprocess.CalledProcessError(1, ["gh"], stderr="changed")
            self.writes.append(dict(fields))
            self.open = False
            return {"merged": True}
        if method == "POST":
            if path == f"repos/{REPO}/actions/workflows/arm-reviewed.yml/dispatches":
                self.assertEqual(dict(fields), {"ref": "main"})
                self.wakeups.append(land_reviewed.attempt(self.api, 7))
                return None
            self.assertEqual(path, "graphql")
            if "resolveReviewThread" in dict(fields)["query"]:
                thread = next(t for t in self.threads if t["id"] == dict(fields)["id"])
                self.assertIs(thread["isResolved"], False)
                thread["isResolved"] = True
                return {"data": {"resolveReviewThread": {"thread": thread}}}
            if "reviewThreads" in dict(fields)["query"]:
                self.thread_reads += 1
                pr = {"state": "OPEN", "isDraft": False, "headRefOid": HEAD, "baseRefName": "main", "baseRefOid": NEXT}
                return pull_page(fields, pr, self.threads)
            self.assertIn("disablePullRequestAutoMerge", dict(fields)["query"])
            self.writes.append(dict(fields)["id"])
            return {"data": {"disablePullRequestAutoMerge": {"pullRequest": {"autoMergeRequest": None}}}}
        self.assertEqual(method, "GET")
        if path.endswith("pulls/7"):
            return self.pr
        if "/issues/7/comments?" in path:
            self.review_reads += 1
            return self.comments
        if "/pulls/7/reviews?" in path:
            return []
        if "/actions/workflows/check.yml/runs?" in path:
            self.assertIn("head_sha=" + HEAD, path)
            return {"total_count": len(self.runs), "workflow_runs": self.runs}
        if "/actions/runs/78/attempts/2/jobs?" in path:
            return {"total_count": 1, "jobs": [self.job]}
        if f"/commits/{HEAD}/check-runs?" in path:
            return {"total_count": 1 + len(self.other), "check_runs": [self.check, *self.other]}
        if f"/compare/main...{HEAD}?" in path:
            return {"commits": [{"sha": HEAD}]}
        if f"/commits/{HEAD}/pulls?" in path:
            return [self.pr]
        self.fail(path)

    def test_an_event_after_the_checks_rechecks_review_and_merges_the_exact_head_once(self):
        self.comments.clear()
        self.assertIn("no completed review", land_reviewed.attempt(self.api, 7))
        self.assertEqual(self.writes, [])
        self.comments.append(summary(HEAD))
        self.assertIn("merged", land_reviewed.attempt(self.api, 7))
        self.assertEqual(self.review_reads, 2)
        with self.assertRaises(subprocess.CalledProcessError):
            land_reviewed.attempt(self.api, 7)
        self.assertEqual(self.writes, [{"sha": HEAD, "merge_method": "squash"}])

    def test_resolving_last_wakes_main_after_the_clean_review_and_admission(self):
        self.threads = [{"id": "first", "isResolved": False}, {"id": "last", "isResolved": False}]
        self.assertIn("unresolved", land_reviewed.attempt(self.api, 7))
        open_pr.resolve(self.api, REPO, self.pr, HEAD, ["first"])
        self.assertEqual(self.writes, [])
        open_pr.resolve(self.api, REPO, self.pr, HEAD, ["first", "last"])
        self.assertIn("merged", self.wakeups[-1])
        self.assertEqual(self.writes, [{"sha": HEAD, "merge_method": "squash"}])

    def test_resolving_the_last_open_thread_allows_landing_across_page_boundaries(self):
        for count, pages in ((100, 1), (101, 2), (201, 3)):
            with self.subTest(count=count):
                self.setUp()
                self.threads = [{"id": str(i), "isResolved": i != count} for i in range(1, count + 1)]
                self.assertIn("unresolved", land_reviewed.attempt(self.api, 7))
                reads = self.thread_reads
                open_pr.resolve(self.api, REPO, self.pr, HEAD, ["1", str(count), str(count)])
                self.assertIn("merged", self.wakeups[-1])
                self.assertEqual(self.writes, [{"sha": HEAD, "merge_method": "squash"}])
                self.assertEqual(reads, pages)

    def test_both_commands_refuse_incomplete_or_inconsistent_thread_pages_before_writing(self):
        def broken(method, path, fields=()):
            if method != "GET" and (path != "graphql" or "reviewThreads" not in dict(fields)["query"]):
                self.fail(f"Unexpected write to {path}")
            result = self.api(method, path, fields)
            if path != "graphql":
                return result
            pull = result["data"]["repository"]["pullRequest"]
            page = pull["reviewThreads"]
            if page["nodes"][0]["id"] != "101":
                return result
            if section == "transport":
                raise OSError("offline")
            target = {"reply": result, "pr": pull, "threads": page, "info": page["pageInfo"], "node": page["nodes"][0]}
            target[section][key] = value
            return result

        for section, key, value in (
            ("transport", None, None), ("reply", "errors", ["partial"]),
            ("pr", "headRefOid", NEXT), ("pr", "baseRefOid", HEAD), ("pr", "baseRefName", "parent"),
            ("pr", "state", "CLOSED"), ("pr", "isDraft", True),
            ("pr", "timelineItems", {"nodes": [{"createdAt": "2026-11-25T09:55:00Z"}]}),
            ("threads", "totalCount", 202), ("threads", "nodes", []), ("node", "id", "1"),
            ("node", "id", ""), ("node", "isResolved", 1), ("info", "hasNextPage", False),
            ("info", "hasNextPage", 1), ("info", "endCursor", None), ("info", "endCursor", "cursor/100"),
        ):
            with self.subTest(section=section, key=key, value=value):
                self.thread_reads = 0
                self.threads = [{"id": str(i), "isResolved": True} for i in range(1, 202)]
                self.assertTrue(land_reviewed.attempt(broken, 7))
                self.threads[0]["isResolved"] = False
                with self.assertRaises((OSError, ValueError)):
                    open_pr.resolve(broken, REPO, self.pr, HEAD, ["1"])
                self.assertEqual(self.thread_reads, 4)

    def test_resolving_first_still_waits_for_the_final_check_or_review(self):
        for pending in ("admission", "review"):
            with self.subTest(pending=pending):
                self.setUp()
                self.threads = [{"id": "last", "isResolved": False}]
                if pending == "admission":
                    self.run["status"] = "in_progress"
                else:
                    self.comments.clear()
                open_pr.resolve(self.api, REPO, self.pr, HEAD, ["last"])
                self.assertIn(pending, self.wakeups[-1])
                self.assertEqual(self.writes, [])
                self.comments = [summary(HEAD)]
                self.run["status"] = "completed"
                self.assertIn("merged", land_reviewed.attempt(self.api, 7))

    def test_resolving_checks_all_ids_and_the_published_head_before_any_writes(self):
        self.threads = [{"id": "here", "isResolved": False}]
        for head, ids in ((NEXT, ["here"]), (HEAD, ["here", "elsewhere"])):
            with self.assertRaises(ValueError):
                open_pr.resolve(self.api, REPO, self.pr, head, ids)
        self.assertEqual(self.threads, [{"id": "here", "isResolved": False}])
        self.assertEqual(self.wakeups, [])

    def test_retry_after_a_partial_resolution_or_dispatch_failure_skips_resolved_threads(self):
        def interrupted(method, path, fields=()):
            if path.endswith("/dispatches") or (stop_early and dict(fields).get("id") == "last"):
                raise subprocess.CalledProcessError(1, ["gh"])
            return self.api(method, path, fields)

        stop_early = True
        ids = ["first", "last"]
        self.threads = [{"id": name, "isResolved": False} for name in ids]
        with self.assertRaises(subprocess.CalledProcessError):
            open_pr.resolve(interrupted, REPO, self.pr, HEAD, ids)
        self.assertEqual([t["isResolved"] for t in self.threads], [True, False])
        stop_early = False
        with self.assertRaises(subprocess.CalledProcessError):
            open_pr.resolve(interrupted, REPO, self.pr, HEAD, ids)
        self.assertTrue(all(t["isResolved"] for t in self.threads))
        self.assertEqual(self.writes, [])
        open_pr.resolve(self.api, REPO, self.pr, HEAD, ids)
        self.assertEqual(self.writes, [{"sha": HEAD, "merge_method": "squash"}])

    def test_a_moved_head_never_inherits_the_merge(self):
        self.assertIn("current head", land_reviewed.manual_refusal(7, NEXT, self.api))
        self.current = NEXT
        with self.assertRaises(subprocess.CalledProcessError):
            land_reviewed.attempt(self.api, 7)
        self.assertEqual(self.writes, [])

    def test_an_earlier_success_never_covers_a_later_failure_rerun_or_other_candidate(self):
        for change in (dict(head_sha=NEXT), dict(status="queued"), dict(status="in_progress"),
                       dict(conclusion="failure"), dict(pull_requests=[])):
            newer = dict(self.run, run_number=8, **change)
            for runs in ([self.run, newer], [newer, self.run]):
                self.runs = runs
                self.assertIn("admission", land_reviewed.attempt(self.api, 7))
        self.runs = [self.run]
        for change in (dict(head_sha=NEXT), dict(conclusion="failure"), dict(id=42), dict(name="plan")):
            self.job = dict(self.check, **change)
            self.assertIn("admission", land_reviewed.attempt(self.api, 7))
        self.assertEqual(self.writes, [])

    def test_unread_part_of_any_admission_record_never_confirms_the_merge(self):
        for endpoint in ("/workflows/check.yml/runs?", "/attempts/2/jobs?", "/check-runs?"):
            def partial(method, path, fields=()):
                result = self.api(method, path, fields)
                if endpoint in path:
                    result["total_count"] += 1
                return result
            with self.subTest(endpoint=endpoint):
                self.assertFalse(land_reviewed.admitted(partial, 7, HEAD))
        self.assertEqual(self.writes, [])

    def test_an_indeterminate_parent_relationship_stops_landing(self):
        def partial(method, path, fields=()):
            if f"/commits/{HEAD}/pulls?" in path:
                return [{"number": 9}]
            return self.api(method, path, fields)
        with self.assertRaises((KeyError, ValueError)):
            land_reviewed.attempt(partial, 7)
        self.assertEqual(self.writes, [])

    def test_late_reviews_and_reruns_wake_the_same_trusted_main_job(self):
        workflow = (Path(__file__).resolve().parents[2] / ".github/workflows/arm-reviewed.yml").read_text()
        for part in ("issue_comment:", "types: [created, edited]", "workflow_run:", "workflows: [Selected checks]",
                     "types: [completed]", "workflow_dispatch:", "push:", "branches: [main]", "ref: refs/heads/main",
                     "sparse-checkout: tests/ci", "persist-credentials: false", "cancel-in-progress: false",
                     "run: python3 -B tests/ci/land_reviewed.py"):
            self.assertIn(part, workflow)
        for part in ("pull_request_target:", "download-artifact", "run: ${{", "ref: ${{", "contents: write"):
            self.assertNotIn(part, workflow)

    def test_a_failed_draft_check_on_this_sha_does_not_hide_a_later_ready_check(self):
        self.other = [dict(self.job, id=42, conclusion="failure", completed_at="2026-11-25T09:00:00Z")]
        self.assertTrue(land_reviewed.admitted(self.api, 7, HEAD))
        self.other[0]["completed_at"] = "2026-11-25T11:00:00Z"
        self.assertFalse(land_reviewed.admitted(self.api, 7, HEAD))
        self.other[0].update(status="in_progress", completed_at=None)
        self.assertFalse(land_reviewed.admitted(self.api, 7, HEAD))

    def test_missing_or_stale_attempt_data_cannot_authorize_a_later_attempt(self):
        for change in (dict(id=12), dict(conclusion="failure"), dict(status="in_progress"), dict(head_sha=NEXT)):
            with self.subTest(change=change):
                self.check = dict(self.job, **change)
                self.assertIn("admission", land_reviewed.attempt(self.api, 7))
        self.check = self.job.copy()
        self.pr["commits"] += 1
        with self.assertRaisesRegex(ValueError, "incomplete"):
            land_reviewed.attempt(self.api, 7)
        self.assertEqual(self.writes, [])

    def test_only_reviewed_owner_prs_need_their_old_authorization_removed(self):
        self.pr["auto_merge"] = {"merge_method": "squash"}
        for field, key, value in (("base", "ref", "parent"), ("user", "login", "other"),
                                  ("head", "ref", "statement-table/main"), ("head", "ref", "model-catalog/main")):
            old = self.pr[field][key]
            self.pr[field][key] = value
            land_reviewed.attempt(self.api, 7)
            self.pr[field][key] = old
        self.assertEqual(self.writes, [])
        self.assertIn("disabled", land_reviewed.attempt(self.api, 7))
        self.assertEqual(self.writes, ["PR_7"])
        self.assertEqual(self.review_reads, 0)

    def test_a_retargeted_pr_lands_only_when_it_holds_each_merged_parents_final_head(self):
        commits = {"c1": [{"number": 7, "merged_at": None, "head": {"sha": "h7"}},
                          {"number": 5, "merged_at": "2026-12-07T10:00:00Z", "head": {"sha": "p5"}}],
                   "c2": [{"number": 7, "merged_at": None, "head": {"sha": "h7"}},
                          {"number": 4, "merged_at": "2026-12-07T09:00:00Z", "head": {"sha": "p4"}}]}
        listed = [{"sha": "c1"}, *({"sha": f"own{n}"} for n in range(300)), {"sha": "c2"}]
        for contained, missing in (({"p5", "p4"}, []), ({"p4"}, [5]), (set(), [4, 5])):
            with self.subTest(contained=contained):
                def api(method, path):
                    if path.startswith("repos/DivyanshGolyan/rui/compare/main...c2?"):
                        page = int(path.rsplit("=", 1)[1])
                        return {"commits": listed[(page - 1) * 100:page * 100]}
                    if "/commits/" in path:
                        return commits.get(path.rsplit("/", 2)[1], [])
                    base = path.rsplit("/", 1)[1].split("...")[0]
                    return {"status": "ahead" if base in contained else "diverged"}
                self.assertEqual(land_reviewed.missing_parents(api, {"number": 7, "base": {"ref": "main"}, "head": {"sha": "c2"}, "commits": len(listed)}), missing)
        lone = lambda method, path: {"commits": [{"sha": "c1"}]} if "/compare/main...c1?" in path else [{"number": 7, "merged_at": None}]
        self.assertEqual(land_reviewed.missing_parents(lone, {"number": 7, "base": {"ref": "main"}, "head": {"sha": "c1"}, "commits": 1}), [])


if __name__ == "__main__":
    unittest.main()
