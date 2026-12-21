#!/usr/bin/env python3
import re
import subprocess
import sys

from conflict_alert import COMMIT, github, pages
from pr_timeline import CODEX, MAINTAINERS, REPO, SUMMARY, code_review_time, instant, marker_state, review_outcomes

CONTEXT = """
query($owner:String!, $name:String!) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:NUMBER) {
      state isDraft headRefOid baseRefName baseRefOid
      reviewThreads(first:100) { totalCount nodes { isResolved } }
      timelineItems(last:1, itemTypes:[BASE_REF_CHANGED_EVENT, BASE_REF_FORCE_PUSHED_EVENT]) {
        nodes { ... on BaseRefChangedEvent { createdAt } ... on BaseRefForcePushedEvent { createdAt } }
      }
    }
  }
}
"""
LIMIT = "You have reached your Codex usage limits for code reviews."
READ_ERRORS = (subprocess.CalledProcessError, OSError, KeyError, TypeError, ValueError, AttributeError)
NEXT_STEP = ("Codex is the review. When it answers with a usage-limit error, run the pr-reviewer agent once "
             "(.claude/agents/pr-reviewer.md) and post its verdict with `python3 tests/ci/open_pr.py review`; "
             "after fixing findings, post `open_pr.py review --fixed`. docs/agents/landing.md#review-evidence")


def verdicts(outcomes):
    return [outcome for outcome in outcomes if outcome["source"] != "receipt"]


def refusal(number, outcomes, ignored=()):
    outcomes = verdicts(outcomes)
    note = "".join(f" Ignored a malformed marker: {message}" for message in ignored)
    if not outcomes:
        return f"PR #{number} has no completed review.{note} {NEXT_STEP}"
    last = outcomes[-1]
    if len(outcomes) > 1 and instant(outcomes[-2]["when"]) == instant(last["when"]):
        return f"PR #{number} has simultaneous review outcomes. Request a fresh review."
    if not last["clean"]:
        return f"PR #{number}'s latest review ({last['source']}, {last['when']}) has unresolved findings.{note} {NEXT_STEP}"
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


def same_change(api, repo, reviewed, head, base):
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

    return endpoints(reviewed) == endpoints(head)


def usage_failure_time(comments, prior, api, repo, head, fixed, posted=None):
    interim = [o for o in prior if o["source"] == "interim"]
    if not full_id(head):
        return None
    if fixed:
        if len(interim) != 1 or prior[-1] != interim[0]:
            return None
        first = interim[0]
        if first["clean"] or first.get("fixed") or not full_id(first["head"]) or not ancestor(api, repo, first["head"], head):
            return None
        head, posted = first["head"], first["when"]
    elif interim:
        return None
    notices, failed = [], []
    for comment in comments:
        if comment["user"]["login"] != CODEX:
            continue
        if (comment.get("body") or "").startswith(LIMIT):
            notices.append(instant(comment["created_at"]))
        state = marker_state(SUMMARY, comment, ("code_review",), ("status", "commit_sha"))
        if state and state["status"] == "failed" and state["commit_sha"] == head:
            failed.append(instant(code_review_time(comment)))
    if len(failed) == 1 and any(failed[0] <= when and (posted is None or when < instant(posted)) for when in notices):
        return failed[0]
    return None


def interim_refusal(number, repo, api, head, fixed):
    comments, outcomes, ignored = record(number, repo, api)
    if ignored or usage_failure_time(comments, outcomes, api, repo, head, fixed) is None:
        return f"PR #{number} needs a verified Codex usage limit for one interim review and any correction."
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


def checked(number, repo, api, expected_head):
    comments, outcomes, ignored = record(number, repo, api)
    if reason := refusal(number, outcomes, ignored):
        return reason
    if ignored:
        return f"PR #{number} has malformed review evidence. {NEXT_STEP}"
    last = outcomes[-1]
    if not full_id(last["head"]):
        return f"PR #{number}'s review lacks a full commit ID."
    answered = instant(last["when"])
    if last["source"] == "interim":
        answered = usage_failure_time(comments, outcomes[:-1], api, repo, last["head"], last.get("fixed"), last["when"])
        if answered is None:
            return f"PR #{number} needs a verified Codex usage-limit response and its interim review."
    owner, name = repo.split("/")
    query = CONTEXT.replace("NUMBER", str(int(number)))
    result = api("POST", "graphql", [("query", query), ("owner", owner), ("name", name)])
    if result.get("errors"):
        raise ValueError("could not verify the current PR and its review threads")
    pr = result["data"]["repository"]["pullRequest"]
    if pr["state"] != "OPEN" or pr["isDraft"] is not False or pr["baseRefName"] != "main":
        return f"PR #{number} must be open and ready against main."
    head, base = pr["headRefOid"], pr["baseRefOid"]
    if not full_id(head) or not full_id(base) or (expected_head is not None and head != expected_head):
        return f"PR #{number} no longer has the expected head or base."
    threads = pr["reviewThreads"]
    if len(threads["nodes"]) != threads["totalCount"] or any(t["isResolved"] is not True for t in threads["nodes"]):
        return f"PR #{number} has unresolved or unread review threads."
    for event in pr["timelineItems"]["nodes"]:
        if not requested_on_base(comments, instant(event["createdAt"]), answered):
            return f"PR #{number}'s base changed. Request a fresh review on the current base."
    if not same_change(api, repo, last["head"], head, base):
        return f"PR #{number}'s review does not cover {head[:10]}. Request a fresh review."
    return None


def pr_refusal(number, repo=REPO, api=github, *, expected_head=None):
    try:
        return checked(number, repo, api, expected_head)
    except READ_ERRORS as error:
        return f"PR #{number}: could not verify review evidence ({type(error).__name__})."


def main():
    reason = pr_refusal(int(sys.argv[1]))
    if reason:
        print(reason, file=sys.stderr)
    return 1 if reason else 0


if __name__ == "__main__":
    sys.exit(main())
