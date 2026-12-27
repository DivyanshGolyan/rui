#!/usr/bin/env python3
from dataclasses import dataclass
import os
import subprocess
import sys

from conflict_alert import github, pages
from failure_cause import BENIGN_CONCLUSIONS
from pr_run import current_attempt, open_head, run_owner, same_source, selected_checks
from report_issue import action_rows

MARKER = "<!-- admission-failure run={run} attempt={attempt} -->"
NOISE = "Process completed with exit code"


@dataclass(frozen=True)
class AdmissionFailure:
    job: dict
    blocker: dict | None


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


def comment_body(run, failure, annotations):
    marker = MARKER.format(run=run["id"], attempt=run["run_attempt"])
    lines = reasons(annotations) or ["No error annotation; open the job for its log."]
    listed = "\n".join(f"- {line}" for line in lines)
    if failure.blocker is None:
        recovery = "If this is still the latest attempt on the ready PR, edit the PR body to retry the failed jobs."
    else:
        url = failure.blocker.get("html_url")
        blocker = f"[Another job]({url})" if url else "Another job"
        recovery = (f"{blocker} prevents a body edit from retrying this run. "
                    "Check its result, then rerun failed jobs manually or push a fix.")
    return (f"{marker}\nAdmission failed for `{run['head_sha'][:12]}` ([job]({failure.job['html_url']})):\n\n"
            f"{listed}\n\n{recovery}")


def ready(pr, head):
    return pr is not None and pr["draft"] is False and open_head(pr) == head


def failed(result):
    return result is not None and result.get("status") == "completed" and result.get("conclusion") == "failure"


def admission_failure(attempt):
    if attempt is None or not failed(attempt.run):
        return None
    job = admission(attempt.jobs)
    if not failed(job):
        return None
    for peer in attempt.jobs:
        if peer["id"] == job["id"] or (peer["name"] == "plan" and failed(peer)):
            continue
        if peer.get("status") != "completed" or peer.get("conclusion") not in BENIGN_CONCLUSIONS:
            return AdmissionFailure(job, peer)
    return AdmissionFailure(job, None)


def comment(repo, run_id, run_attempt):
    attempt = current_attempt(repo, run_id, run_attempt)
    failure = admission_failure(attempt)
    if failure is None:
        return None
    pr = run_owner(repo, attempt)
    if not ready(pr, attempt.run["head_sha"]):
        return None
    number = pr["number"]
    annotations = pages(github, f"repos/{repo}/check-runs/{failure.job['id']}/annotations?")
    body = comment_body(attempt.run, failure, annotations)
    marker = body.split("\n", 1)[0]
    if any(marker in (c.get("body") or "") for c in pages(github, f"repos/{repo}/issues/{number}/comments?")):
        return None
    github("POST", f"repos/{repo}/issues/{number}/comments", [("body", body)])
    return number


def newest_run(runs):
    return max(filter(selected_checks, runs), key=lambda run: run["run_number"], default=None)


def edited_attempt(repo, number, head):
    edited = github("GET", f"repos/{repo}/pulls/{number}")
    if not ready(edited, head):
        return None
    path = f"repos/{repo}/actions/workflows/check.yml/runs?event=pull_request&head_sha={head}&per_page=100"
    runs = action_rows(path, "workflow_runs")
    candidates = (run for run in runs if selected_checks(run) and run["head_sha"] == head and same_source(run, edited)
                  and (not run.get("pull_requests") or any(pr["number"] == number for pr in run["pull_requests"])))
    for candidate in sorted(candidates, key=lambda item: item["run_number"], reverse=True):
        attempt = current_attempt(repo, candidate["id"], candidate["run_attempt"])
        if attempt is None or attempt.run["head_sha"] != head:
            return None
        pr = run_owner(repo, attempt)
        if pr is None:
            return None
        if pr["number"] == number:
            return attempt if ready(pr, head) else None
    return None


def rerun(repo, number, head):
    attempt = edited_attempt(repo, number, head)
    failure = admission_failure(attempt)
    if failure is None or failure.blocker is not None:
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
