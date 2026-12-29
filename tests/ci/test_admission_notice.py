import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest


REPO = "o/r"
HEAD = "a" * 40
BEFORE = "2026-12-01T11:59:59Z"
START = "2026-12-01T12:00:00Z"
AFTER = "2026-12-01T12:00:01Z"
RUNS = "actions/runs"
CHECKS = "actions/workflows/check.yml/runs"
RETRY = f"{RUNS}/51/rerun-failed-jobs"
SCREEN_RETRY = "actions/jobs/7/rerun"
NOTICE = "issues/5/comments"
CI = Path(__file__).resolve().parent


GH = '''import json, sys
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
args = sys.argv[1:]
url = urlsplit(next(a for a in args if a.startswith("repos/o/r/")))
path = url.path.removeprefix("repos/o/r/")
if path == "pulls":
    query = parse_qs(url.query)
    assert query["state"] == ["all"] and query["head"] == ["o:topic"]
if "POST" in args:
    fields = dict(a.split("=", 1) for a in args if a.startswith("body="))
    with Path("writes").open("a") as out:
        print(json.dumps([path, fields]), file=out)
    sys.exit(0)
pages = json.loads(Path("responses").read_text())[path]
if "--paginate" in args:
    assert "--slurp" in args
    response = pages
else:
    page = int(parse_qs(url.query).get("page", [1])[0])
    response = pages[page-1]
print(json.dumps(response))
'''


def workflow_inputs(workflow, event):
    text = (CI.parents[1] / ".github/workflows" / workflow).read_text()
    bindings = re.findall(r"(\w+): \$\{\{ github\.event\.([\w.]+) \}\}", text)
    return {key: str(event[field]) for key, field in bindings if field in event}


def run(number, *pulls, **changes):
    row = dict(id=number, name="Selected checks", event="pull_request", path=".github/workflows/check.yml",
               created_at=START, head_sha=HEAD, head_branch="topic",
               head_repository={"full_name": REPO}, repository={"full_name": REPO},
               run_number=number, run_attempt=1, status="completed", conclusion="failure",
               pull_requests=[{"number": n, "head": {"sha": HEAD}} for n in pulls])
    return {**row, **changes}


def pull(number, sha=HEAD, state="open", draft=False, source=REPO, created_at=BEFORE, closed_at=None):
    return dict(number=number, state=state, draft=draft, created_at=created_at, closed_at=closed_at,
                base={"repo": {"full_name": REPO}},
                head={"sha": sha, "ref": "topic", "repo": {"full_name": source}})


def job(number, name, conclusion, *steps):
    return dict(id=number, name=name, status="completed", conclusion=conclusion, html_url="https://x/job",
                steps=[dict(name=step, conclusion=conclusion) for step in steps])


def plan(*numbers):
    return job(1, "plan", "success", *(f"PR admission trigger {n} ready" for n in numbers))


ADMISSION = job(7, "admission", "failure")
INFRA = job(8, "worker", "cancelled")
CHECK = job(9, "linux pr", "failure", "Run tests")


def inventory(key, rows):
    return [{key: rows[i:i + 100], "total_count": len(rows)} for i in range(0, max(1, len(rows)), 100)]


class AttemptTest(unittest.TestCase):
    def setUp(self):
        self.run51 = run(51, 5)
        self.routes = {"pulls/5": [pull(5)], "pulls/6": [pull(6)],
                       "check-runs/7/annotations": [[]], "check-runs/8/annotations": [[]],
                       "check-runs/9/annotations": [[]], NOTICE: [[]], "issues/6/comments": [[]],
                       "issues/5/timeline": [[]]}
        self.runs(self.run51)
        self.jobs(51, [plan(5), ADMISSION])

    def runs(self, *rows):
        self.routes[RUNS] = self.routes[CHECKS] = inventory("workflow_runs", rows)
        for row in rows:
            self.routes[f"{RUNS}/{row['id']}"] = [row]

    def jobs(self, number, rows, attempt=1):
        path = f"{RUNS}/{number}"
        self.routes[f"{path}/jobs"] = self.routes[f"{path}/attempts/{attempt}/jobs"] = inventory("jobs", rows)

    def invoke(self, command, *, pr=5, attempt=1, error=None):
        if command == "screens":
            args = [sys.executable, "-B", CI / "screens_recheck.py"]
        else:
            script = "failure_cause.py" if command in ("retry", "explain") else "admission_notice.py"
            args = [sys.executable, "-B", CI / script, command]
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            gh = directory / "gh"
            gh.write_text(f"#!{sys.executable}\n" + GH)
            gh.chmod(0o755)
            (directory / "responses").write_text(json.dumps(self.routes))
            writes = directory / "writes"
            writes.touch()
            env = dict(PATH=tmp, GITHUB_REPOSITORY=REPO)
            if command == "explain":
                env.update(GITHUB_RUN_ID="51", GITHUB_RUN_ATTEMPT=str(attempt))
            elif command == "screens":
                env.update(PR=str(pr), HEAD_SHA=HEAD)
            elif command == "rerun":
                env.update(workflow_inputs("admission-notice.yml", {"pull_request.number": pr,
                                                                   "pull_request.head.sha": HEAD}))
            else:
                env.update(workflow_inputs("infra-retry.yml", {"workflow_run.id": 51,
                                                              "workflow_run.run_attempt": attempt}))
            if command == "retry":
                args.extend(["--run-id", env["RUN_ID"]])
            result = subprocess.run(args, env=env, cwd=tmp, text=True, capture_output=True)
            self.assertEqual(result.returncode != 0, error is not None, result.stderr)
            if error:
                self.assertIn(error, result.stderr)
            self.posts = [json.loads(line) for line in writes.read_text().splitlines()]
            self.output = result.stdout
            return [path for path, _ in self.posts]

    def test_edit_uses_the_newest_run_of_the_edited_pr_even_when_heads_are_shared(self):
        other = run(62, 6)
        self.runs(self.run51, other, run(71, 5, name="Other"))
        for conclusion in ("failure", "success"):
            other["conclusion"] = conclusion
            self.jobs(62, [plan(6), job(17, "admission", conclusion)])
            self.assertEqual(self.invoke("rerun"), [RETRY])
        self.runs(other, self.run51)
        self.assertEqual(self.invoke("rerun", pr=6), [])
        self.jobs(62, [plan(5), job(17, "admission", "success")])
        self.runs(self.run51, run(62, 5, conclusion="success"))
        self.assertEqual(self.invoke("rerun"), [])
        self.runs(self.run51, run(62, 5, 6, status="in_progress", conclusion=None))
        self.jobs(62, [plan(5)])
        self.assertEqual(self.invoke("rerun"), [])
        self.jobs(62, [plan(6)])
        self.assertEqual(self.invoke("rerun"), [RETRY])
        self.routes["pulls/6"] = [pull(6, state="closed", closed_at=AFTER)]
        self.assertEqual(self.invoke("rerun"), [RETRY])

    def test_screens_and_body_edits_retry_only_their_pr_on_a_shared_head(self):
        self.routes["issues/5/timeline"] = [[{"event": "ready_for_review", "created_at": START}]]
        self.routes["pulls"] = [[pull(5), pull(6)]]
        self.jobs(62, [plan(6), job(17, "admission", "failure")])
        for other in (run(62, 6), run(62, 5, 6), run(62)):
            with self.subTest(links=other["pull_requests"]):
                self.runs(self.run51, other)
                self.assertEqual(self.invoke("rerun"), [RETRY])
                self.assertEqual(self.invoke("screens"), [SCREEN_RETRY])

        self.runs(self.run51, run(62, 5, 6))
        self.jobs(62, [job(17, "admission", "failure")])
        self.assertEqual(self.invoke("rerun"), [])
        self.assertEqual(self.invoke("screens"), [])

    def test_screens_only_retry_the_latest_run_for_the_published_pr(self):
        self.runs(self.run51, run(62, 5, status="in_progress", conclusion=None))
        self.jobs(62, [dict(ADMISSION, id=17, status="queued", conclusion=None)])
        self.assertEqual(self.invoke("screens"), [])
        self.runs(run(62, 5), self.run51)
        self.jobs(62, [job(17, "admission", "failure")])
        self.assertEqual(self.invoke("screens"), ["actions/jobs/17/rerun"])
        self.jobs(62, [job(17, "admission", "success")])
        self.assertEqual(self.invoke("screens"), [])

    def test_screens_need_a_direct_link_or_the_published_pr_ready_trigger(self):
        self.routes["pulls"] = [[pull(5)]]
        for links, trigger, expected in (([5], plan(), [SCREEN_RETRY]), ([], plan(), []),
                                         ([6], plan(), []), ([5, 6], plan(), []),
                                         ([], plan(5), [SCREEN_RETRY]), ([5], plan(6), [])):
            with self.subTest(links=links, trigger=trigger):
                self.runs(run(51, *links))
                self.jobs(51, [trigger, ADMISSION])
                self.assertEqual(self.invoke("screens"), expected)

    def test_same_second_screen_retry_requires_the_ready_trigger(self):
        self.routes["issues/5/timeline"] = [[{"event": "ready_for_review", "created_at": START}]]
        draft = job(1, "plan", "success", "PR admission trigger 5 draft")
        for trigger, expected in ((plan(5), [SCREEN_RETRY]), (draft, []), (plan(), [])):
            with self.subTest(trigger=trigger):
                self.jobs(51, [trigger, ADMISSION])
                self.assertEqual(self.invoke("screens"), expected)

    def test_same_second_screens_retry_only_the_current_admission_with_a_copied_plan(self):
        self.routes["issues/5/timeline"] = [[{"event": "ready_for_review", "created_at": START}]]
        original = dict(plan(5), run_id=51, run_attempt=1, head_sha=HEAD, started_at=START, completed_at=AFTER)
        failed = dict(ADMISSION, run_id=51, run_attempt=1, head_sha=HEAD)
        self.jobs(51, [original, failed])

        self.run51["run_attempt"] = 2
        copied = dict(original, id=11, run_attempt=2)
        current = dict(failed, id=17, run_attempt=2)
        self.jobs(51, [current, copied], attempt=2)
        self.assertEqual(self.invoke("screens"), ["actions/jobs/17/rerun"])

        path = f"{RUNS}/51/attempts/2/jobs"
        self.routes[path] = inventory("jobs", [current])
        self.assertEqual(self.invoke("screens"), [])
        self.routes[path][0]["total_count"] += 1
        self.assertEqual(self.invoke("screens", error="incomplete"), [])

        self.run51["conclusion"] = "success"
        self.jobs(51, [dict(current, conclusion="success"), copied], attempt=2)
        self.assertEqual(self.invoke("screens"), [])

    def test_ready_time_limits_screens_and_failed_peers_block_body_edits(self):
        self.routes["issues/5/timeline"] = [[{"event": "ready_for_review", "created_at": AFTER}]]
        self.assertEqual(self.invoke("screens"), [])
        self.assertEqual(self.invoke("rerun"), [RETRY])
        self.jobs(51, [ADMISSION])
        self.assertEqual(self.invoke("screens"), [])

        self.routes["issues/5/timeline"] = [[]]
        self.jobs(51, [job(1, "plan", "skipped"), ADMISSION])
        self.assertEqual(self.invoke("screens"), [])
        self.assertIn("draft run skipped planning", self.output)
        self.jobs(51, [plan(5), ADMISSION, CHECK])
        self.assertEqual(self.invoke("screens"), [SCREEN_RETRY])
        self.assertEqual(self.invoke("rerun"), [])

    def test_an_edit_sees_the_matching_run_on_a_later_page(self):
        self.runs(*(run(n, 6) for n in range(100, 200)), self.run51)
        self.jobs(199, [plan(6), ADMISSION])
        self.assertEqual(self.invoke("rerun"), [RETRY])

    def test_other_branches_heads_dispatches_and_workflows_cannot_hide_the_pr_run(self):
        self.runs(self.run51, run(62, head_branch="old"), run(63, 5, head_sha="b" * 40),
                  run(64, 5, event="workflow_dispatch"), run(65, 5, path=".github/workflows/other.yml"))
        self.jobs(62, [plan(6), ADMISSION])
        self.routes["pulls"] = [[pull(5)]]
        self.assertEqual(self.invoke("rerun"), [RETRY])
        self.assertEqual(self.invoke("screens"), [SCREEN_RETRY])

    def test_neither_retry_uses_a_superseded_attempt(self):
        self.routes[f"{RUNS}/51"] = [run(51, 5, run_attempt=2)]
        self.assertEqual(self.invoke("rerun"), [])
        self.assertEqual(self.invoke("screens"), [])

    def test_body_edits_require_a_completed_failed_admission(self):
        for rows in ([job(1, "plan", "failure")], [job(7, "admission", "success")],
                     [dict(ADMISSION, status="in_progress")], [dict(ADMISSION, conclusion=None)]):
            with self.subTest(rows=rows):
                self.jobs(51, rows)
                self.assertEqual(self.invoke("rerun"), [])
                self.assertEqual(self.invoke("comment"), [])

    def test_a_body_edit_can_retry_admission_alone_or_with_a_failed_plan(self):
        self.jobs(51, [ADMISSION])
        self.assertEqual(self.invoke("rerun"), [RETRY])
        for result in ("success", "skipped", "neutral"):
            with self.subTest(result=result):
                self.jobs(51, [job(1, "plan", "failure"), ADMISSION, job(2, "linux pr", result)])
                self.assertEqual(self.invoke("rerun"), [RETRY])

    def test_every_peer_must_have_a_known_allowed_result(self):
        missing = CHECK.copy()
        del missing["conclusion"]
        blocked = ("failure", "timed_out", "cancelled", "action_required", None, "unknown")
        for peer in (missing, dict(CHECK, status="in_progress", conclusion="success"),
                     job(1, "plan", "cancelled"), job(1, "plan", "timed_out"),
                     *(job(9, "linux pr", result) for result in blocked)):
            with self.subTest(peer=peer):
                self.jobs(51, [ADMISSION, peer, job(10, "linux pr", "success")])
                self.assertEqual(self.invoke("rerun"), [])

    def test_admission_notice_explains_the_retry_for_this_attempt(self):
        self.assertEqual(self.invoke("comment"), [NOTICE])
        self.assertIn("edit the PR body to retry", self.posts[0][1]["body"])
        filler = [job(n, "part", "success") for n in range(100, 199)]
        timeout = dict(CHECK, conclusion="timed_out", html_url="https://x/linux")
        self.jobs(51, [ADMISSION, *filler, timeout])
        self.assertEqual(self.invoke("rerun"), [])
        self.assertEqual(self.invoke("comment"), [NOTICE])
        body = self.posts[0][1]["body"]
        self.assertIn("https://x/linux", body)
        self.assertIn("manually", body)
        self.assertNotIn("edit the PR body to retry", body)

    def test_incomplete_peer_blocks_an_edit_but_preserves_the_notice(self):
        self.jobs(51, [ADMISSION, {"id": 2, "name": "linux pr"}])
        self.assertEqual(self.invoke("rerun"), [])
        self.assertEqual(self.invoke("comment"), [NOTICE])
        self.assertIn("manually", self.posts[0][1]["body"])

    def test_failed_admission_names_its_errors_once_per_attempt(self):
        self.routes["check-runs/7/annotations"] = [[
            {"annotation_level": "failure", "message": "UI PRs need screen evidence"},
            {"annotation_level": "failure", "message": "Process completed with exit code 1."},
            {"annotation_level": "warning", "message": "slow"},
            {"annotation_level": "failure", "message": "ping @someone"}]]
        self.assertEqual(self.invoke("comment"), [NOTICE])
        body = self.posts[0][1]["body"]
        self.assertIn("- UI PRs need screen evidence", body)
        self.assertNotIn("exit code", body)
        self.assertNotIn("slow", body)
        self.assertIn("ping @\u200bsomeone", body)
        self.routes[NOTICE] = [[{"body": body}]]
        self.assertEqual(self.invoke("comment"), [])
        self.run51["run_attempt"] = 2
        self.jobs(51, [ADMISSION], attempt=2)
        self.assertEqual(self.invoke("comment", attempt=1), [])
        self.assertEqual(self.invoke("comment", attempt=2), [NOTICE])
        self.assertIn("run=51 attempt=2", self.posts[0][1]["body"])

    def test_notices_and_body_edits_require_a_completed_failed_run(self):
        for status, conclusion in (("completed", "success"), ("in_progress", None)):
            with self.subTest(status=status):
                self.run51.update(status=status, conclusion=conclusion)
                self.assertEqual(self.invoke("comment"), [])
                self.assertEqual(self.invoke("rerun"), [])

    def test_a_ready_trigger_can_select_one_association_but_cannot_replace_it(self):
        self.run51["pull_requests"] = [{"number": 5}, {"number": 6}]
        self.jobs(51, [plan(6), ADMISSION])
        self.assertEqual(self.invoke("comment"), ["issues/6/comments"])
        self.assertEqual(self.invoke("rerun"), [])
        self.assertEqual(self.invoke("rerun", pr=6), [RETRY])
        self.run51["pull_requests"] = [{"number": 5}]
        for trigger in (plan(6), plan(5, 6)):
            self.jobs(51, [trigger, ADMISSION])
            self.assertEqual(self.invoke("comment"), [])
            self.assertEqual(self.invoke("rerun"), [])
            self.jobs(51, [trigger, ADMISSION, INFRA])
            self.assertEqual(self.invoke("retry"), [])

    def test_a_direct_link_must_agree_with_the_run_even_if_the_commit_matches(self):
        self.run51["pull_requests"] = [{"number": 5, "head": {"sha": HEAD, "ref": "other"}}]
        self.routes["pulls"] = [[pull(5)]]
        self.assertEqual(self.invoke("comment"), [])
        self.assertEqual(self.invoke("rerun"), [])
        self.jobs(51, [plan(5), ADMISSION, INFRA])
        self.assertEqual(self.invoke("retry"), [])

    def test_missing_associations_use_all_source_branch_pages_before_acting(self):
        self.run51["pull_requests"] = []
        closed = [pull(n, state="closed", closed_at=BEFORE) for n in range(100, 200)]
        self.routes["pulls"] = [closed, [pull(5)]]
        self.jobs(51, [ADMISSION, INFRA])
        self.assertEqual(self.invoke("retry"), [RETRY])
        self.assertEqual(self.invoke("comment"), [NOTICE])
        self.routes["pulls"] = [[pull(5), *closed[1:]], [pull(6)]]
        self.assertEqual(self.invoke("retry"), [])
        self.assertEqual(self.invoke("comment"), [])
        self.jobs(51, [ADMISSION])
        self.assertEqual(self.invoke("rerun"), [])
        self.jobs(51, [plan(6), ADMISSION, INFRA])
        self.assertEqual(self.invoke("comment"), ["issues/6/comments"])
        self.assertEqual(self.invoke("retry"), [RETRY])
        self.routes["pulls"] = [[]]
        self.jobs(51, [INFRA])
        self.assertEqual(self.invoke("retry"), [])

    def test_without_a_plan_trigger_only_one_possible_owner_at_run_creation_can_act(self):
        self.run51["pull_requests"] = []
        self.jobs(51, [job(1, "plan", "failure"), ADMISSION])
        self.routes["check-runs/1/annotations"] = [[{"message": "The job was not acquired by Runner"}]]
        closed = pull(5, state="closed", closed_at=AFTER)
        successor = pull(6, created_at=AFTER)
        for earlier, current, eligible in (
                (closed, successor, False), (None, successor, False), (closed, pull(6), False),
                (pull(5, state="closed", closed_at=START), pull(6), False),
                (pull(5, "b" * 40), pull(6), False),
                (pull(5, state="closed", closed_at=BEFORE), pull(6), True),
                (None, pull(6, created_at=START), True)):
            with self.subTest(earlier=earlier, current=current):
                self.routes["pulls"] = [[current, earlier] if earlier else [current]]
                self.routes["pulls/5"] = [earlier]
                self.routes["pulls/6"] = [current]
                self.assertEqual(self.invoke("comment"), ["issues/6/comments"] if eligible else [])
                self.assertEqual(self.invoke("retry"), [RETRY] if eligible else [])
                self.assertEqual(self.invoke("rerun", pr=6), [RETRY] if eligible else [])

    def test_late_plan_trigger_can_distinguish_historical_owners_but_cannot_transfer_a_run(self):
        self.run51["pull_requests"] = []
        closed = pull(5, state="closed", closed_at=AFTER)
        self.routes["pulls/5"] = [closed]
        filler = [job(n, "part", "success") for n in range(100, 200)]
        for owner, current, eligible in ((6, pull(6), True), (5, pull(6), False), (6, pull(6, created_at=AFTER), False)):
            with self.subTest(owner=owner, current=current):
                self.jobs(51, [*filler, plan(owner), ADMISSION, INFRA])
                self.routes["pulls"] = [[closed, current]]
                self.routes["pulls/6"] = [current]
                self.assertEqual(self.invoke("comment"), ["issues/6/comments"] if eligible else [])
                self.assertEqual(self.invoke("retry"), [RETRY] if eligible else [])

    def test_a_direct_link_cannot_belong_to_a_pr_created_after_the_run(self):
        self.routes["pulls/5"] = [pull(5, created_at=AFTER)]
        self.assertEqual(self.invoke("comment"), [])
        self.assertEqual(self.invoke("rerun"), [])
        self.jobs(51, [ADMISSION, INFRA])
        self.assertEqual(self.invoke("retry"), [])

    def test_only_current_open_heads_match_and_draft_policy_belongs_to_admission(self):
        for links in ([{"number": 5}], []):
            self.run51["pull_requests"] = links
            self.routes["pulls"] = [[pull(5)]]
            for pr in (pull(5, "b" * 40), pull(5, state="closed"), pull(5, source="fork/r"), pull(5, draft=True)):
                with self.subTest(links=links, pr=pr):
                    self.routes["pulls/5"] = [pr]
                    self.jobs(51, [ADMISSION])
                    self.assertEqual(self.invoke("comment"), [])
                    self.assertEqual(self.invoke("rerun"), [])
                    self.assertEqual(self.invoke("screens"), [])
                    self.jobs(51, [ADMISSION, INFRA])
                    self.assertEqual(self.invoke("retry"), [RETRY] if pr["draft"] else [])

    def test_only_the_requested_attempt_contributes_jobs_including_late_pages(self):
        filler = [job(n, "part", "success") for n in range(100, 200)]
        self.jobs(51, [CHECK])
        self.jobs(51, [*filler, INFRA], attempt=2)
        self.invoke("explain", attempt=1)
        self.assertIn("linux pr: check", self.output)
        self.assertNotIn("worker", self.output)
        self.invoke("explain", attempt=2)
        self.assertIn("worker: unassigned", self.output)
        self.assertNotIn("linux pr", self.output)
        self.jobs(51, [ADMISSION, *filler, plan(6), INFRA])
        self.assertEqual(self.invoke("comment"), [])
        self.assertEqual(self.invoke("retry"), [])
        self.jobs(51, [])
        self.assertEqual(self.invoke("retry"), [])
        self.jobs(51, [*filler, INFRA])
        self.assertEqual(self.invoke("retry"), [RETRY])

    def test_partial_run_or_attempt_evidence_never_authorizes_a_write(self):
        self.routes[CHECKS][0]["total_count"] += 1
        self.assertEqual(self.invoke("rerun", error="incomplete"), [])
        self.assertEqual(self.invoke("screens", error="incomplete"), [])
        self.runs(self.run51)
        self.jobs(51, [ADMISSION, INFRA])
        self.routes[f"{RUNS}/51/attempts/1/jobs"][0]["total_count"] += 1
        self.assertEqual(self.invoke("comment", error="incomplete"), [])
        self.assertEqual(self.invoke("retry", error="incomplete"), [])
        self.assertEqual(self.invoke("screens", error="incomplete"), [])

    def test_duplicate_or_unrelated_rows_cannot_complete_an_attempt(self):
        for row, error in ((ADMISSION, "incomplete"), (dict(INFRA, head_sha="b" * 40), "another head"),
                           (dict(INFRA, run_id=52), "another run"), (dict(INFRA, run_attempt=2), "another run")):
            with self.subTest(row=row):
                self.jobs(51, [ADMISSION, row])
                self.assertEqual(self.invoke("comment", error=error), [])


if __name__ == "__main__":
    unittest.main()
