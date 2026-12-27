#!/usr/bin/env python3
"""Check PR shape and screen evidence for terminal UI changes."""
import argparse
from functools import cache
import io
import os
import re
import subprocess
import sys
import tarfile

from conflict_alert import github, pages
from screens_comment import shown as shown_screens


def summary_sketch(body):
    summary, content = False, False
    fence = None
    for line in body.splitlines():
        if fence is not None:
            if re.fullmatch(r" {0,3}" + re.escape(fence[0]) + r"{%d,}[ \t]*" % len(fence), line):
                if summary and content:
                    return True
                fence = None
            elif line.strip():
                content = True
            continue
        if opened := re.match(r"^ {0,3}(`{3,}|~{3,})", line):
            fence, content = opened[1], False
        elif heading := re.fullmatch(r" {0,3}(#{1,2})[ \t]+(.+?)[ \t]*", line):
            summary = heading[1] == "##" and heading[2] == "Summary"
    return False


def ui_paths(graph):
    return graph.closure(graph.production, ["src/Overview.zig"]) - graph.host - graph.tests


@cache
def revision_ui_paths(revision):
    from select_tests import SELECTOR, Graph

    archive = subprocess.check_output(["git", "archive", revision, "src", "tests"])
    with tarfile.open(fileobj=io.BytesIO(archive)) as tree:
        sources = {entry.name: tree.extractfile(entry).read() for entry in tree if entry.isfile()
                   and entry.name.startswith(("src/", "tests/integration/", SELECTOR))}
    return ui_paths(Graph(sources, lambda name: sources[name].decode()))


def visible_lines(body):
    lines, fence, comment = [], None, False
    for line in body.splitlines():
        if fence:
            if re.fullmatch(r" {0,3}" + re.escape(fence[0]) + r"{%d,}[ \t]*" % len(fence), line):
                fence = None
            continue
        visible, pos = "", 0
        while pos < len(line):
            if comment:
                close = line.find("-->", pos)
                if close < 0:
                    break
                comment, pos = False, close + 3
            elif len(visible) <= 3 and visible == " " * len(visible) and (
                    opened := re.match(r"(`{3,}|~{3,})", line[pos:])):
                fence = opened[1]
                break
            elif line.startswith("<!--", pos):
                comment, pos = True, pos + 4
            else:
                visible += line[pos]
                pos += 1
        if not fence:
            lines.append(visible)
    return lines


def screen_evidence(body):
    lines = visible_lines(body)
    visible = "\n".join(lines)
    if re.search(r"^No screen change:[ \t]*\S[^\n]*$", visible, re.M):
        return True
    return any(line.lstrip().startswith(("![", "<img", "<video"))
               and "https://github.com/user-attachments/" in line for line in lines)


GOAL_LINE = re.compile(r"^(?:Goal:|Fixes(?=[ \t]))")


def goal_lines(body):
    return [line[match.end():] for line in visible_lines(body or "") if (match := GOAL_LINE.match(line))]


def goal_present(body):
    issue = re.compile(r"(?<![\w/])(?:#[0-9]+|https://github\.com/[^/\s]+/[^/\s]+/issues/[0-9]+)(?![\w/])")
    if any(re.match(r"^No issue:[ \t]*\S", line) for line in visible_lines(body)):
        return True
    for text in goal_lines(body):
        for match in issue.finditer(text):
            explanation = text[:match.start()] + " " + text[match.end():]
            if len(re.findall(r"\b[^\W_]+\b", explanation)) >= 3:
                return True
    return False


# GitHub: a PR or issue closes on merge when a closing keyword, an optional colon and whitespace precede a reference.
CLOSING = re.compile(
    r"(?<!\w)(?P<keyword>close[sd]?|fix(?:e[sd])?|resolve[sd]?)(?P<colon>:?)\s+"
    r"(?P<ref>[\w.-]+/[\w.-]+#[0-9]+|#[0-9]+|https?://github\.com/[^/\s]+/[^/\s]+/(?:issues|pull)/[0-9]+)(?![\w/])",
    re.IGNORECASE)


def closing_reference(body) -> str | None:
    text = "\n".join(visible_lines(body or ""))
    for match in CLOSING.finditer(text):
        line_start = text.rfind("\n", 0, match.start()) + 1
        leads_goal = (match.start() == line_start and match["keyword"] == "Fixes" and not match["colon"]
                      and GOAL_LINE.match(text[line_start:]))
        if not leads_goal:
            return match[0]
    return None


BODY_EDIT_RECOVERY = (
    "Body edits don't retry drafts. On a ready PR, wait for the latest run to finish. "
    "A body edit retries failed jobs only if admission failed, alone or with plan. "
    "Every other job must have succeeded, been skipped, or been neutral. "
    "If no retry starts, rerun failed jobs manually or push a fix.")


def closing_refusal(body) -> str | None:
    if (found := closing_reference(body)) is None:
        return None
    return (f"'{' '.join(found.split())}' is a closing reference: GitHub would close that issue or PR on merge. "
            "Reword it without the closing word (for example \"#2723's job failed before this change\"), "
            "or move the issue into a 'Fixes #N <how this change finishes the issue>' goal line. "
            + BODY_EDIT_RECOVERY)


STATEMENT_TABLE = "src/store/rsql_table.zig"
STATEMENT_TABLE_BRANCH = "statement-table/main"


def refusal(changed_paths, body, *, base=None, head_ref=None) -> str | None:
    if STATEMENT_TABLE in changed_paths and head_ref != STATEMENT_TABLE_BRANCH:
        return (f"Only statement-table.yml regenerates {STATEMENT_TABLE} (docs/contracts/store.md); a PR edit "
                "conflicts with every regeneration. Run `git checkout origin/main -- "
                f"{STATEMENT_TABLE}` after merging main, commit and push.")
    if not goal_present(body):
        return ("Add a visible line 'Fixes #123 <how this change finishes the issue>' or "
                "'Goal: #123 <how this change serves the issue>' (or use its full GitHub issue URL), "
                "with at least three explanation words, "
                f"or 'No issue: <reason>' to the PR body. {BODY_EDIT_RECOVERY}")
    if reason := closing_refusal(body):
        return reason
    if any(path.startswith("src/") for path in changed_paths) and not summary_sketch(body):
        return ("PRs changing src/ need a nonempty fenced sketch in ## Summary "
                "(CODING_STANDARDS.md#shape-before-code). "
                f"Add a fenced sketch under ## Summary in the PR body. {BODY_EDIT_RECOVERY}")
    return None


FRAMES = ".claude/skills/verify-rui/scripts/frames.json"


def screens_required(changed_paths, *, base=None, graph=None) -> bool:
    paths = set(changed_paths)
    if FRAMES in paths:
        return True
    if not any(path.startswith("src/") for path in paths):
        return False
    if graph is None:
        from select_tests import tree_graph
        graph = tree_graph()
    if paths & ui_paths(graph):
        return True
    return base is not None and bool(paths & revision_ui_paths(base))


SCREENS_LINE = re.compile(r"^Screens:[ \t]*(\S[^\n]*)$", re.M)


def named_screens(body) -> list[str]:
    found = SCREENS_LINE.search("\n".join(visible_lines(body or "")))
    return [name.strip(" `") for name in found[1].split(",") if name.strip(" `")] if found else []


def naming_refusal(body) -> str | None:
    if named_screens(body) or screen_evidence(body):
        return None
    return ("UI PRs name the frames states CI captures in a line 'Screens: state-a, state-b' (states from "
            ".claude/skills/verify-rui/features/), or say 'No screen change: <reason>'. "
            + BODY_EDIT_RECOVERY)


def screen_refusal(body) -> str | None:
    if not screen_evidence(body):
        return ("UI PRs need a visible user-attachments image/video line or a line 'No screen change: <reason>'. "
                "The Screens workflow captures the states the 'Screens:' line names on every push and reruns admission; "
                "check its run if no screens comment appeared for this head.")
    return None


def ready_refusal(changed_paths, body, *, base=None, needs=None, **_) -> str | None:
    if reason := refusal(changed_paths, body, base=base):
        return reason
    if (needs or screens_required)(changed_paths, base=base):
        return naming_refusal(body)
    return None


def live_body(env_body) -> str:
    body = env_body
    repo, number = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("PR_NUMBER")
    if repo and number:
        try:
            result = github("GET", f"repos/{repo}/pulls/{number}")
            current = result["body"]
            if current is not None and not isinstance(current, str):
                raise ValueError("invalid PR body")
            body = current or ""
            print("Judging current PR body from GitHub.")
        except (OSError, subprocess.CalledProcessError, KeyError, TypeError, ValueError) as error:
            print(f"Could not read current PR body from GitHub ({error}); judging event payload body.")
    return body


def screens_unchanged(compare) -> bool:
    files = compare.get("files")
    # GitHub: compare lists at most 300 files.
    if compare.get("status") != "ahead" or not isinstance(files, list) or len(files) >= 300:
        return False
    paths = {name for entry in files for name in (entry.get("filename"), entry.get("previous_filename")) if name}
    return not any(path.startswith("src/") or path == FRAMES for path in paths)


def sticky_screen_evidence(repo=None, number=None) -> bool:
    repo, number = repo or os.environ.get("GITHUB_REPOSITORY"), number or os.environ.get("PR_NUMBER")
    if not repo or not number:
        return False
    try:
        head = github("GET", f"repos/{repo}/pulls/{number}")["head"]["sha"]
        if not isinstance(head, str) or not head:
            return False
        for comment in pages(github, f"repos/{repo}/issues/{number}/comments?"):
            body = comment.get("body")
            if (comment.get("user", {}).get("login") == "github-actions[bot]"
                    and isinstance(body, str)
                    and (shown := shown_screens(body))
                    and any(re.search(r"!\[[^\]\n]*\]\(https?://[^\s)]+\)", line)
                            for line in visible_lines(body))
                    and (shown[1] == head
                         or screens_unchanged(github("GET", f"repos/{repo}/compare/{shown[1]}...{head}")))):
                return True
    except (OSError, subprocess.CalledProcessError, KeyError, TypeError, ValueError, AttributeError) as error:
        print(f"Could not read screen comments from GitHub ({error}).")
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", nargs="?", default=os.environ.get("BASE"))
    parser.add_argument("--screens", action="store_true")
    parser.add_argument("--screens-named", action="store_true", help="a UI PR names the states CI captures")
    parser.add_argument("--screens-required", choices=("true", "false"),
                        help="screen scope already determined for this exact candidate and base")
    args = parser.parse_args()
    body = live_body(os.environ.get("PR_BODY", ""))
    if args.screens_named:
        reason = naming_refusal(body)
    elif args.screens:
        reason = screen_refusal(body)
        if reason and sticky_screen_evidence():
            reason = None
    else:
        if not args.base:
            parser.error("provide BASE as an argument or environment variable")
        from select_tests import changed_paths

        paths, base = changed_paths(args.base, "HEAD")
        required = (args.screens_required == "true" if args.screens_required is not None
                    else screens_required(paths, base=base))
        if output := os.environ.get("GITHUB_OUTPUT"):
            with open(output, "a", encoding="utf-8") as f:
                print(f"screens_required={str(required).lower()}", file=f)
        reason = refusal(paths, body, base=base, head_ref=os.environ.get("GITHUB_HEAD_REF"))
    if reason:
        print("::error::" + reason.replace("%", "%25").replace("\n", "%0A"), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
