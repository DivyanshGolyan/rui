#!/usr/bin/env python3
"""Inspect review history or report time spent on merged PRs (read-only GitHub REST).

  python3 tests/ci/pr_timeline.py --repeat-findings 1418
  python3 tests/ci/pr_timeline.py --since 2026-11-12 [--pr 1418] [--format json]

--repeat-findings returns JSON for one open or merged PR. Each row links the
first two findings on one path that refer to different commits. Findings are
inline threads and maintainers' posted interim reviews with unresolved findings,
where the paths are those named in inline code. Replies and comments without an
original commit do not count. A shared path is a lead to investigate, never a
review verdict.

Release source: published releases API, ordered by published_at, with REST
compare proving that the release tag contains the merge commit (not merely a
later date). No checkout, fetch, tag, or GitHub mutation is performed.
Every review stage (first review, Codex-clean, rounds) derives from one list
of review outcomes: formal Codex reviews (findings), Codex receipt comments (no
findings), the mutable summary at its Code Review completion time, and a
maintainer's interim-review-state:v1 marker that opens its comment, at its created_at (each interim
review is a new comment; a later edit, even after the merge, does not move it).
A marker anywhere else is a quotation, which leaves out verdicts posted before 2026-12-22.
Rounds count reviews, receipts and interim markers; the summary is only a
fallback for a head without a review or receipt. Codex-clean is the time
of the last outcome before merge when it is clean. This historical timestamp
does not establish review coverage for a merge. See merge_review.py and
docs/agents/landing.md#review-evidence. A malformed summary or
interim marker (bad JSON, a missing field, a bad completion time) is dropped
from that PR's outcomes with a stderr warning naming the PR and comment URL;
the report carries on.
Pushes include branch creation and subsequent pushes through merge, starting
at the last creation before opening; missing creation/fork history is unknown.
Adjacent durations are signed minutes: stages can occur out of the listed order,
and a missing endpoint stays blank rather than bridging to a different stage.

Red-main minutes read the issues that record a red main instead of judging
runs again: main is red while a `main-red` issue scheduled Promote filed
(report_issue.py, one per cause, open until its fix closes it) is open: from
its creation, through its own closed and reopened events in time order, and
still red now while one is open.
Main is red while any such issue is open, so red_main returns the union of
every issue's open spans (overlapping or touching spans merged, still-open
spans ending at the report time); two issues open at once count each minute
once. A closed stretch counts green even when the issue is later reopened, so
this report agrees with those issues' open/closed history by construction.
Intervals split at UTC midnight and today's end at report time. The record starts with the first main-red issue,
#1794 (RED_MAIN_KNOWN_FROM, 2026-11-18T14:53:24Z): a day that starts before it is
unknown, never zero red minutes.
"""
import argparse
from datetime import date, datetime, time, timedelta, timezone
import html
import json
import re
import statistics
import subprocess
import sys
from urllib.parse import quote, urlencode, urlsplit

from conflict_alert import gh, github, pages
from report_issue import LABEL as CI_RED_LABEL

REPO = "DivyanshGolyan/rui"
CODEX = "chatgpt-codex-connector[bot]"
RED_MAIN_KNOWN_FROM = "2026-11-18T14:53:24Z"
RED_MAIN_LABEL = "main-red"
STAGES = ("opened", "codex_requested", "codex_reviewed", "codex_clean", "ready",
          "admission_green", "merged", "released")
SUMMARY = re.compile(r"<!--\s*codex-review-state:v1\s+(.*?)\s*-->", re.S)
INTERIM = re.compile(r"\A<!--\s*interim-review-state:v1\s+(.*?)\s*-->", re.S)
MAINTAINERS = ("OWNER", "MEMBER", "COLLABORATOR")
CODE_SPAN = re.compile(r"`([^`\n]+)`")
FILE_PATH = re.compile(r"(?:[\w.-]+/)*[\w.-]+\.(?:zig|zon|py|md|json|yml|sh|ts|mjs|go|c|sql|tla|cfg|txt)")


def instant(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)


def utc(value):
    return instant(value).isoformat().replace("+00:00", "Z") if value else None


def first(values):
    return min((utc(value) for value in values if value), key=instant, default=None)


def minutes(start, end):
    return round((instant(end) - instant(start)).total_seconds() / 60, 2) if start and end else None


def code_review_time(comment):
    row = next((line for line in comment["body"].splitlines() if "**Code Review**" in line), "")
    match = re.search(r'datetime="([^"]+)"', row)
    if not match:
        raise ValueError("no Code Review completion time")
    return match[1]


def push_count(pr, activity):
    ref = "refs/heads/" + pr["head"]["ref"]
    rows = [row for row in activity if row["ref"] == ref and instant(row["timestamp"]) <= instant(pr["merged_at"])]
    created = [row["timestamp"] for row in rows if row["activity_type"] == "branch_creation"
               and instant(row["timestamp"]) <= instant(pr["created_at"])]
    if not created:
        return None
    start = max(map(instant, created))
    return sum(row["activity_type"] in ("branch_creation", "push", "force_push")
               and instant(row["timestamp"]) >= start for row in rows)


def stages(pr, timeline, comments, reviews, checks, activity, release=None):
    head = pr["head"]["sha"]
    reviewed, clean, rounds = review_stages(review_outcomes(comments, reviews, pr["number"]), pr["merged_at"])
    ready = [row["created_at"] for row in timeline if row["event"] == "ready_for_review"]
    if not ready and not pr["draft"] and not any(row["event"] in ("convert_to_draft", "converted_to_draft") for row in timeline):
        ready = [pr["created_at"]]
    values = [pr["created_at"], first(row["created_at"] for row in comments
              if row["user"]["login"] != CODEX and re.search(r"@codex\s+review\b", row.get("body") or "", re.I)),
              reviewed, clean, first(ready),
              first(row["completed_at"] for row in checks if row["name"] == "admission"
                    and row["head_sha"] == head and row["conclusion"] == "success"
                    and row.get("completed_at")),
              pr["merged_at"], release["published_at"] if release else None]
    result = dict(zip(STAGES, map(utc, values)))
    return {"number": pr["number"], "head": head, "stages": result,
            "minutes": {f"{a}_to_{b}": minutes(result[a], result[b]) for a, b in zip(STAGES, STAGES[1:])},
            "codex_rounds": rounds, "pushes": push_count(pr, activity),
            "release_tag": release["tag_name"] if release else None}


def marker_state(pattern, row, path, fields):
    match = pattern.search(row.get("body") or "")
    if not match:
        return None
    try:
        state = json.loads(html.unescape(match[1]))
        for key in path:
            state = state[key]
        if not isinstance(state, dict):
            raise TypeError("not an object")
        missing = [field for field in fields if field not in state]
    except (ValueError, KeyError, TypeError) as error:
        raise ValueError(f"unparsable state ({error})") from error
    if missing:
        raise ValueError(f"missing {', '.join(missing)}")
    return state


REASONS = "### Reasons"
WITHOUT_PART = "### Without this part"


def answer_reasons(body):
    return body.partition(REASONS)[2].rpartition("\n---\n")[0].strip()


def interim_state(row):
    state = marker_state(INTERIM, row, (), ("commit_sha", "has_unresolved_findings"))
    if state and state.get("answered"):
        if (state["answered"] is not True or state.get("no_race") is not True or state.get("fixed")
                or state["has_unresolved_findings"] is not False or not answer_reasons(row["body"])):
            raise ValueError("an answer needs written reasons and the --no-race statement")
    return state


def warning(message):
    print(f"warning: {message}", file=sys.stderr)


def review_outcomes(comments, reviews, number, warn=warning):
    result = []
    for row in reviews:
        if row["user"]["login"] == CODEX and row.get("submitted_at") and row["state"] != "PENDING":
            result.append({"when": utc(row["submitted_at"]), "head": row["commit_id"], "clean": False, "source": "review"})
    for row in comments:
        body = row.get("body") or ""
        if row["user"]["login"] == CODEX:
            if "<!-- codex-review-receipt:v1 -->" in body:
                match = re.search(r"\*\*Reviewed commit:\*\*\s*`([0-9a-f]+)`", body)
                result.append({"when": utc(row["created_at"]), "head": match[1] if match else None,
                               "clean": True, "source": "receipt"})
        markers = []
        if row["user"]["login"] == CODEX:
            markers.append(("summary", lambda: marker_state(SUMMARY, row, ("code_review",),
                            ("commit_sha", "has_unresolved_findings", "status")), lambda: utc(code_review_time(row))))
        if row.get("author_association") in MAINTAINERS:
            markers.append(("interim", lambda: interim_state(row), lambda: utc(row["created_at"])))
        for source, read, time_of in markers:
            try:
                state = read()
                when = state and time_of()
            except ValueError as error:
                warn(f"PR #{number}: ignoring malformed {source} marker in {row.get('html_url') or 'a comment'}: {error}")
                continue
            if state and state.get("status", "completed") == "completed":
                outcome = {"when": when, "head": state["commit_sha"],
                           "clean": state["has_unresolved_findings"] is False, "source": source}
                if source == "interim":
                    if state.get("answered"):
                        outcome.update(answered=True, clean=False)
                    if state.get("fixed") is True:
                        outcome["fixed"] = True
                    if "base" in state:
                        outcome["base"] = state["base"]
                result.append(outcome)
    return sorted(result, key=lambda outcome: instant(outcome["when"]))


def review_stages(outcomes, merged_at):
    durable = [o["head"] for o in outcomes if o["source"] in ("review", "receipt") and o["head"]]
    rounds = [o for o in outcomes if o["source"] != "summary"
              or not any(o["head"] and o["head"].startswith(commit) for commit in durable)]
    before = [o for o in outcomes if instant(o["when"]) <= instant(merged_at)]
    clean = before[-1]["when"] if before and before[-1]["clean"] else None
    return (rounds[0]["when"] if rounds else None), clean, len(rounds)


def daily(rows, since, until, red):
    result = []
    day = date.fromisoformat(since)
    end = instant(until)
    known_from = instant(RED_MAIN_KNOWN_FROM)
    while day <= end.date():
        start = datetime.combine(day, time(), timezone.utc)
        stop = min(start + timedelta(days=1), end)
        cohort = [row for row in rows if instant(row["stages"]["merged"]).date() == day]
        medians = {}
        for a, b in (("opened", "merged"), ("merged", "released")):
            values = [(instant(row["stages"][b]) - instant(row["stages"][a])).total_seconds() / 60
                      for row in cohort if row["stages"][b]]
            medians[f"median_{a}_to_{b}_minutes"] = round(statistics.median(values), 2) if values else None
        minutes_red = None
        if start >= known_from:
            seconds = sum(max(0, (min(stop, instant(closed)) - max(start, instant(opened))).total_seconds())
                          for opened, closed in red)
            minutes_red = round(seconds / 60, 2)
        result.append({"day": day.isoformat(), "merged": len(cohort), **medians, "red_main_minutes": minutes_red})
        day += timedelta(days=1)
    return result


def activity_page(path):
    response = gh("api", "--include", path)
    headers, body = response.split("\n\n", 1)
    link = next((line for line in headers.splitlines() if line.lower().startswith("link:")), "")
    match = re.search(r'<([^>]+)>; rel="next"', link)
    next_path = None
    if match:
        url = urlsplit(match[1])
        if url.hostname != "api.github.com":
            raise ValueError("Unexpected activity pagination host")
        next_path = url.path.lstrip("/") + "?" + url.query
    return json.loads(body), next_path


def activities(repo, ref, read_page=activity_page):
    # GitHub: the activity endpoint ignores page=N and pages by its `after` cursor.
    path = f"repos/{repo}/activity?" + urlencode({"ref": "refs/heads/" + ref, "per_page": 100})
    seen = set()
    while path:
        if path in seen:
            raise ValueError("Repeated activity cursor")
        seen.add(path)
        batch, path = read_page(path)
        yield from batch


def posted_findings(comments, number):
    for row in comments:
        if row.get("author_association") not in MAINTAINERS:
            continue
        try:
            state = interim_state(row)
        except ValueError as error:
            warning(f"PR #{number}: ignoring malformed interim marker in {row.get('html_url') or 'a comment'}: {error}")
            continue
        if state and state["has_unresolved_findings"] is True:
            reviewed = row["body"].partition(f"\n{WITHOUT_PART}\n")[0]
            named = (word.partition(":")[0] for span in CODE_SPAN.findall(reviewed)
                     for word in re.split(r"[\s,;]+", span))
            for path in dict.fromkeys(filter(FILE_PATH.fullmatch, named)):
                yield {"path": path, "original_commit_id": state["commit_sha"],
                       "html_url": row["html_url"], "created_at": row["created_at"]}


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


def repeated_findings(api, repo, number):
    inline = pages(api, f"repos/{repo}/pulls/{number}/comments?sort=created&direction=asc")
    posted = posted_findings(pages(api, f"repos/{repo}/issues/{number}/comments?"), number)
    return repeat_findings(sorted([*inline, *posted], key=lambda finding: instant(finding["created_at"])))


def merged_prs(api, since, numbers):
    prefix = f"repos/{REPO}"
    if numbers:
        candidates = (api("GET", f"{prefix}/pulls/{number}") for number in dict.fromkeys(numbers))
    else:
        candidates = pages(api, f"{prefix}/pulls?state=closed&sort=updated&direction=desc")
    for pr in candidates:
        if not numbers and pr["updated_at"][:10] < since:
            break
        if pr.get("merged_at") and pr["merged_at"][:10] >= since:
            yield pr


def containing_release(api, pr, releases):
    for release in sorted((r for r in releases if not r["draft"] and r.get("published_at")
                           and instant(r["published_at"]) >= instant(pr["merged_at"])),
                          key=lambda r: instant(r["published_at"])):
        comparison = api("GET", f"repos/{REPO}/compare/{pr['merge_commit_sha']}...{quote(release['tag_name'], safe='')}")
        if comparison["status"] in ("ahead", "identical"):
            return release
    return None


def red_main(api, now):
    spans = []
    for row in pages(api, f"repos/{REPO}/issues?state=all&labels={quote(CI_RED_LABEL)}"):
        if "pull_request" in row or RED_MAIN_LABEL not in {label["name"] for label in row.get("labels") or ()}:
            continue
        opened = utc(row["created_at"])
        events = pages(api, f"repos/{REPO}/issues/{row['number']}/events?")
        for event in sorted((e for e in events if e["event"] in ("closed", "reopened")),
                            key=lambda e: instant(e["created_at"])):
            if event["event"] == "closed" and opened is not None:
                spans.append((instant(opened), instant(event["created_at"])))
                opened = None
            elif event["event"] == "reopened" and opened is None:
                opened = utc(event["created_at"])
        if opened is not None:
            spans.append((instant(opened), instant(now)))
    union = []
    for start, end in sorted(spans):
        if end <= start:
            continue
        if union and start <= union[-1][1]:
            union[-1][1] = max(union[-1][1], end)
        else:
            union.append([start, end])
    return [(utc(start.isoformat()), utc(end.isoformat())) for start, end in union]


def collect(api, since, numbers, read_activity=activities):
    releases = list(pages(api, f"repos/{REPO}/releases?"))
    result = []
    for pr in merged_prs(api, since, numbers):
        prefix = f"repos/{REPO}"
        n, head = pr["number"], pr["head"]
        timeline = list(pages(api, f"{prefix}/issues/{n}/timeline?"))
        comments = list(pages(api, f"{prefix}/issues/{n}/comments?"))
        reviews = list(pages(api, f"{prefix}/pulls/{n}/reviews?"))
        checks = list(pages(api, f"{prefix}/commits/{head['sha']}/check-runs?filter=all&check_name=admission", "check_runs"))
        activity = list(read_activity(head["repo"]["full_name"], head["ref"])) if head.get("repo") else []
        result.append(stages(pr, timeline, comments, reviews, checks, activity, containing_release(api, pr, releases)))
    return sorted(result, key=lambda row: (row["stages"]["merged"], row["number"]))


def table(report):
    print("UTC timestamps; signed adjacent durations in minutes; blank = absent, unknown = unavailable")
    print("Release source: releases API published_at + REST compare merge commit...tag (ahead/identical)")
    print("Rounds = Codex reviews/receipts and interim markers (summary fallback); pushes = branch creation + pushes through merge")
    print("PR | " + " | ".join(STAGES) + " | release_tag | rounds | pushes | adjacent minutes (stage order)")
    for row in report["prs"]:
        print(" | ".join([str(row["number"]), *(row["stages"][stage] or "" for stage in STAGES),
                          row["release_tag"] or "", str(row["codex_rounds"]),
                          str(row["pushes"]) if row["pushes"] is not None else "unknown",
                          "/".join(str(value) if value is not None else "" for value in row["minutes"].values())]))
    print("\nDay | merged | median open->merge min | median merge->release min | red-main min")
    for day in report["days"]:
        print(" | ".join(str(value) if value is not None else ("unknown" if key == "red_main_minutes" else "")
                         for key, value in day.items()))
    print(f"Red-main source: {report['red_main_source']}")


def main(argv=None, api=github):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--since", type=date.fromisoformat, metavar="YYYY-MM-DD")
    mode.add_argument("--repeat-findings", type=int, metavar="PR")
    parser.add_argument("--pr", type=int, action="append", default=[])
    parser.add_argument("--format", choices=("table", "json"))
    args = parser.parse_args(argv)
    try:
        if args.repeat_findings is not None:
            if args.pr or args.format == "table" or args.repeat_findings < 1:
                parser.error("--repeat-findings takes one positive PR number and returns JSON")
            print(json.dumps(repeated_findings(api, REPO, args.repeat_findings), indent=2))
            return 0
        since = args.since.isoformat()
        rows = collect(api, since, args.pr)
        until = datetime.now(timezone.utc).isoformat()
        red = red_main(api, until)
        report = {"since": since, "as_of": utc(until), "release_source": "releases API published_at + REST compare ancestry",
                  "red_main_source": f"open/closed {RED_MAIN_LABEL!r} issues, "
                                     f"recorded from {RED_MAIN_KNOWN_FROM}; earlier days are unknown",
                  "prs": rows, "days": daily(rows, since, until, red)}
    except (subprocess.CalledProcessError, ValueError, KeyError) as error:
        print(f"Cannot build PR timeline: {getattr(error, 'stderr', '') or error}", file=sys.stderr)
        return 1
    if args.format == "json":
        print(json.dumps(report, indent=2))
    else:
        table(report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
