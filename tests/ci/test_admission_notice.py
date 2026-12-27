import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


REPO = "o/r"
HEAD = "a" * 40
RUNS = "actions/runs"
CHECKS = "actions/workflows/check.yml/runs"
COMMITS = f"commits/{HEAD}/pulls"
RETRY = f"{RUNS}/51/rerun-failed-jobs"
NOTICE = "issues/5/comments"
CI = Path(__file__).resolve().parent


GH = '''import json, sys
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
args = sys.argv[1:]
url = urlsplit(next(a for a in args if a.startswith("repos/o/r/")))
path = url.path.removeprefix("repos/o/r/")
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


def run(number, *pulls, **changes):
    row = dict(id=number, name="Selected checks", event="pull_request", path=".github/workflows/check.yml",
               head_sha=HEAD, head_branch="topic", head_repository={"full_name": REPO}, repository={"full_name": REPO},
               run_number=number, run_attempt=1, status="completed", conclusion="failure",
               pull_requests=[{"number": n, "head": {"sha": HEAD}} for n in pulls])
    return {**row, **changes}


def pull(number, sha=HEAD, state="open", draft=False, source=REPO):
    return dict(number=number, state=state, draft=draft, base={"repo": {"full_name": REPO}},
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
        self.routes = {f"{RUNS}/51": [self.run51], "pulls/5": [pull(5)], "pulls/6": [pull(6)],
                       "check-runs/7/annotations": [[]], "check-runs/8/annotations": [[]],
                       "check-runs/9/annotations": [[]], NOTICE: [[]], "issues/6/comments": [[]]}
        self.runs(self.run51)
        self.jobs(51, [plan(5), ADMISSION])

    def runs(self, *rows):
        self.routes[RUNS] = self.routes[CHECKS] = inventory("workflow_runs", rows)

    def jobs(self, number, rows, attempt=1):
        path = f"{RUNS}/{number}"
        self.routes[f"{path}/jobs"] = self.routes[f"{path}/attempts/{attempt}/jobs"] = inventory("jobs", rows)

    def invoke(self, command, *, pr=5, attempt=1, fails=False):
        script = "failure_cause.py" if command in ("retry", "explain") else "admission_notice.py"
        args = [sys.executable, "-B", CI / script, command]
        if command == "retry":
            args.extend(["--run-id", "51"])
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            gh = directory / "gh"
            gh.write_text(f"#!{sys.executable}\n" + GH)
            gh.chmod(0o755)
            (directory / "responses").write_text(json.dumps(self.routes))
            writes = directory / "writes"
            writes.touch()
            env = dict(PATH=tmp, GITHUB_REPOSITORY=REPO, RUN_ID="51", RUN_ATTEMPT=str(attempt),
                       GITHUB_RUN_ID="51", GITHUB_RUN_ATTEMPT=str(attempt), PR=str(pr), HEAD_SHA=HEAD)
            result = subprocess.run(args, env=env, cwd=tmp, text=True, capture_output=True)
            self.assertEqual(result.returncode != 0, fails, result.stderr)
            if fails:
                self.assertIn("incomplete", result.stderr)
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
        self.runs(self.run51, run(62, 5, status="in_progress", conclusion=None))
        self.assertEqual(self.invoke("rerun"), [])

    def test_an_edit_sees_the_matching_run_on_a_later_page(self):
        self.runs(*(run(n, 6) for n in range(100, 200)), self.run51)
        self.jobs(199, [plan(6), ADMISSION])
        self.assertEqual(self.invoke("rerun"), [RETRY])

    def test_body_only_failure_excludes_other_failed_jobs_and_passing_admission(self):
        for rows, expected in (([job(1, "plan", "failure"), ADMISSION, job(2, "linux pr", "skipped")], [RETRY]),
                               ([ADMISSION, CHECK], []), ([job(7, "admission", "success")], [])):
            self.jobs(51, rows)
            self.assertEqual(self.invoke("rerun"), expected)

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

    def test_comment_requires_run_and_admission_failure(self):
        self.run51["conclusion"] = "success"
        self.assertEqual(self.invoke("comment"), [])
        self.run51["conclusion"] = "failure"
        self.jobs(51, [job(7, "admission", "success")])
        self.assertEqual(self.invoke("comment"), [])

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

    def test_missing_associations_use_all_commit_pages_before_acting(self):
        self.run51["pull_requests"] = []
        closed = [pull(n, state="closed") for n in range(100, 200)]
        self.routes[COMMITS] = [closed, [pull(5)]]
        self.jobs(51, [ADMISSION, INFRA])
        self.assertEqual(self.invoke("retry"), [RETRY])
        self.assertEqual(self.invoke("comment"), [NOTICE])
        self.routes[COMMITS] = [[pull(5), *closed[1:]], [pull(6)]]
        self.assertEqual(self.invoke("retry"), [])
        self.assertEqual(self.invoke("comment"), [])
        self.jobs(51, [ADMISSION])
        self.assertEqual(self.invoke("rerun"), [])
        self.jobs(51, [plan(6), ADMISSION, INFRA])
        self.assertEqual(self.invoke("comment"), ["issues/6/comments"])
        self.assertEqual(self.invoke("retry"), [RETRY])
        self.routes[COMMITS] = [[]]
        self.jobs(51, [INFRA])
        self.assertEqual(self.invoke("retry"), [])

    def test_only_current_open_heads_match_and_draft_policy_belongs_to_admission(self):
        self.jobs(51, [ADMISSION, INFRA])
        for links in ([{"number": 5}], []):
            self.run51["pull_requests"] = links
            self.routes[COMMITS] = [[pull(5)]]
            for pr in (pull(5, "b" * 40), pull(5, state="closed"), pull(5, source="fork/r"), pull(5, draft=True)):
                with self.subTest(links=links, pr=pr):
                    self.routes["pulls/5"] = [pr]
                    self.assertEqual(self.invoke("comment"), [])
                    self.assertEqual(self.invoke("rerun"), [])
                    self.assertEqual(self.invoke("retry"), [RETRY] if pr["draft"] else [])

    def test_only_the_requested_attempt_contributes_jobs_including_late_pages(self):
        filler = [job(n, "part", "success") for n in range(100, 200)]
        self.jobs(51, [CHECK])
        self.jobs(51, [*filler, INFRA], attempt=2)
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
        self.assertEqual(self.invoke("rerun", fails=True), [])
        self.runs(self.run51)
        self.jobs(51, [ADMISSION, INFRA])
        self.routes[f"{RUNS}/51/attempts/1/jobs"][0]["total_count"] += 1
        self.assertEqual(self.invoke("comment", fails=True), [])
        self.assertEqual(self.invoke("retry", fails=True), [])


if __name__ == "__main__":
    unittest.main()
