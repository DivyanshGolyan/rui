#!/usr/bin/env python3
import sys

from conflict_alert import github, pages
from pr_timeline import REPO, review_outcomes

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
    if not last["clean"]:
        return f"PR #{number}'s latest review ({last['source']}, {last['when']}) has unresolved findings.{note} {NEXT_STEP}"
    return None


def pr_outcomes(number, repo=REPO, api=github):
    comments = list(pages(api, f"repos/{repo}/issues/{number}/comments?"))
    reviews = list(pages(api, f"repos/{repo}/pulls/{number}/reviews?"))
    ignored = []
    return review_outcomes(comments, reviews, number, warn=ignored.append), ignored


def pr_refusal(number, repo=REPO, api=github):
    outcomes, ignored = pr_outcomes(number, repo, api)
    return refusal(number, outcomes, ignored)


def main():
    reason = pr_refusal(int(sys.argv[1]))
    if reason:
        print(reason, file=sys.stderr)
    return 1 if reason else 0


if __name__ == "__main__":
    sys.exit(main())
