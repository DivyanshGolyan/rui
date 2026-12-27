from dataclasses import dataclass

from conflict_alert import github, pages
from report_issue import run_jobs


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


def open_source(repo, run, pr):
    return pr["state"] == "open" and pr["base"]["repo"]["full_name"] == repo and same_source(run, pr)


def associated_numbers(repo, run):
    links = run.get("pull_requests")
    if links:
        return {link["number"] for link in links if matches_link(run, link)}
    head = run["head_sha"]
    seen, numbers = set(), set()
    for pr in pages(github, f"repos/{repo}/commits/{head}/pulls?"):
        number = pr["number"]
        if number in seen:
            raise ValueError(f"repeated PR {number} in commit associations")
        seen.add(number)
        if open_source(repo, run, pr) and pr["head"]["sha"] == head:
            numbers.add(number)
    return numbers


def open_pull(repo, attempt):
    run = attempt.run
    if (not selected_checks(run) or run["path"] != ".github/workflows/check.yml"
            or run["repository"]["full_name"] != repo):
        return None
    numbers = associated_numbers(repo, run)
    if triggers := plan_triggers(attempt.jobs):
        numbers = {n for n in numbers if triggered(triggers, n)}
    if len(numbers) != 1:
        return None
    number, = numbers
    pr = github("GET", f"repos/{repo}/pulls/{number}")
    return pr if pr["number"] == number and open_source(repo, run, pr) else None
