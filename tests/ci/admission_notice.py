#!/usr/bin/env python3
import os
import subprocess
import sys

from conflict_alert import github, pages
from pr_run import current_attempt, open_pull, same_source, selected_checks
from report_issue import action_rows

MARKER = "<!-- admission-failure run={run} attempt={attempt} -->"
NOISE = "Process completed with exit code"
BODY_JOBS = {"plan", "admission"}


def admission(jobs):
    return next((job for job in jobs if job["name"] == "admission"), None)


def reasons(annotations):
    found = []
    for item in annotations:
        message = (item.get("message") or "").strip()
        if item.get("annotation_level") == "failure" and message and not message.startswith(NOISE):
            message = message.replace("@", "@\u200b")[:500]
            if message not in found:
                found.append(message)
    return found


def comment_body(run, job, annotations):
    marker = MARKER.format(run=run["id"], attempt=run["run_attempt"])
    lines = reasons(annotations) or ["No error annotation; open the job for its log."]
    listed = "\n".join(f"- {line}" for line in lines)
    return (f"{marker}\nAdmission failed for `{run['head_sha'][:12]}` ([job]({job['html_url']})):\n\n{listed}\n\n"
            "If only `plan` and `admission` failed, editing the PR body reruns them; otherwise push a fix.")


def ready(pr, head):
    return pr is not None and pr["draft"] is False and pr["head"]["sha"] == head


def failed(attempt):
    return attempt is not None and attempt.run["status"] == "completed" and attempt.run["conclusion"] == "failure"


def comment(repo, run_id, run_attempt):
    attempt = current_attempt(repo, run_id, run_attempt)
    if not failed(attempt):
        return None
    job = admission(attempt.jobs)
    if job is None or job["conclusion"] != "failure":
        return None
    pr = open_pull(repo, attempt)
    if not ready(pr, attempt.run["head_sha"]):
        return None
    number = pr["number"]
    body = comment_body(attempt.run, job, list(pages(github, f"repos/{repo}/check-runs/{job['id']}/annotations?")))
    marker = body.split("\n", 1)[0]
    if any(marker in (c.get("body") or "") for c in pages(github, f"repos/{repo}/issues/{number}/comments?")):
        return None
    github("POST", f"repos/{repo}/issues/{number}/comments", [("body", body)])
    return number


def newest_run(runs):
    return max(filter(selected_checks, runs), key=lambda run: run["run_number"], default=None)


def edited_attempt(repo, number, head):
    edited = github("GET", f"repos/{repo}/pulls/{number}")
    if edited["state"] != "open" or not ready(edited, head):
        return None
    path = f"repos/{repo}/actions/workflows/check.yml/runs?event=pull_request&head_sha={head}&per_page=100"
    runs = action_rows(path, "workflow_runs")
    candidates = (run for run in runs if selected_checks(run) and run["head_sha"] == head and same_source(run, edited)
                  and (not run.get("pull_requests") or any(pr["number"] == number for pr in run["pull_requests"])))
    for candidate in sorted(candidates, key=lambda item: item["run_number"], reverse=True):
        attempt = current_attempt(repo, candidate["id"], candidate["run_attempt"])
        if attempt is None or attempt.run["head_sha"] != head:
            return None
        pr = open_pull(repo, attempt)
        if pr is None:
            return None
        if pr["number"] == number:
            return attempt if ready(pr, head) else None
    return None


def rerun(repo, number, head):
    attempt = edited_attempt(repo, number, head)
    if not failed(attempt):
        return None
    failures = {job["name"] for job in attempt.jobs if job["conclusion"] == "failure"}
    if "admission" not in failures or not failures <= BODY_JOBS:
        return None
    run_id = attempt.run["id"]
    github("POST", f"repos/{repo}/actions/runs/{run_id}/rerun-failed-jobs")
    return run_id


def main():
    repo = os.environ["GITHUB_REPOSITORY"]
    try:
        if sys.argv[1] == "comment":
            print("commented on:", comment(repo, os.environ["RUN_ID"], os.environ["RUN_ATTEMPT"]))
        else:
            print("reran run:", rerun(repo, int(os.environ["PR"]), os.environ["HEAD_SHA"]))
    except subprocess.CalledProcessError as error:
        print(f"::error::{error}: {(error.stderr or '').strip()}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
