import argparse
import copy
import json
import tempfile
from pathlib import Path
import unittest

import merge_review
import open_pr
from pr_timeline import CODEX, review_outcomes

FIXTURES = json.loads(Path(__file__).with_name("merge_review_fixtures.json").read_text())


def verdict(findings, when, association="OWNER", marker="sonnet", login="DivyanshGolyan"):
    state = {"commit_sha": "7ba38bdf89613a8cf19174af1cc3dc840f92bfa9", "has_unresolved_findings": findings}
    return {"user": {"login": login}, "author_association": association, "created_at": when,
            "body": f"## Review\n<!-- {marker}-review-state:v1 {json.dumps(state)} -->"}


def usage_failure(sha):
    failed, limit = copy.deepcopy(FIXTURES["2302"])
    failed["node_id"], limit["node_id"] = "summary", "notice"
    failed["body"] = failed["body"].replace("11c8540936b5a2b4643070364da113443db36a83", sha)
    return failed, limit


def posted_interim(sha, failed, findings=None):
    proof = {"summary": "summary", "failed_at": merge_review.code_review_time(failed), "notice": "notice"}
    return dict(verdict(False, WHEN), body=open_pr.review_comment(sha, "agent", findings, evidence=proof))


def refusal(comments, reviews=()):
    return merge_review.refusal(7, review_outcomes(comments, list(reviews), 7, warn=lambda message: None))


class MergeReviewTest(unittest.TestCase):
    def test_pull_requests_merged_with_no_review_are_refused(self):
        for number in ("2302", "2289"):
            with self.subTest(pr=number):
                reason = refusal(copy.deepcopy(FIXTURES[number]))
                self.assertIn("has no completed review", reason)
                self.assertIn("open_pr.py review", reason)

    def test_a_clean_review_passes_whoever_gave_it(self):
        self.assertIsNone(refusal([verdict(False, "2026-11-25T10:00:00Z")]))
        self.assertIsNone(refusal([verdict(False, "2026-11-25T10:00:00Z", marker="opus")]))

    def test_the_latest_review_decides(self):
        comments = [verdict(False, "2026-11-25T10:00:00Z"), verdict(True, "2026-11-25T11:00:00Z")]
        self.assertIn("unresolved findings", refusal(comments))
        self.assertIsNone(refusal(comments + [verdict(False, "2026-11-25T12:00:00Z")]))

    def test_a_marker_from_a_non_maintainer_never_counts(self):
        forged = verdict(False, "2026-11-25T10:00:00Z", association="NONE", login="stranger")
        self.assertIn("has no completed review", refusal([forged]))

    def test_a_bare_codex_receipt_is_not_a_review(self):
        receipt = {"user": {"login": "chatgpt-codex-connector[bot]"}, "author_association": "NONE",
                   "created_at": "2026-11-25T10:00:00Z",
                   "body": "<!-- codex-review-receipt:v1 -->\n**Reviewed commit:** `7ba38bdf89`"}
        self.assertIn("has no completed review", refusal([receipt]))

    def test_a_malformed_marker_is_named_in_the_refusal(self):
        broken = verdict(False, "2026-11-25T10:00:00Z")
        broken["body"] = broken["body"].replace('"has_unresolved_findings": false', '"has_unresolved_findings": <true|false>')
        ignored = []
        outcomes = review_outcomes([broken], [], 7, warn=ignored.append)
        reason = merge_review.refusal(7, outcomes, ignored)
        self.assertIn("has no completed review", reason)
        self.assertIn("Ignored a malformed marker", reason)


REVIEWED = "a" * 40
HEAD = "b" * 40
BASE = "c" * 40
TREE = "d" * 40
BEFORE = "2026-11-25T09:55:00Z"
WHEN = "2026-11-25T10:00:00Z"
AFTER = "2026-11-25T10:05:00Z"


def summary(sha):
    state = {"code_review": {"commit_sha": sha, "has_unresolved_findings": False, "status": "completed"}}
    return {"user": {"login": CODEX}, "created_at": WHEN,
            "body": f'<!-- codex-review-state:v1 {json.dumps(state)} -->\n**Code Review** <relative-time datetime="{WHEN}">'}


class CoverageTest(unittest.TestCase):
    def setUp(self):
        self.comments = [summary(REVIEWED)]
        self.reviews = []
        self.pr = {"state": "OPEN", "isDraft": False, "headRefOid": HEAD, "baseRefName": "main", "baseRefOid": BASE,
                   "reviewThreads": {"totalCount": 0, "nodes": []}, "timelineItems": {"nodes": []}}
        self.status = "ahead"
        self.tree = TREE
        self.fork = BASE
        self.compared = []
        self.edits = []

    def api(self, method, path, fields=()):
        if path == "graphql":
            self.assertEqual(method, "POST")
            if "userContentEdits" in dict(fields)["query"]:
                self.assertEqual(dict(fields)["id"], "summary")
                return {"data": {"node": {"userContentEdits": {"nodes": self.edits, "totalCount": len(self.edits)}}}}
            return {"data": {"repository": {"pullRequest": self.pr}}}
        self.assertEqual(method, "GET")
        if "/comments?" in path:
            return self.comments
        if "/reviews?" in path:
            return self.reviews
        if "/compare/" in path:
            left, right = path.split("?")[0].split("/")[-1].split("...")
            self.compared.append((left, right))
            fork = left if right != BASE else (self.fork if left == HEAD else BASE)
            tree = self.tree if left == HEAD else TREE
            return {"status": "identical" if left == right else self.status, "merge_base_commit": {"sha": fork},
                    "base_commit": {"sha": left, "commit": {"tree": {"sha": tree}}}}
        self.fail(path)

    def reason(self):
        return merge_review.pr_refusal(7, api=self.api, expected_head=HEAD)

    def usage_limit(self, sha, minute):
        failed, notice = usage_failure(sha)
        when = f"2026-11-25T10:{minute}:00Z"
        failed["body"] = failed["body"].replace("2026-11-25T09:42:51.687001Z", when)
        failed["updated_at"] = when
        notice.update(node_id=f"notice {minute}", created_at=f"2026-11-25T10:{minute}:30Z")
        self.comments = [c for c in self.comments if c.get("node_id") != "summary"] + [failed, notice]

    def stand_in(self, sha, minute, findings=None, fixed=False):
        proof = merge_review.interim_evidence(7, "owner/repo", self.api, sha, fixed)
        if proof:
            body = open_pr.review_comment(sha, "agent", findings, fixed, proof)
            self.comments.append(dict(verdict(False, f"2026-11-25T10:{minute}:00Z"), body=body))
        return proof

    def test_the_trusted_summary_binds_to_the_full_candidate_not_a_receipt_or_claim(self):
        self.comments = [summary(HEAD)]
        self.assertIsNone(self.reason())
        self.assertEqual(self.compared, [])
        for bad in (HEAD[:10], None, "main", "z" * 40):
            with self.subTest(bad=bad):
                self.comments = [summary(bad)]
                self.assertIn("review", self.reason())
        self.assertEqual(self.compared, [])
        self.comments = [summary(HEAD), verdict(False, AFTER)]
        self.assertIn("usage", self.reason())
        self.comments = [summary(HEAD)]
        self.reviews = [{"user": {"login": CODEX}, "state": "COMMENTED", "submitted_at": AFTER, "commit_id": HEAD}]
        self.assertIn("findings", self.reason())

    def test_a_changed_tree_revokes_review_even_with_an_empty_or_truncated_patch(self):
        self.tree = "e" * 40
        self.assertIsNotNone(merge_review.pr_refusal(7, api=self.api))

    def test_history_only_followups_need_both_ancestry_and_the_complete_reviewed_change(self):
        self.assertIsNone(self.reason())
        self.assertCountEqual(self.compared, [(REVIEWED, HEAD), (REVIEWED, BASE), (HEAD, BASE)])
        for field, value in (("tree", "e" * 40), ("tree", None), ("fork", "e" * 40), ("status", "diverged")):
            with self.subTest(field=field):
                old = getattr(self, field)
                setattr(self, field, value)
                self.assertIn("review", self.reason())
                setattr(self, field, old)

    def test_the_latest_base_change_query_covers_manual_and_automatic_retargets_and_forced_updates(self):
        query = " ".join(merge_review.CONTEXT.split())
        for event, kind in (("BASE_REF_CHANGED_EVENT", "BaseRefChangedEvent"),
                            ("AUTOMATIC_BASE_CHANGE_SUCCEEDED_EVENT", "AutomaticBaseChangeSucceededEvent"),
                            ("BASE_REF_FORCE_PUSHED_EVENT", "BaseRefForcePushedEvent")):
            with self.subTest(event=event):
                self.assertRegex(query, rf"timelineItems\(last:1, itemTypes:\[[^]]*\b{event}\b")
                self.assertIn(f"... on {kind} {{ createdAt }}", query)

    def test_a_retarget_requires_a_new_request_even_if_the_old_review_finishes_late(self):
        self.pr["timelineItems"]["nodes"] = [{"createdAt": BEFORE}]
        for sha in (REVIEWED, HEAD):
            with self.subTest(sha=sha):
                self.comments = [summary(sha)]
                self.assertIn("base", self.reason())
                after = "2026-11-25T09:56:00Z"
                ask = {"user": {"login": "owner"}, "author_association": "OWNER", "body": "@codex review for correctness",
                       "created_at": after, "updated_at": after}
                for changes in ({"created_at": BEFORE, "updated_at": BEFORE}, {"created_at": WHEN, "updated_at": WHEN},
                                {"updated_at": AFTER}, {"author_association": "NONE"}, {"body": "quoting @codex review"},
                                {"created_at": None}, {"updated_at": None}):
                    self.comments = [summary(sha), dict(ask, **changes)]
                    self.assertIsNotNone(self.reason())
                self.comments = [summary(sha), ask]
                self.assertIsNone(self.reason())
                self.pr["timelineItems"]["nodes"] = [{"createdAt": AFTER}]
                self.assertIn("base", self.reason())
                self.pr["timelineItems"]["nodes"] = [{"createdAt": BEFORE}]

    def test_an_open_thread_blocks_even_the_same_head(self):
        self.comments = [summary(HEAD)]
        self.assertIsNone(self.reason())
        for threads in ({"totalCount": 1, "nodes": [{"isResolved": False}]}, {"totalCount": 1, "nodes": []}):
            self.pr["reviewThreads"] = threads
            self.assertIn("thread", self.reason())
        self.pr["reviewThreads"] = {"totalCount": 1, "nodes": [{"isResolved": True}]}
        self.assertIsNone(self.reason())
        for field, value in (("headRefOid", REVIEWED), ("baseRefName", "parent"), ("state", "CLOSED"), ("isDraft", True)):
            with self.subTest(field=field):
                old = self.pr[field]
                self.pr[field] = value
                self.assertTrue(self.reason())
                self.pr[field] = old

    def test_only_the_recorded_codex_limit_unlocks_the_interim_review(self):
        failed, limit = usage_failure(HEAD)
        interim = posted_interim(HEAD, failed)
        self.comments = [failed, limit]
        self.assertIsNotNone(merge_review.interim_evidence(7, "owner/repo", self.api, HEAD, False))
        self.assertIsNone(merge_review.interim_evidence(7, "owner/repo", self.api, HEAD, True))
        self.comments.append(interim)
        self.assertIsNone(merge_review.interim_evidence(7, "owner/repo", self.api, HEAD, False))
        self.assertIsNone(merge_review.interim_evidence(7, "owner/repo", self.api, HEAD, True))
        self.assertIsNone(self.reason())
        for wrong in ([interim], [failed, interim], [limit, interim], [failed, dict(limit, created_at=AFTER), interim],
                      [failed, limit, dict(limit, node_id="another"), interim],
                      [failed, dict(limit, user={"login": "stranger"}), interim], [usage_failure(BASE)[0], limit, interim]):
            self.comments = wrong
            self.assertIn("usage", self.reason())

    def test_a_push_after_a_clean_stand_in_review_needs_a_newly_limited_one(self):
        self.comments = []
        self.usage_limit(REVIEWED, "01")
        self.assertTrue(self.stand_in(REVIEWED, "02"))
        self.assertIsNone(self.stand_in(REVIEWED, "03"))
        self.assertIsNone(self.stand_in(HEAD, "03"))
        self.usage_limit(HEAD, "04")
        self.status = "diverged"
        self.assertIsNone(self.stand_in(HEAD, "05"))
        self.status = "ahead"
        self.assertTrue(self.stand_in(HEAD, "05"))
        self.assertIsNone(self.reason())

    def test_a_renewed_stand_in_review_with_findings_allows_only_its_correction(self):
        middle = "e" * 40
        self.comments = []
        self.usage_limit(REVIEWED, "01")
        self.assertTrue(self.stand_in(REVIEWED, "02"))
        self.usage_limit(middle, "03")
        self.assertTrue(self.stand_in(middle, "04", "One issue."))
        found = list(self.comments)
        self.usage_limit(HEAD, "05")
        self.assertIsNone(self.stand_in(HEAD, "06"))
        self.comments = found
        self.assertTrue(self.stand_in(HEAD, "06", fixed=True))
        self.assertIsNone(self.reason())

    def test_ready_summary_edits_preserve_only_the_original_verified_limit(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        findings = Path(folder.name, "findings.md")
        findings.write_text("One issue.")
        for fixed in (False, True):
            with self.subTest(fixed=fixed):
                first = REVIEWED if fixed else HEAD
                failed, notice = usage_failure(first)
                self.comments = [failed, notice]

                def post(method, path, fields=()):
                    if method == "POST" and path.endswith("/comments"):
                        self.comments.append(dict(verdict(False, AFTER if len(self.comments) > 2 else WHEN),
                                                  body=dict(fields)["body"]))
                        return {}
                    return self.api(method, path, fields)

                for correction in ([False, True] if fixed else [False]):
                    args = argparse.Namespace(head=None if correction else first, reviewer="agent", fixed=correction,
                                              findings=findings if fixed and not correction else None)
                    code, message = open_pr.post_review(post, "owner/repo", {"number": 7, "head": {"sha": HEAD if correction else first}},
                                                       args, land=lambda *_: "ready")
                    self.assertEqual(code, 0, message)
                self.assertIsNone(self.reason())
                old = {"editor": {"__typename": "Bot", "login": CODEX.removesuffix("[bot]")},
                       "deletedAt": None, "editedAt": failed["created_at"], "diff": failed["body"]}
                ready = "2026-11-25T10:07:00Z"
                failed["body"] = failed["body"].replace(first, HEAD).replace("2026-11-25T09:42:51.687001Z", ready)
                failed["updated_at"] = ready
                self.edits = [dict(old, diff=failed["body"], editedAt=ready), old]
                self.comments.append(dict(notice, node_id="later", created_at=ready))
                self.assertIsNone(self.reason())
                for wrong in ([], [dict(old, deletedAt=ready)], [dict(old, diff=None)],
                              [dict(old, editor={"__typename": "User", "login": "stranger"})],
                              [dict(old, editedAt=WHEN)], [dict(old, diff=old["diff"].replace(first, BASE))]):
                    self.edits = wrong
                    self.assertIsNotNone(self.reason())
                self.edits = [old]
                for changes in ({"node_id": "other"}, {"user": {"login": "stranger"}}, {"created_at": WHEN}):
                    self.comments[1] = dict(notice, **changes)
                    self.assertIsNotNone(self.reason())
                self.comments[1] = notice
                self.reviews = [{"user": {"login": CODEX}, "state": "COMMENTED", "submitted_at": ready, "commit_id": HEAD}]
                self.assertIn("findings", self.reason())
                self.reviews[0]["submitted_at"] = BEFORE
                self.assertIn("usage", self.reason())
                self.reviews = []

    def test_the_usage_fallback_must_have_been_requested_on_the_new_base(self):
        failed, limit = usage_failure(HEAD)
        interim = posted_interim(HEAD, failed)
        ask = "2026-11-25T09:56:00Z"
        self.comments = [failed, limit, interim, {"user": {"login": "owner"}, "author_association": "OWNER",
                         "body": "@codex review", "created_at": ask, "updated_at": ask}]
        self.pr["timelineItems"]["nodes"] = [{"createdAt": BEFORE}]
        self.assertIn("base", self.reason())

    def test_contradictory_verdicts_with_no_observable_order_require_another_review(self):
        self.comments = [summary(HEAD)]
        self.reviews = [{"user": {"login": CODEX}, "state": "COMMENTED", "submitted_at": WHEN, "commit_id": HEAD}]
        self.assertIsNotNone(self.reason())

    def test_an_outage_is_not_a_usage_limit_or_a_clean_verdict(self):
        def outage(*args):
            raise OSError("offline")
        self.assertIn("could not verify", merge_review.pr_refusal(7, api=outage))
        def partial(method, path, fields=()):
            answer = self.api(method, path, fields)
            if path == "graphql":
                answer["errors"] = ["partial"]
            return answer
        self.assertIn("could not verify", merge_review.pr_refusal(7, api=partial))

    def test_fixed_must_follow_the_qualified_interim_findings(self):
        failed, limit = usage_failure(REVIEWED)
        findings = posted_interim(REVIEWED, failed, "One issue.")
        fixed = verdict(False, AFTER, marker="interim")
        fixed["body"] = fixed["body"].replace("7ba38bdf89613a8cf19174af1cc3dc840f92bfa9", HEAD)
        self.comments = [failed, limit, findings]
        self.assertIsNotNone(merge_review.interim_evidence(7, "owner/repo", self.api, HEAD, True))
        self.comments.append(fixed)
        self.assertIn("usage", self.reason())
        fixed["body"] = fixed["body"].replace('false}', 'false, "fixed": true}')
        self.assertIsNone(self.reason())
        self.status = "diverged"
        self.assertIn("usage", self.reason())
        self.comments.remove(findings)
        self.assertIn("usage", self.reason())


if __name__ == "__main__":
    unittest.main()
