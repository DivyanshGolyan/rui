import re

from conflict_alert import pages
from pr_data import instant
from review_evidence import WITHOUT_PART, interim_review

CODE_SPAN = re.compile(r"`([^`\n]+)`")
FILE_PATH = re.compile(r"(?:[\w.-]+/)*[\w.-]+\.(?:zig|zon|py|md|json|yml|sh|ts|mjs|go|c|sql|tla|cfg|txt)")


def posted_findings(outcomes):
    for review in outcomes:
        if review.source != "interim" or not review.findings:
            continue
        reviewed = review.body.partition(f"\n{WITHOUT_PART}\n")[0]
        named = (word.partition(":")[0] for span in CODE_SPAN.findall(reviewed)
                 for word in re.split(r"[\s,;]+", span))
        for path in dict.fromkeys(filter(FILE_PATH.fullmatch, named)):
            if not review.url:
                raise ValueError("Missing posted review URL")
            yield {"path": path, "original_commit_id": review.head,
                   "html_url": review.url, "created_at": review.when}


def repeat_findings(comments):
    first_by_path = {}
    pairs = {}
    for comment in comments:
        if comment.get("in_reply_to_id") or not comment.get("original_commit_id"):
            continue
        path = comment["path"]
        first = first_by_path.setdefault(path, comment)
        if path not in pairs and first["original_commit_id"] != comment["original_commit_id"]:
            pairs[path] = {"path": path, "first": first["html_url"], "second": comment["html_url"]}
    return list(pairs.values())


def repeated_findings(api, repo, number, outcomes=None):
    inline = pages(api, f"repos/{repo}/pulls/{number}/comments?sort=created&direction=asc")
    if outcomes is None:
        comments = pages(api, f"repos/{repo}/issues/{number}/comments?")
        outcomes = (review for row in comments if (review := interim_review(row, number)))
    return repeat_findings(sorted([*inline, *posted_findings(outcomes)], key=lambda finding: instant(finding["created_at"])))
