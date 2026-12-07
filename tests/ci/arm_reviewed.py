#!/usr/bin/env python3
"""Arm squash auto-merge on each open PR into main whose latest review is clean.

`open_pr.py review` arms a PR when its clean verdict lands, but only a PR based on main may carry
auto-merge, so a stacked PR reviewed clean waits until GitHub retargets it to main as its parent
merges. That merge is a push to main, which runs this. Only the owner's PRs are armed: agents push
as the owner, and nothing here may merge someone else's. Drafts are left alone (GitHub refuses
auto-merge on a draft), as is any PR already armed.

A retargeted PR merges as it is only when it contains its parent's final head (docs/agents/landing.md,
Concurrent PRs): squash merging gives the parent new commits on main, so a child missing the parent's
last fix merges cleanly yet brings back what that fix removed. Its parents are the merged PRs that
share its commits, so each one's final head must be in the PR's history before it is armed.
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


def missing_parents(api, pr):
    """The merged PRs that share `pr`'s commits but whose final head `pr` lacks."""
    number, head = pr["number"], pr["head"]["sha"]
    parents = {}
    for commit in pages(api, f"repos/{REPO}/pulls/{number}/commits?"):
        for other in api("GET", f"repos/{REPO}/commits/{commit['sha']}/pulls"):
            if other["number"] != number and other.get("merged_at"):
                parents[other["number"]] = other["head"]["sha"]
    return [parent for parent, final in sorted(parents.items())
            if api("GET", f"repos/{REPO}/compare/{final}...{head}")["status"] not in ("ahead", "identical")]


def main():
    prs = {pr["number"]: pr for pr in pages(github, f"repos/{REPO}/pulls?state=open&base=main")}
    for number in to_arm(prs.values(), pr_refusal):
        if missing := missing_parents(github, prs[number]):
            print(f"Left PR #{number} unarmed: it lacks the final head of merged parent "
                  f"{', '.join(f'#{parent}' for parent in missing)}; merge that head into it first.")
            continue
        arm_auto_merge(REPO, number)
        print(f"Armed auto-merge on PR #{number}: its latest review is clean.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
