#!/usr/bin/env python3
"""Name why a Selected checks or Promote run failed, and retry eligible failures.

A job failed for infrastructure when no runner ran it or the runner was lost,
or when a step that only fetches or installs stopped: cancelled, or failed with
a network error in that step's own log. Every other failed or cancelled job is
a check failure, including a timeout in a step that builds or tests.

`explain` runs in an aggregate whose requirement failed and prints each failed
job of the run attempt with its cause. `retry` runs after the run completes:
it retries infrastructure failures on the first attempt of a current PR or
promotion. Later attempts of the latest promotion retry only when no runner
took any of the failed jobs outside the aggregates. A promotion also reruns
`qualified` and Release, so publication still waits for every tier.
"""
import argparse
import json
import os

from infra_cause import cause, needs_log
from pr_run import current_attempt, open_head, run_owner
from report_issue import annotations, gh, job_log, run_jobs

BENIGN_CONCLUSIONS = ("success", "skipped", "neutral")
AGGREGATES = frozenset({"linux", "macos", "admission"})
PROMOTE = "Promote"
PROMOTE_EVENTS = frozenset({"workflow_dispatch", "schedule"})
# GitHub: a called workflow's jobs are named after each caller job ("qualify / selected / linux").
PROMOTE_AGGREGATES = frozenset({"qualified"})
INFRA = frozenset({"infra", "unassigned"})


def causes(jobs, annotations_of, log_of, finished=True):
    found = []
    for job in jobs:
        if job["name"].rsplit(" / ", 1)[-1] in AGGREGATES | PROMOTE_AGGREGATES or job["conclusion"] in BENIGN_CONCLUSIONS:
            continue
        if job["status"] != "completed" and not finished:
            continue
        kind, why = cause(job, annotations_of(job), log_of(job) if needs_log(job) else None)
        if kind == "infra" and not (job.get("runner_id") or job.get("runner_name") or job.get("steps")):
            kind = "unassigned"
        found.append((job["name"], kind, why))
    return found


def promotion(run):
    return run["event"] in PROMOTE_EVENTS and run["name"] == PROMOTE


def attempt_refusal(run, found):
    if run["event"] != "pull_request" and not promotion(run):
        return f"the run is a {run['event']} run of {run['name']}, neither a pull request's admission nor a promotion"
    if not found:
        return "only an aggregate failed, so the failure is its requirement, not infrastructure"
    if checks := [name for name, kind, _ in found if kind not in INFRA]:
        return "checks failed: " + ", ".join(checks)
    if run["run_attempt"] != 1:
        if not promotion(run):
            return f"attempt {run['run_attempt']} already follows a retry or a manual rerun"
        if any(kind != "unassigned" for _, kind, _ in found):
            return "after attempt 1 only jobs that never got a runner can retry"
    return None


def retry_refusal(run, found, current):
    if run["conclusion"] != "failure":
        return f"the run concluded {run['conclusion']}"
    if refusal := attempt_refusal(run, found):
        return refusal
    if promotion(run):
        if current != run["id"]:
            return f"promotion run {current} started later; a rerun would queue behind or displace it"
        return None
    if current is None:
        return "cannot confirm one open pull request for this run"
    if current != run["head_sha"]:
        return f"the PR's head moved to {current}; a rerun would cancel its newer run"
    return None


def failures(repository, jobs, finished):
    return causes(jobs, lambda job: annotations(repository, job), lambda job: job_log(repository, job["id"]),
                  finished)


def explain(repository, run_id, attempt, event, workflow):
    found = failures(repository, run_jobs(repository, run_id, attempt), finished=False)
    lines = [f"{name}: {kind}: {why}" for name, kind, why in found]
    if not found:
        lines.append("No job of this run failed: the requirement above failed by itself, "
                     "such as a draft or a selection its results do not match.")
    elif all(kind in INFRA for _, kind, _ in found):
        run = dict(event=event, name=workflow, run_attempt=int(attempt))
        if refusal := attempt_refusal(run, found):
            follow = f"No automatic retry: {refusal}."
        else:
            current_run = "no newer Promote run exists" if promotion(run) else "the PR is open at this head"
            follow = f"{workflow} retries the failed jobs if the run finishes with only these failures and {current_run}."
        lines.append(f"Only infrastructure failures so far. {follow}")
    print("\n".join(f"::error::{line}" for line in lines))
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as output:
            print("\n".join(f"- {line}" for line in lines), file=output)


def current(repository, attempt):
    run = attempt.run
    if promotion(run):
        runs = json.loads(gh("api", f"repos/{repository}/actions/workflows/{run['workflow_id']}/runs?per_page=1"))
        return runs["workflow_runs"][0]["id"] if runs["workflow_runs"] else None
    return open_head(run_owner(repository, attempt))


def retry(repository, run_id, dry_run, run_attempt=None):
    attempt = current_attempt(repository, run_id, run_attempt)
    if attempt is None or attempt.run["status"] != "completed":
        print("No retry: the completed attempt is no longer current.")
        return
    run = attempt.run
    found = failures(repository, attempt.jobs, finished=True)
    for name, kind, why in found:
        print(f"{name}: {kind}: {why}")
    if refusal := retry_refusal(run, found, current(repository, attempt)):
        print(f"No retry: {refusal}.")
        return
    action = "would rerun" if dry_run else "rerunning"
    print(f"Infrastructure only on attempt {run['run_attempt']} of {run['name']} for {run['head_sha']}: "
          f"{action} the failed jobs.")
    if not dry_run:
        gh("api", "-X", "POST", f"repos/{repository}/actions/runs/{run_id}/rerun-failed-jobs")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("explain", help="name each failed job of this run attempt and its cause")
    rerun = commands.add_parser("retry", help="rerun a completed run's eligible infrastructure failures")
    rerun.add_argument("--run-id", required=True)
    rerun.add_argument("--dry-run", action="store_true", help="classify without rerunning")
    args = parser.parse_args()
    repository = os.environ["GITHUB_REPOSITORY"]
    if args.command == "explain":
        explain(repository, os.environ["GITHUB_RUN_ID"], os.environ["GITHUB_RUN_ATTEMPT"],
                os.environ.get("GITHUB_EVENT_NAME"), os.environ.get("GITHUB_WORKFLOW"))
    else:
        retry(repository, args.run_id, args.dry_run, os.environ.get("RUN_ATTEMPT"))


if __name__ == "__main__":
    main()
