from dataclasses import dataclass
from urllib.parse import urlencode

from conflict_alert import github, pages
from pr_data import instant
from report_issue import action_rows, run_jobs


@dataclass(frozen=True)
class Attempt:
    run: dict
    jobs: list


def current_attempt(repo, run_id, attempt):
    path = f"repos/{repo}/actions/runs/{run_id}"
    if attempt is None:
        attempt = github("GET", path)["run_attempt"]
    jobs = run_jobs(repo, run_id, attempt)
    run = github("GET", path)
    if run["id"] != int(run_id) or run["run_attempt"] != int(attempt):
        return None
    if any(job.get("head_sha", run["head_sha"]) != run["head_sha"] for job in jobs):
        raise ValueError(f"jobs from another head in {path}")
    return Attempt(run, jobs)


def selected_checks(run):
    return run["name"] == "Selected checks" and run["event"] == "pull_request"


def check_workflow(repo, run):
    return (selected_checks(run) and run["path"] == ".github/workflows/check.yml"
            and run["repository"]["full_name"] == repo)


def plan_triggers(jobs):
    return {step["name"] for job in jobs if job["name"] == "plan" for step in job.get("steps") or ()
            if step["name"].startswith("PR admission trigger ")}


def triggered(triggers, number):
    return triggers == {f"PR admission trigger {number} ready"}


def same_source(run, pr):
    head = pr["head"]
    source = (head.get("repo") or {}).get("full_name")
    return (source is not None and (run.get("head_repository") or {}).get("full_name") == source
            and run["head_branch"] == head["ref"])


def matches_link(run, link):
    head, base = link.get("head", {}), link.get("base", {})
    return (head.get("sha", run["head_sha"]) == run["head_sha"]
            and head.get("ref", run["head_branch"]) == run["head_branch"]
            and ("repo" not in head or head["repo"]["id"] == run["head_repository"]["id"])
            and ("repo" not in base or base["repo"]["id"] == run["repository"]["id"]))


def possible_owner(repo, run, pr):
    started = instant(run["created_at"])
    return (pr["base"]["repo"]["full_name"] == repo and same_source(run, pr)
            and instant(pr["created_at"]) <= started
            and (pr["closed_at"] is None or started <= instant(pr["closed_at"])))


def associated_numbers(repo, run):
    links = run.get("pull_requests")
    if links:
        return {link["number"] for link in links if matches_link(run, link)}
    source = (run.get("head_repository") or {}).get("full_name")
    if not source or not run["head_branch"]:
        return set()
    owner = source.split("/", 1)[0]
    query = urlencode({"state": "all", "head": f"{owner}:{run['head_branch']}"})
    seen, numbers = set(), set()
    for pr in pages(github, f"repos/{repo}/pulls?{query}"):
        number = pr["number"]
        if number in seen:
            raise ValueError(f"repeated PR {number} in branch history")
        seen.add(number)
        if possible_owner(repo, run, pr):
            numbers.add(number)
    return numbers


def run_owner(repo, attempt):
    run = attempt.run
    if not check_workflow(repo, run):
        return None
    numbers = associated_numbers(repo, run)
    if triggers := plan_triggers(attempt.jobs):
        numbers = {n for n in numbers if triggered(triggers, n)}
    if len(numbers) != 1:
        return None
    number, = numbers
    pr = github("GET", f"repos/{repo}/pulls/{number}")
    return pr if pr["number"] == number and possible_owner(repo, run, pr) else None


def open_head(pr):
    return pr["head"]["sha"] if pr and pr["state"] == "open" else None


def ready(pr, head):
    return pr is not None and pr["draft"] is False and open_head(pr) == head


def latest_pr_attempt(repo, pr):
    head, number = pr["head"]["sha"], pr["number"]
    path = f"repos/{repo}/actions/workflows/check.yml/runs?event=pull_request&head_sha={head}&per_page=100"
    runs = action_rows(path, "workflow_runs")
    candidates = (run for run in runs
                  if check_workflow(repo, run) and run["head_sha"] == head and same_source(run, pr)
                  and (not run.get("pull_requests") or any(link["number"] == number for link in run["pull_requests"])))
    for candidate in sorted(candidates, key=lambda item: item["run_number"], reverse=True):
        attempt = current_attempt(repo, candidate["id"], candidate["run_attempt"])
        if attempt is None or attempt.run["head_sha"] != head:
            return None
        owner = run_owner(repo, attempt)
        if owner is None:
            return None
        if owner["number"] == number:
            return attempt if ready(owner, head) else None
    return None
