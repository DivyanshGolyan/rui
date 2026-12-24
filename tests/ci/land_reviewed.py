#!/usr/bin/env python3
import sys

from admission_notice import admission, newest_run
from conflict_alert import github, pages
from merge_review import READ_ERRORS, full_id, pr_refusal
from pr_timeline import REPO, instant

OWNER = REPO.split("/")[0]
GENERATED = {"model-catalog/main", "statement-table/main"}


def owned(pr):
    return (pr["user"]["login"] == OWNER and pr["state"] == "open" and pr["base"]["ref"] == "main"
            and (pr["head"]["repo"] or {}).get("full_name") == REPO and pr["head"]["ref"] not in GENERATED)


def missing_parents(api, pr, repo=REPO):
    number, head = pr["number"], pr["head"]["sha"]
    parents = {}
    commits = list(pages(api, f"repos/{repo}/compare/{pr['base']['ref']}...{head}?", "commits"))
    if len(commits) != pr["commits"] or not commits or commits[-1]["sha"] != head:
        raise ValueError("incomplete commit list")
    for commit in commits:
        for other in pages(api, f"repos/{repo}/commits/{commit['sha']}/pulls?"):
            if other["number"] != number and other["merged_at"]:
                parents[other["number"]] = other["head"]["sha"]
    return [parent for parent, final in sorted(parents.items())
            if api("GET", f"repos/{repo}/compare/{final}...{head}")["status"] not in ("ahead", "identical")]


def admitted(api, number, head):
    root = f"repos/{REPO}"
    runs = api("GET", f"{root}/actions/workflows/check.yml/runs?event=pull_request&head_sha={head}&per_page=100")
    if runs["total_count"] != len(runs["workflow_runs"]):
        return False
    run = newest_run(runs["workflow_runs"])
    if not run or run["head_sha"] != head or run["status"] != "completed" or run["conclusion"] != "success":
        return False
    if not any(pr["number"] == number and pr["head"]["sha"] == head for pr in run["pull_requests"]):
        return False
    attempt = f"{root}/actions/runs/{run['id']}/attempts/{run['run_attempt']}"
    jobs = api("GET", f"{attempt}/jobs?per_page=100")
    if jobs["total_count"] != len(jobs["jobs"]):
        return False
    job = admission(jobs["jobs"])
    if not job or job["head_sha"] != head or job["status"] != "completed" or job["conclusion"] != "success":
        return False
    checks = api("GET", f"{root}/commits/{head}/check-runs?check_name=admission&filter=latest&per_page=100")
    rows = checks["check_runs"]
    if checks["total_count"] != len(rows) or any(row["status"] != "completed" for row in rows):
        return False
    matches = [row for row in rows if row["id"] == job["id"]]
    if len(matches) != 1 or any(matches[0][key] != job[key] for key in ("name", "conclusion", "head_sha")):
        return False
    return all(instant(row["completed_at"]) < instant(matches[0]["completed_at"])
               for row in rows if row["id"] != job["id"])


def refusal(api, pr, head):
    number = pr["number"]
    if not owned(pr) or pr["draft"] is not False or pr["auto_merge"] is not None:
        return "expected a ready owner PR into main without native auto-merge"
    if not full_id(head) or pr["head"]["sha"] != head:
        return "expected the PR's full current head SHA"
    if not admitted(api, number, head):
        return "waiting for current-head admission"
    if missing := missing_parents(api, pr):
        return "missing the final head of " + ", ".join(f"#{parent}" for parent in missing)
    return pr_refusal(number, api=api, expected_head=head)


def manual_refusal(number, head, api=github):
    return refusal(api, api("GET", f"repos/{REPO}/pulls/{number}"), head)


def attempt(api, number):
    path = f"repos/{REPO}/pulls/{number}"
    pr = api("GET", path)
    if not owned(pr):
        return "not a reviewed owner PR into main"
    if pr["auto_merge"] is not None:
        query = """mutation($id:ID!) {
          disablePullRequestAutoMerge(input:{pullRequestId:$id}) { pullRequest { autoMergeRequest { enabledAt } } }
        }"""
        result = api("POST", "graphql", [("query", query), ("id", pr["node_id"])])
        if result.get("errors") or result["data"]["disablePullRequestAutoMerge"]["pullRequest"]["autoMergeRequest"] is not None:
            raise ValueError("could not disarm native auto-merge")
        return "disabled native auto-merge; check again on the next event"
    head = pr["head"]["sha"]
    if reason := refusal(api, pr, head):
        return reason
    result = api("PUT", path + "/merge", [("sha", head), ("merge_method", "squash")])
    if result["merged"] is not True:
        raise ValueError("merge declined")
    return f"merged {head}"


def main():
    failed = False
    for pr in pages(github, f"repos/{REPO}/pulls?state=open&base=main"):
        if not owned(pr):
            continue
        number = pr["number"]
        try:
            print(f"PR #{number}: {attempt(github, number)}")
        except READ_ERRORS as error:
            print(f"PR #{number}: could not confirm landing ({type(error).__name__})", file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
