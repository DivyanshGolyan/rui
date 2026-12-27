import argparse
import copy
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path
import unittest

from conflict_alert import merge_pair
import merge_review
import open_pr
from review_evidence import CODEX, review_outcomes

FIXTURES = json.loads(Path(__file__).with_name("merge_review_fixtures.json").read_text())


def verdict(findings, when, association="OWNER", login="DivyanshGolyan"):
    state = {"commit_sha": "7ba38bdf89613a8cf19174af1cc3dc840f92bfa9", "has_unresolved_findings": findings}
    return {"user": {"login": login}, "author_association": association, "created_at": when,
            "body": f"<!-- interim-review-state:v1 {json.dumps(state)} -->\n## Review"}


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

    def test_the_latest_review_decides(self):
        comments = [verdict(False, "2026-11-25T10:00:00Z"), verdict(True, "2026-11-25T11:00:00Z")]
        self.assertIn("unresolved findings", refusal(comments))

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
OLD_BASE = "e" * 40
GONE_BASE = "f" * 40
TREE = "d" * 40
BEFORE = "2026-11-25T09:55:00Z"
WHEN = "2026-11-25T10:00:00Z"
AFTER = "2026-11-25T10:05:00Z"


def summary(sha, findings=False, when=WHEN):
    state = {"code_review": {"commit_sha": sha, "has_unresolved_findings": findings, "status": "completed"}}
    return {"user": {"login": CODEX}, "created_at": WHEN,
            "body": f'<!-- codex-review-state:v1 {json.dumps(state)} -->\n**Code Review** <relative-time datetime="{when}">'}


def posted(head, when, findings=False, **fields):
    state = {"commit_sha": head, "has_unresolved_findings": findings, **fields}
    reasons = "\n### Reasons\nThe caller handles it.\n\n---\nfooter" if fields.get("answered") else ""
    return dict(verdict(findings, when), body=f"<!-- interim-review-state:v1 {json.dumps(state)} -->{reasons}")


BASE_EVENTS = {
    "BASE_REF_CHANGED_EVENT": "BaseRefChangedEvent",
    "AUTOMATIC_BASE_CHANGE_SUCCEEDED_EVENT": "AutomaticBaseChangeSucceededEvent",
    "BASE_REF_FORCE_PUSHED_EVENT": "BaseRefForcePushedEvent",
}


def pull_page(fields, pr, threads, changes=()):
    variables = dict(fields)
    query = variables["query"]
    args = re.search(r"\breviewThreads\s*\(([^)]*)\)", query)[1]
    first = int(re.search(r"\bfirst\s*:\s*(\d+)", args)[1])
    if not 1 <= first <= 100:
        raise AssertionError("Invalid GitHub page size")
    after = re.search(r"\bafter\s*:\s*\$(\w+)", args)
    cursor = variables.get(after[1]) if after else None
    start = int(re.fullmatch(r"cursor/(\d+)", cursor)[1]) if cursor else 0
    nodes = [dict(node) for node in threads[start:start + first]]
    end = start + len(nodes)
    page = {"totalCount": len(threads), "nodes": nodes}
    if "pageInfo" in query:
        required = {"totalCount", "nodes", "id", "isResolved", "hasNextPage", "endCursor"}
        if missing := required.difference(re.findall(r"\w+", query)):
            raise AssertionError(f"Missing thread fields {missing}")
        page["pageInfo"] = {"hasNextPage": end < len(threads), "endCursor": f"cursor/{end}" if nodes else None}

    timeline = re.search(r"\btimelineItems\s*\(([^)]*)\)\s*\{\s*nodes\s*\{", query)
    if not timeline or not re.search(r"\blast\s*:\s*1\b", timeline[1]):
        raise AssertionError("Expected the latest relevant timeline item")
    selected = re.search(r"\bitemTypes\s*:\s*\[([^]]*)\]", timeline[1])
    requested = re.findall(r"\w+", selected[1]) if selected else []
    events = []
    for event, when in reversed(changes):
        if event in requested:
            timestamp = rf"\.\.\.\s*on\s+{BASE_EVENTS[event]}\s*\{{[^}}]*\bcreatedAt\b"
            events.append({"createdAt": when} if re.search(timestamp, query[timeline.end():]) else {})
            break
    pull = dict(pr, reviewThreads=page, timelineItems={"nodes": events})
    return {"data": {"repository": {"pullRequest": pull}}}


class CoverageTest(unittest.TestCase):
    def setUp(self):
        self.comments = [summary(REVIEWED)]
        self.reviews = []
        self.pr = {"state": "OPEN", "isDraft": False, "headRefOid": HEAD, "baseRefName": "main", "baseRefOid": BASE}
        self.threads = []
        self.changes = []
        self.status = "ahead"
        self.tree = TREE
        self.forks = {}
        self.compared = []
        self.files = [{"filename": "src/server.zig"}]
        self.merge_result = "0" * 40
        self.merges = []

    def api(self, method, path, fields=()):
        if path == "graphql":
            self.assertEqual(method, "POST")
            return pull_page(fields, self.pr, self.threads, self.changes)
        self.assertEqual(method, "GET")
        if "/comments?" in path:
            return self.comments
        if "/reviews?" in path:
            return self.reviews
        if "/files?" in path:
            return self.files
        if "/compare/" in path:
            left, right = path.split("?")[0].split("/")[-1].split("...")
            self.compared.append((left, right))
            fork = {OLD_BASE: BASE, GONE_BASE: GONE_BASE, BASE: self.forks.get(left, BASE)}.get(right, left)
            tree = self.tree if left == HEAD else TREE
            return {"status": "identical" if left == right else self.status, "merge_base_commit": {"sha": fork},
                    "base_commit": {"sha": left, "commit": {"tree": {"sha": tree}}}}
        self.fail(path)

    def merged(self, main, reviewed):
        self.merges.append((main, reviewed))
        if isinstance(self.merge_result, Exception):
            raise self.merge_result
        return self.merge_result

    def reason(self):
        return merge_review.pr_refusal(7, api=self.api, expected_head=HEAD, merged=self.merged)

    def test_codex_requires_a_full_commit_and_later_findings_block(self):
        self.comments = [summary(HEAD)]
        self.assertIsNone(self.reason())
        self.assertEqual(self.compared, [])
        for bad in (HEAD[:10], None, "main", "z" * 40):
            with self.subTest(bad=bad):
                self.comments = [summary(bad)]
                self.assertIn("review", self.reason())
        self.assertEqual(self.compared, [])
        self.comments = [summary(HEAD, findings=True)]
        self.assertIn("findings", self.reason())
        self.comments = [summary(HEAD)]
        self.reviews = [{"user": {"login": CODEX}, "state": "COMMENTED", "submitted_at": AFTER, "commit_id": HEAD}]
        self.assertIn("findings", self.reason())

    def test_malformed_markers_block_posting_and_merging_even_with_a_clean_review(self):
        interim = posted(REVIEWED, BEFORE, True, base=BASE)
        codex = summary(REVIEWED)
        for bad in (summary(123), posted(["bad"], BEFORE, base=BASE), posted({"id": HEAD}, BEFORE, True),
                    posted(HEAD, BEFORE, base=BASE, answered=True, status="in_progress"),
                    posted(HEAD, BEFORE, base=BASE, fixed="false"), posted(HEAD, BEFORE, base=[BASE]),
                    posted(HEAD, BEFORE, base=BASE, no_race=True),
                    posted(HEAD, BEFORE, answered=False, no_race=False, status="in_progress"),
                    posted(REVIEWED, BEFORE, True, base=BASE, fixed=True),
                    posted(REVIEWED, BEFORE, True, fixed=True, status="failed"),
                    summary(HEAD, when=WHEN.removesuffix("Z")), posted(HEAD, BEFORE.removesuffix("Z"), base=BASE),
                    dict(interim, body=interim["body"].removesuffix(" -->")),
                    dict(codex, body=codex["body"].replace(" -->", ""))):
            with self.subTest(bad=bad):
                self.comments = [bad, posted(HEAD, "2026-11-25T10:01:00Z", base=BASE)]
                self.assertIn("malformed review evidence", self.reason() or "")
                self.check_verdict("clean", False)

    def test_explicit_offsets_order_reviews_by_instant(self):
        found = posted(REVIEWED, BEFORE, True, base=BASE)
        for when in (WHEN, "2026-11-25T15:30:00+05:30", "2026-11-25T06:00:00-04:00"):
            for clean in (summary(HEAD, when=when), posted(HEAD, when, base=BASE)):
                with self.subTest(clean=clean):
                    self.comments = [clean, found]
                    self.assertIsNone(self.reason())
                    self.assertEqual(review_outcomes(self.comments, [], 7)[-1].when, WHEN)

    def test_a_changed_tree_revokes_review_even_with_an_empty_or_truncated_patch(self):
        self.tree = "e" * 40
        self.assertIsNotNone(merge_review.pr_refusal(7, api=self.api, merged=self.merged))

    def test_history_only_followups_need_both_ancestry_and_the_complete_reviewed_change(self):
        self.assertIsNone(self.reason())
        self.assertCountEqual(self.compared, [(REVIEWED, HEAD), (REVIEWED, BASE), (HEAD, BASE)])
        for field, value in (("tree", "e" * 40), ("tree", None), ("forks", {HEAD: "e" * 40}), ("status", "diverged")):
            with self.subTest(field=field):
                old = getattr(self, field)
                setattr(self, field, value)
                self.assertIn("review", self.reason())
                setattr(self, field, old)

    def test_a_head_that_only_merges_main_keeps_a_review(self):
        self.tree = "e" * 40
        self.forks = {HEAD: "9" * 40}
        for name, result, expected in (
            ("same tree", self.tree, None),
            ("another tree", "8" * 40, "does not cover"),
            ("conflict", None, "does not cover"),
            ("git failure", subprocess.CalledProcessError(128, "git"), "could not verify"),
            ("timeout", subprocess.TimeoutExpired("git", 120), "could not verify"),
        ):
            with self.subTest(name):
                self.merge_result = result
                reason = self.reason()
                if expected:
                    self.assertIn(expected, reason)
                else:
                    self.assertIsNone(reason)
                self.assertEqual(self.merges[-1], ("9" * 40, REVIEWED))
        self.merge_result = self.tree
        self.status = "diverged"
        self.assertIn("does not cover", self.reason())

    def test_equal_endpoints_need_no_merge(self):
        self.assertIsNone(self.reason())
        self.assertEqual(self.merges, [])

    def test_each_kind_of_base_change_requires_a_request_after_the_latest_event(self):
        asked = "2026-11-25T09:56:00Z"
        self.comments = [summary(HEAD), {"user": {"login": "owner"}, "author_association": "OWNER",
                                        "body": "@codex review", "created_at": asked, "updated_at": asked}]
        for event in BASE_EVENTS:
            with self.subTest(event=event):
                self.changes = [(event, BEFORE)]
                self.assertIsNone(self.reason())
                self.changes.append((event, AFTER))
                self.assertIn("base changed", self.reason())

    def test_a_retarget_requires_a_new_request_even_if_the_old_review_finishes_late(self):
        self.changes = [("BASE_REF_CHANGED_EVENT", BEFORE)]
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
                self.changes = [("BASE_REF_CHANGED_EVENT", AFTER)]
                self.assertIn("base", self.reason())
                self.changes = [("BASE_REF_CHANGED_EVENT", BEFORE)]

    def test_an_open_thread_blocks_even_the_same_head(self):
        self.comments = [summary(HEAD)]
        self.assertIsNone(self.reason())
        self.threads = [{"id": "first", "isResolved": False}]
        self.assertIn("thread", self.reason())
        self.threads[0]["isResolved"] = True
        self.assertIsNone(self.reason())

        def truncated(method, path, fields=()):
            result = self.api(method, path, fields)
            if path == "graphql":
                result["data"]["repository"]["pullRequest"]["reviewThreads"]["nodes"].clear()
            return result

        self.assertIn("thread", merge_review.pr_refusal(7, api=truncated))
        for field, value in (("headRefOid", REVIEWED), ("baseRefName", "parent"), ("state", "CLOSED"), ("isDraft", True)):
            with self.subTest(field=field):
                old = self.pr[field]
                self.pr[field] = value
                self.assertTrue(self.reason())
                self.pr[field] = old

    def test_reviewer_evidence_on_the_current_base(self):
        for fields, changed, accepted in (
            ({"base": BASE}, None, True), ({}, None, False), ({"base": BASE, "usage_limit": {}}, None, True),
            ({"base": BASE}, AFTER, True), ({"base": OLD_BASE}, AFTER, True), ({}, BEFORE, False),
            ({"base": GONE_BASE}, None, False), ({"base": GONE_BASE}, BEFORE, False), ({"base": "main"}, None, False),
        ):
            with self.subTest(fields=fields, changed=changed):
                self.comments = [posted(HEAD, WHEN, **fields)]
                self.changes = [("BASE_REF_CHANGED_EVENT", changed)] if changed else []
                self.assertEqual(self.reason() is None, accepted)

    def test_post_and_gate_agree_on_clean_reviews_and_corrections(self):
        found = posted(REVIEWED, WHEN, True, base=BASE)
        earlier = posted(HEAD, BEFORE, True, base=BASE)
        broken = dict(found, body="<!-- interim-review-state:v1 {} -->")
        for prior, fixed, status, changed, accepted in (
            ([], False, "ahead", None, True), ([found], False, "ahead", None, True),
            ([earlier], False, "ahead", None, False), ([earlier, summary(REVIEWED)], False, "ahead", None, False),
            ([broken], False, "ahead", None, False), ([], True, "ahead", None, False),
            ([posted(REVIEWED, WHEN, True)], True, "ahead", None, False),
            ([found], True, "ahead", None, True), ([found], True, "diverged", None, False),
            ([earlier], True, "ahead", None, False), ([found], True, "ahead", BEFORE, True),
            ([found], True, "ahead", "2026-11-25T10:03:00Z", True), ([earlier, found], True, "ahead", None, False),
            ([posted(REVIEWED, WHEN, True, base=GONE_BASE)], True, "ahead", BEFORE, False),
            ([posted(REVIEWED, WHEN, True, fixed=True, base=BASE)], True, "ahead", None, False),
            ([posted(REVIEWED, WHEN)], True, "ahead", None, False),
            ([posted(REVIEWED, BEFORE, True), summary(REVIEWED)], True, "ahead", None, False),
            ([summary(REVIEWED), found], True, "ahead", None, False),
        ):
            with self.subTest(prior=prior, fixed=fixed, status=status, changed=changed):
                self.comments, self.status = list(prior), status
                self.changes = [("BASE_REF_CHANGED_EVENT", changed)] if changed else []
                self.check_verdict("fixed" if fixed else "clean", accepted)

    def check_verdict(self, kind, accepted, answers=None):
        sent = []

        def api(method, path, fields=()):
            if method == "POST" and path.endswith("/comments"):
                sent.append(dict(fields)["body"])
                return {}
            return self.api(method, path, fields)

        args = argparse.Namespace(head=HEAD, base=BASE if kind == "clean" else None, reviewer="GPT-6.3 Astra",
                                  fixed=kind == "fixed", findings=None, answered=answers, no_race=kind == "answered",
                                  without=None)
        pr = {"number": 7, "head": {"sha": HEAD}, "base": {"ref": "main", "sha": BASE}}
        code, message = open_pr.post_review(api, "owner/repo", pr, args, land=lambda *_: "ready")
        self.assertEqual((code == 0, bool(sent)), (accepted, accepted), message)
        answer = {"answered": True, "no_race": True} if args.no_race else {}
        candidate = posted(HEAD, AFTER, fixed=args.fixed, base=BASE, **answer)
        if sent:
            self.assertIn("ready", message)
            candidate["body"] = sent[0]
            if answers:
                for text in ("author's answers", "not a clean review", "No answered finding concerns a race", answers.read_text()):
                    self.assertIn(text, sent[0])
        self.comments.append(candidate)
        reason = self.reason()
        self.assertEqual(reason is None, accepted, reason)

    def test_post_and_gate_agree_on_answers_and_store_changes(self):
        same = posted(HEAD, WHEN, True, base=BASE)
        earlier = posted(REVIEWED, BEFORE, True, base=BASE)
        with tempfile.TemporaryDirectory() as folder:
            answers = Path(folder, "answers.md")
            answers.write_text("The caller already handles this case.")
            for prior, kind, path, accepted in (
                ([same], "answered", "src/server.zig", True), ([earlier], "answered", "build.zig", True),
                ([same], "answered", "src/store.zig", False), ([earlier], "answered", "src/store/domain/turn.zig", False),
                ([same], "answered", "src/store/migration_baseline.mysql.sql", False),
                ([earlier], "fixed", "src/store/migrations.zig", True), ([same], "fixed", "src/store.zig", False),
                ([same], "clean", "src/server.zig", False), ([earlier], "clean", "src/store.zig", True),
                ([], "answered", "a", False), ([earlier, summary(HEAD)], "answered", "a", False),
                ([posted(HEAD, WHEN, True, base=GONE_BASE)], "answered", "a", False),
            ):
                with self.subTest(prior=prior, kind=kind, path=path):
                    self.comments, self.files = list(prior), [{"filename": path}]
                    self.check_verdict(kind, accepted, answers if kind == "answered" else None)

            self.status = "diverged"
            self.comments = [earlier]
            self.check_verdict("answered", False, answers)

    def test_answers_require_current_files_authority_and_the_latest_findings(self):
        found = posted(HEAD, BEFORE, True, base=BASE)
        answer = posted(HEAD, WHEN, answered=True, no_race=True, base=BASE)
        self.comments = [found, answer]
        self.assertIsNone(self.reason())
        self.assertFalse(review_outcomes(self.comments, [], 7)[-1].clean)
        self.files = [{"filename": "new.zig", "previous_filename": "src/store/engine/Sqlite.zig"}]
        self.assertIn("Store", self.reason())
        self.files = [{"filename": "src/server.zig"}]
        for comments in ([found, dict(answer, author_association="NONE")],
                         [found, posted(HEAD, WHEN, answered=True, base=BASE)],
                         [found, dict(answer, body=answer["body"].partition("\n")[0])],
                         [found, dict(answer, body=answer["body"].replace("The caller handles it.", " \n"))],
                         [found, answer, posted(HEAD, AFTER, True, base=BASE)],
                         [found, answer, posted(HEAD, AFTER, base=BASE)],
                         [found, answer, posted(HEAD, AFTER, answered=True, no_race=True, base=BASE)]):
            with self.subTest(comments=comments):
                self.comments = comments
                self.assertIsNotNone(self.reason())

    def test_findings_block_and_a_review_only_covers_the_same_change(self):
        for head, findings, tree, accepted in ((HEAD, True, TREE, False), (REVIEWED, False, TREE, True),
                                               (REVIEWED, False, HEAD, False), (HEAD[:10], False, TREE, False)):
            with self.subTest(head=head, findings=findings, tree=tree):
                self.comments, self.tree = [posted(head, WHEN, findings, base=BASE)], tree
                self.assertEqual(self.reason() is None, accepted)

    def test_a_clean_verdict_from_anyone_cannot_clear_findings_on_the_same_head(self):
        def formal(head):
            return {"user": {"login": CODEX}, "state": "COMMENTED", "submitted_at": BEFORE, "commit_id": head}

        for first, last, accepted in (
            (posted(HEAD, BEFORE, True), summary(HEAD), False), (posted(REVIEWED, BEFORE, True), summary(HEAD), True),
            (summary(HEAD, True), posted(HEAD, AFTER, base=BASE), False),
            (summary(REVIEWED, True), posted(HEAD, AFTER, base=BASE), True),
            (formal(HEAD), summary(HEAD), False), (formal(REVIEWED), summary(HEAD), True),
            (posted(HEAD, BEFORE, True), summary(REVIEWED), False), (formal(HEAD), summary(REVIEWED), False),
        ):
            with self.subTest(first=first, last=last):
                self.comments = [last] if "commit_id" in first else [first, last]
                self.reviews = [first] if "commit_id" in first else []
                self.assertEqual(self.reason() is None, accepted)

    def test_a_base_advance_keeps_a_verdict_only_while_every_diff_it_rests_on_stays_the_same(self):
        clean = [posted(HEAD, WHEN, base=OLD_BASE)]
        corrected = [posted(REVIEWED, WHEN, True, base=OLD_BASE), posted(HEAD, AFTER, fixed=True, base=OLD_BASE)]
        answered = [corrected[0], posted(HEAD, AFTER, answered=True, no_race=True, base=OLD_BASE)]
        moved = "9" * 40
        for comments, forks, accepted in (
            (clean, {}, True), (clean, {HEAD: moved}, False), (corrected, {}, True),
            (answered, {}, True), (answered, {HEAD: moved}, False), (answered, {REVIEWED: moved}, False),
            (corrected, {HEAD: moved}, False), (corrected, {REVIEWED: moved}, False),
        ):
            with self.subTest(comments=comments, forks=forks):
                self.comments, self.forks = comments, forks
                self.assertEqual(self.reason() is None, accepted)

    def test_a_quoted_verdict_is_not_a_verdict(self):
        clean, found = posted(HEAD, AFTER, base=BASE), posted(HEAD, BEFORE, True, base=BASE)
        broken = dict(found, body="<!-- interim-review-state:v1 {} -->")
        for lead in ("As posted: ", "> ", "```\n", "## Reproduction\n```\n"):
            with self.subTest(lead=lead):
                self.comments = [dict(clean, body=lead + clean["body"])]
                self.assertIn("no completed review", self.reason())
                for quoted in (found, broken, dict(found, body=found["body"].removesuffix(" -->"))):
                    for last in (clean, summary(HEAD)):
                        self.comments = [dict(quoted, body=lead + quoted["body"]), last]
                        self.assertIsNone(self.reason())

    def test_contradictory_verdicts_with_no_observable_order_require_another_review(self):
        self.comments = [summary(HEAD)]
        self.reviews = [{"user": {"login": CODEX}, "state": "COMMENTED", "submitted_at": WHEN, "commit_id": HEAD}]
        self.assertIsNotNone(self.reason())

    def test_an_outage_is_not_a_clean_verdict(self):
        def outage(*args):
            raise OSError("offline")
        self.assertIn("could not verify", merge_review.pr_refusal(7, api=outage))
        def partial(method, path, fields=()):
            answer = self.api(method, path, fields)
            if path == "graphql":
                answer["errors"] = ["partial"]
            return answer
        self.assertIn("could not verify", merge_review.pr_refusal(7, api=partial))


class MergedTreeTest(unittest.TestCase):
    PAIR = "".join(f"fn {name}() void {{\n    one();\n    two();\n    three();\n}}\n" for name in ("a", "b"))

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.origin = self.folder / "origin"
        self.origin.mkdir()
        self.environment = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                       "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.com",
                       "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.com"}
        self.git("init", "--quiet", "--initial-branch=main")
        self.git("config", "uploadpack.allowAnySHA1InWant", "true")
        self.git("config", "uploadpack.allowFilter", "true")
        self.commit(code=self.PAIR, logo=b"\0base")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.origin, check=True, capture_output=True,
                              text=True, timeout=30, env=self.environment).stdout.strip()

    def commit(self, code=None, logo=None, amend=False):
        if code is not None:
            (self.origin / "code.zig").write_text(code)
        if logo is not None:
            (self.origin / "logo.bin").write_bytes(logo)
        self.git("add", "--all")
        self.git("commit", "--quiet", *(["--amend", "--no-edit"] if amend else ["--message=change"]))
        return self.git("rev-parse", "HEAD")

    def branches(self, pr, main):
        self.git("checkout", "--quiet", "-b", "pr")
        reviewed = self.commit(**pr)
        self.git("checkout", "--quiet", "main")
        return reviewed, self.commit(**main)

    def merge(self, reviewed, main):
        self.git("checkout", "--quiet", "--detach", reviewed)
        self.git("merge", "--quiet", "--no-edit", main)

    def tree(self):
        return self.git("rev-parse", "HEAD^{tree}")

    def merged(self, main, reviewed):
        clone = Path(tempfile.mkdtemp(dir=self.folder))
        self.git("clone", "--quiet", "--depth=1", "--branch=main", self.origin.as_uri(), str(clone))
        return merge_review.merged_tree(main, reviewed, cwd=clone)

    def test_only_the_tree_git_merges_matches(self):
        edited = self.PAIR.replace("two();", "changed();", 1)
        reviewed, main = self.branches({"code": edited}, {"code": "// above\n" * 9 + self.PAIR})
        expected = self.merged(main, reviewed)
        self.merge(reviewed, main)
        self.assertEqual(expected, self.tree())

        moved = "changed();".join(self.PAIR.rsplit("two();", 1))
        self.commit(code="// above\n" * 9 + moved, amend=True)
        self.assertNotEqual(expected, self.tree())

    def test_an_amended_mode_change_differs(self):
        reviewed, main = self.branches({"code": self.PAIR + "// pr\n"}, {"logo": b"\0main"})
        expected = self.merged(main, reviewed)
        self.merge(reviewed, main)
        self.assertEqual(expected, self.tree())
        self.git("update-index", "--chmod=+x", "code.zig")
        self.git("commit", "--quiet", "--amend", "--no-edit")
        self.assertNotEqual(expected, self.tree())

    def test_a_failed_merge_is_neither_clean_nor_a_conflict(self):
        reviewed, main = self.branches({"logo": b"\0pr"}, {"code": "// main\n" + self.PAIR})
        self.assertEqual(merge_pair(main, reviewed, self.origin).state, "clean")
        self.assertEqual(merge_pair(main, reviewed, self.folder).state, "unavailable")

    def test_a_conflicting_binary_has_no_merged_tree(self):
        reviewed, main = self.branches({"logo": b"\0pr"}, {"logo": b"\0main"})
        self.assertIsNone(self.merged(main, reviewed))


if __name__ == "__main__":
    unittest.main()
