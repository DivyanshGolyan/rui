#!/usr/bin/env python3
import sys

from conflict_alert import github, pages
from merge_review import pr_refusal
from open_pr import arm_auto_merge
from pr_timeline import REPO

OWNER = REPO.split("/")[0]


def to_arm(prs, refusal):
    return [pr["number"] for pr in prs
            if pr["base"]["ref"] == "main" and not pr["draft"] and pr["auto_merge"] is None
            and pr["user"]["login"] == OWNER and refusal(pr["number"]) is None]


def missing_parents(api, pr):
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
