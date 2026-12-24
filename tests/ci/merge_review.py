#!/usr/bin/env python3
import re
import subprocess
import sys
from pathlib import Path

from conflict_alert import COMMIT, github, pages
from pr_overlap import pr_files
from pr_timeline import MAINTAINERS, REPO, instant, review_outcomes
from strict_paths import STORE_AND_MIGRATIONS, strict

CONTEXT = """
query($owner:String!, $name:String!) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:NUMBER) {
      state isDraft headRefOid baseRefName baseRefOid
      reviewThreads(first:100) { totalCount nodes { id isResolved } }
      timelineItems(last:1, itemTypes:[BASE_REF_CHANGED_EVENT, AUTOMATIC_BASE_CHANGE_SUCCEEDED_EVENT, BASE_REF_FORCE_PUSHED_EVENT]) {
        nodes {
          ... on BaseRefChangedEvent { createdAt }
          ... on AutomaticBaseChangeSucceededEvent { createdAt }
          ... on BaseRefForcePushedEvent { createdAt }
        }
      }
    }
  }
}
"""
READ_ERRORS = (subprocess.SubprocessError, OSError, KeyError, TypeError, ValueError, AttributeError)
NEXT_STEP = ("Get one GPT-6.3 Astra review in a fresh Rui Session that did not write the code. "
             "Use Claude pr-reviewer only if Rui is unreachable. Post with `python3 tests/ci/open_pr.py review` "
             "(docs/agents/landing.md#review-evidence).")

REROLLED = "This head already has findings. Fix them on a new head or answer eligible findings."


def simultaneous(outcomes):
    return len(outcomes) > 1 and instant(outcomes[-2]["when"]) == instant(outcomes[-1]["when"])


def verdicts(outcomes):
    return [outcome for outcome in outcomes if outcome["source"] != "receipt"]


def unresolved(verdict):
    return not verdict["clean"] and not verdict.get("answered")


def refusal(number, outcomes, ignored=()):
    outcomes = verdicts(outcomes)
    note = "".join(f" Ignored a malformed marker: {message}" for message in ignored)
    if not outcomes:
        return f"PR #{number} has no completed review.{note} {NEXT_STEP}"
    last = outcomes[-1]
    if simultaneous(outcomes):
        return f"PR #{number} has simultaneous review outcomes. Request a fresh review."
    if unresolved(last):
        return (f"PR #{number}'s latest review ({last['when']}) has unresolved findings.{note} "
                "Fix them on a new head or answer eligible findings. See docs/agents/landing.md#review-evidence.")
    return None


def record(number, repo, api):
    comments = list(pages(api, f"repos/{repo}/issues/{number}/comments?"))
    reviews = list(pages(api, f"repos/{repo}/pulls/{number}/reviews?"))
    ignored = []
    return comments, verdicts(review_outcomes(comments, reviews, number, warn=ignored.append)), ignored


def full_id(oid):
    return isinstance(oid, str) and COMMIT.fullmatch(oid) and oid != "0" * 40


def ancestor(api, repo, before, after):
    result = api("GET", f"repos/{repo}/compare/{before}...{after}?per_page=1")
    return result["status"] == "ahead" and result["merge_base_commit"]["sha"] == before


def fork(api, repo, head, base):
    sha = api("GET", f"repos/{repo}/compare/{head}...{base}?per_page=1")["merge_base_commit"]["sha"]
    if not full_id(sha):
        raise ValueError("incomplete review comparison")
    return sha


def merged_tree(main, reviewed, cwd=Path(__file__).parent):
    def git(*args, timeout=10):
        return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True,
                              timeout=timeout).stdout.strip()

    shallow = git("rev-parse", "--is-shallow-repository") == "true"
    git("fetch", "--quiet", "--no-tags", "--no-write-fetch-head",
        *(["--unshallow", "--filter=blob:none"] if shallow else []), "origin", main, reviewed, timeout=120)
    try:
        return git("merge-tree", "--write-tree", "--no-messages", main, reviewed, timeout=120)
    except subprocess.CalledProcessError as failure:
        if failure.returncode == 1:
            return None
        raise


def same_change(api, repo, reviewed, head, base, merged):
    if reviewed == head:
        return True
    if not ancestor(api, repo, reviewed, head):
        return False

    def endpoints(commit):
        result = api("GET", f"repos/{repo}/compare/{commit}...{base}?per_page=1")
        source = result["base_commit"]
        tree, fork = source["commit"]["tree"]["sha"], result["merge_base_commit"]["sha"]
        if source["sha"] != commit or not full_id(tree) or not full_id(fork):
            raise ValueError("incomplete review comparison")
        return tree, fork

    before, after = endpoints(reviewed), endpoints(head)
    return before == after or merged(after[1], reviewed) == after[0]


def rerolled(prior, verdict, head):
    return verdict["clean"] and any(o["head"] in (verdict["head"], head) and unresolved(o) for o in prior)


def reviewer_refusal(api, repo, number, prior, verdict, head, base):
    if not full_id(verdict["head"]):
        return "Review requires a full commit ID."
    if rerolled(prior, verdict, head):
        return REROLLED
    covered = [verdict]
    answered = verdict.get("answered")
    if verdict.get("fixed") or answered:
        last = prior[-1] if prior else None
        if (not last or simultaneous(prior) or last["source"] != "interim" or not unresolved(last)
                or last.get("fixed") or not full_id(last["head"])):
            return "--fixed and --answered must immediately follow a posted review with findings."
        before, after = last["head"], verdict["head"]
        covers = answered if before == after else ancestor(api, repo, before, after)
        if not covers:
            return "Use a descendant of the reviewed head, or the same head with --answered."
        covered.append(last)
    for each in covered:
        read = each.get("base")
        if not full_id(read) or read != base and fork(api, repo, each["head"], read) != fork(api, repo, each["head"], base):
            return "The reviewed diff differs on the current base. Request a fresh review."
    if answered:
        _, paths = pr_files(api, repo, number)
        if strict(paths, STORE_AND_MIGRATIONS):
            return "--answered cannot cover Store or migration changes. Fix the findings or get a clean review on a new head."
    return None


def requested_on_base(comments, changed, answered):
    for comment in comments:
        if comment.get("author_association") not in MAINTAINERS:
            continue
        if not re.match(r"@codex\s+review\b", (comment.get("body") or "").lstrip(), re.I):
            continue
        posted = instant(comment["created_at"])
        if changed < posted < answered.replace(microsecond=0) and posted == instant(comment["updated_at"]):
            return True
    return False


def pull_context(number, repo, api):
    owner, name = repo.split("/")
    query = CONTEXT.replace("NUMBER", str(int(number)))
    result = api("POST", "graphql", [("query", query), ("owner", owner), ("name", name)])
    if result.get("errors"):
        raise ValueError("could not verify the current PR and its review threads")
    return result["data"]["repository"]["pullRequest"]


def checked(number, repo, api, expected_head, merged):
    comments, outcomes, ignored = record(number, repo, api)
    if reason := refusal(number, outcomes, ignored):
        return reason
    if ignored:
        return f"PR #{number} has malformed review evidence. {NEXT_STEP}"
    last = outcomes[-1]
    if not full_id(last["head"]):
        return f"PR #{number}'s review lacks a full commit ID."
    pr = pull_context(number, repo, api)
    if pr["state"] != "OPEN" or pr["isDraft"] is not False or pr["baseRefName"] != "main":
        return f"PR #{number} must be open and ready against main."
    head, base = pr["headRefOid"], pr["baseRefOid"]
    if not full_id(head) or not full_id(base) or (expected_head is not None and head != expected_head):
        return f"PR #{number} no longer has the expected head or base."
    threads = pr["reviewThreads"]
    if len(threads["nodes"]) != threads["totalCount"] or any(t["isResolved"] is not True for t in threads["nodes"]):
        return f"PR #{number} has unresolved or unread review threads."
    if rerolled(outcomes[:-1], last, head):
        return f"PR #{number}: {REROLLED}"
    if last["source"] == "interim":
        if reason := reviewer_refusal(api, repo, number, outcomes[:-1], last, head, base):
            return reason
    elif any(not requested_on_base(comments, instant(e["createdAt"]), instant(last["when"])) for e in pr["timelineItems"]["nodes"]):
        return f"PR #{number}'s base changed. Request a fresh review on the current base."
    if not same_change(api, repo, last["head"], head, base, merged):
        return f"PR #{number}'s review does not cover {head[:10]}. Request a fresh review."
    return None


def pr_refusal(number, repo=REPO, api=github, *, expected_head=None, merged=merged_tree):
    try:
        return checked(number, repo, api, expected_head, merged)
    except READ_ERRORS as error:
        return f"PR #{number}: could not verify review evidence ({type(error).__name__})."


def main():
    reason = pr_refusal(int(sys.argv[1]))
    if reason:
        print(reason, file=sys.stderr)
    return 1 if reason else 0


if __name__ == "__main__":
    sys.exit(main())
