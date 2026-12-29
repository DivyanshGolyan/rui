#!/usr/bin/env python3
import os
import time

from conflict_alert import github, pages
from pr_run import latest_pr_attempt, plan_triggers, ready


POLL_SECONDS = 5
WAIT_SECONDS = 420
PLAN_SCREEN_CHECK = "Require named screens before starting Linux"


def eligible_pr(pr, repo, head):
    return ready(pr, head) and (pr["head"].get("repo") or {}).get("full_name") == repo


def decide(pr, repo, head, attempt, events, expired):
    if not eligible_pr(pr, repo, head):
        return "stop", "PR is closed, draft, or no longer at the published head"
    if attempt is None:
        return "stop", "No current PR run could be confirmed for the published screens"
    run, jobs = attempt.run, attempt.jobs
    ready_at = max((event["created_at"] for event in events if event.get("event") == "ready_for_review"), default="")
    plan = next((job for job in jobs if job["name"] == "plan"), {})
    if plan.get("conclusion") == "skipped":
        return "stop", "The draft run skipped planning. The next ready run will read the screens."
    if plan_triggers(jobs):
        after_ready = run["created_at"] >= ready_at
    else:
        after_ready = len(run.get("pull_requests") or ()) == 1 and run["created_at"] > ready_at
    if not after_ready:
        return "stop", "::warning::Cannot confirm the PR or ready transition for this run; check the current plan and admission, then rerun the failed screen gate if needed"
    screen = next((step for step in plan.get("steps", []) if step["name"] == PLAN_SCREEN_CHECK), {})
    if screen.get("conclusion") == "failure" and plan["status"] == "completed" and run["status"] == "completed":
        return "rerun", plan["id"]
    if screen.get("status") == "in_progress" or screen.get("conclusion") == "failure":
        if expired:
            return "stop", "::warning::Screen preflight did not finish; rerun the plan if it missed the published screens"
        return "wait", None
    admission = next((job for job in jobs if job["name"] == "admission"), None)
    if admission is None or admission["status"] in ("queued", "waiting", "pending", "requested"):
        return "stop", "Admission has not started; it will read the screens"
    if admission["status"] != "completed" or run["status"] != "completed":
        if expired:
            return "stop", "::warning::Admission did not finish; rerun it manually if it failed before seeing the screens"
        return "wait", None
    if admission["conclusion"] != "failure":
        return "stop", "Admission did not fail; no retry needed"
    return "rerun", admission["id"]


def snapshot(repo, number, head):
    pr = github("GET", f"repos/{repo}/pulls/{number}")
    if not eligible_pr(pr, repo, head):
        return pr, None, []
    attempt = latest_pr_attempt(repo, pr)
    if attempt is None:
        return pr, None, []
    events = list(pages(github, f"repos/{repo}/issues/{number}/timeline?"))
    return pr, attempt, events


def recheck(repo, number, head, *, read=snapshot, api=github, sleep=time.sleep, clock=time.monotonic):
    deadline = clock() + WAIT_SECONDS
    while True:
        pr, attempt, events = read(repo, number, head)
        action, value = decide(pr, repo, head, attempt, events, clock() >= deadline)
        if action == "stop":
            return value
        if action == "wait":
            sleep(POLL_SECONDS)
            continue
        fresh_pr, fresh, fresh_events = read(repo, number, head)
        run = attempt.run
        if (fresh is None or fresh_pr["head"]["ref"] != pr["head"]["ref"]
                or (fresh.run["id"], fresh.run["run_attempt"]) != (run["id"], run["run_attempt"])):
            continue
        fresh_action, fresh_value = decide(fresh_pr, repo, head, fresh, fresh_events, clock() >= deadline)
        if (fresh_action, fresh_value) != ("rerun", value):
            continue
        api("POST", f"repos/{repo}/actions/jobs/{value}/rerun")
        name = next(job["name"] for job in fresh.jobs if job.get("id") == value)
        return f"Rerun {name} in run {run['id']}"


if __name__ == "__main__":
    print(recheck(os.environ["GITHUB_REPOSITORY"], int(os.environ["PR"]), os.environ["HEAD_SHA"]))
