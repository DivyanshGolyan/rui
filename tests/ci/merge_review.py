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
LIMIT = "You have reached your Codex usage limits for code reviews."
READ_ERRORS = (subprocess.CalledProcessError, OSError, KeyError, TypeError, ValueError, AttributeError)
NEXT_STEP = ("Codex is the review. When it answers with a usage-limit error, get one stand-in review "
             "from Astra in a fresh Rui Session and post its verdict with `python3 tests/ci/open_pr.py review`; "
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


EDIT_HISTORY = """
query($id: ID!) {
  node(id:$id) { ... on IssueComment {
    userContentEdits(first:100) { totalCount nodes { editor { __typename login } editedAt deletedAt diff } }
  } }
}
"""


def failed_at(comment, head):
    state = marker_state(SUMMARY, comment, ("code_review",), ("status", "commit_sha"))
    if state and state["status"] == "failed" and state["commit_sha"] == head:
        return code_review_time(comment)


def verified_failure(api, comment, head, failed, posted):
    if failed_at(comment, head) == failed and instant(comment.get("updated_at", comment["created_at"])) < posted:
        return True
    result = api("POST", "graphql", [("query", EDIT_HISTORY), ("id", comment["node_id"])])
    if result.get("errors"):
        return False
    history = result["data"]["node"]["userContentEdits"]
    editor = {"__typename": "Bot", "login": CODEX.removesuffix("[bot]")}
    return len(history["nodes"]) == history["totalCount"] and any(
        edit["editor"] == editor and not edit["deletedAt"] and edit["diff"] and instant(edit["editedAt"]) < posted
        and failed_at({"body": edit["diff"]}, head) == failed for edit in history["nodes"])


def limit_proof(api, comments, head, verdict):
    bot = [c for c in comments if c["user"]["login"] == CODEX]
    if verdict is None:
        failures = [(c, time) for c in bot if (time := failed_at(c, head))]
        if len(failures) != 1:
            return None
        summary, time = failures[0]
        posted = None
    else:
        proof = verdict.get("usage_limit")
        if not proof:
            return None
        posted, time = instant(verdict["when"]), proof["failed_at"]
        summary = next((c for c in bot if c["node_id"] == proof["summary"]), None)
        if not summary or not verified_failure(api, summary, head, time, posted):
            return None
    notices = [c for c in bot if (c.get("body") or "").startswith(LIMIT) and instant(time) < instant(c["created_at"])
               and (posted is None or instant(c["created_at"]) < posted)]
    if len(notices) != 1:
        return None
    found = {"summary": summary["node_id"], "failed_at": time, "notice": notices[0]["node_id"]}
    if verdict is None or found == proof:
        return found


def usage_evidence(comments, prior, api, repo, head, fixed, verdict=None):
    interim = [o for o in prior if o["source"] == "interim"]
    if not full_id(head):
        return None
    if fixed:
        if not interim or prior[-1] != interim[-1]:
            return None
        first = interim[-1]
        if first["clean"] or first.get("fixed") or not full_id(first["head"]) or not ancestor(api, repo, first["head"], head):
            return None
        return usage_evidence(comments, prior[:-1], api, repo, first["head"], False, first)
    if interim:
        last = interim[-1]
        if not last["clean"] or not full_id(last["head"]) or not ancestor(api, repo, last["head"], head):
            return None
    proof = limit_proof(api, comments, head, verdict)
    if proof and all(instant(o["when"]) < instant(proof["failed_at"]) for o in prior if o["source"] != "interim"):
        return proof


def interim_evidence(number, repo, api, head, fixed):
    comments, outcomes, ignored = record(number, repo, api)
    if not ignored:
        return usage_evidence(comments, outcomes, api, repo, head, fixed)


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
        proof = usage_evidence(comments, outcomes[:-1], api, repo, last["head"], last.get("fixed"), last)
        if not proof:
            return f"PR #{number} needs a verified Codex usage-limit response and its interim review."
        answered = instant(proof["failed_at"])
    pr = pull_context(number, repo, api)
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
