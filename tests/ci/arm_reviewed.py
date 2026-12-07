#!/usr/bin/env python3
"""Arm squash auto-merge on each open PR into main whose latest review is clean.

`open_pr.py review` arms a PR when its clean verdict lands, but only a PR based on main may carry
auto-merge, so a stacked PR reviewed clean waits until GitHub retargets it to main as its parent
merges. That merge is a push to main, which runs this. Only the owner's PRs are armed: agents push
as the owner, and nothing here may merge someone else's. Drafts are left alone (GitHub refuses
auto-merge on a draft), as is any PR already armed.
"""
import sys

from conflict_alert import github, pages
from merge_review import pr_refusal
from open_pr import arm_auto_merge
from pr_timeline import REPO

OWNER = REPO.split("/")[0]


def to_arm(prs, refusal):
    """The numbers of `prs` (GitHub's open-PR rows) that are ready, unarmed, the owner's, and reviewed clean."""
    return [pr["number"] for pr in prs
            if pr["base"]["ref"] == "main" and not pr["draft"] and pr["auto_merge"] is None
            and pr["user"]["login"] == OWNER and refusal(pr["number"]) is None]


def main():
    for number in to_arm(pages(github, f"repos/{REPO}/pulls?state=open&base=main"), pr_refusal):
        arm_auto_merge(REPO, number)
        print(f"Armed auto-merge on PR #{number}: its latest review is clean.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
