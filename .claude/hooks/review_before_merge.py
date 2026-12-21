#!/usr/bin/env python3
import json
import re
import shlex
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tests" / "ci"))

REPO = "DivyanshGolyan/rui"
MERGE_TOOLS = ("mcp__github__merge_pull_request", "mcp__github__enable_pr_auto_merge")
VALUE_FLAGS = {"-b", "--body", "-F", "--body-file", "-t", "--subject", "-A", "--author-email"}
SELECTOR = re.compile(r"^(?:https?://\S*/pull/|#)?(\d+)/?$")


def gh_view(command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def selector_number(selector, repo, view=gh_view):
    match = SELECTOR.match(selector or "")
    if match:
        return int(match[1])
    return int(view(["gh", "pr", "view", *([selector] if selector else []), "--repo", repo, "--json", "number", "--jq", ".number"]))


def gh_merges(command):
    merges = []
    for segment in re.split(r"[;&|\n]+", command):
        try:
            words = shlex.split(segment)
        except ValueError:
            words = segment.split()
        for i in range(len(words) - 2):
            if words[i:i + 3] == ["gh", "pr", "merge"]:
                repo, selector, head, skip = REPO, None, None, False
                rest = words[i + 3:]
                for j, word in enumerate(rest):
                    if skip:
                        skip = False
                    elif word in ("-R", "--repo"):
                        repo, skip = rest[j + 1] if j + 1 < len(rest) else repo, True
                    elif word.startswith("--repo="):
                        repo = word.split("=", 1)[1]
                    elif word == "--match-head-commit":
                        head, skip = rest[j + 1] if j + 1 < len(rest) else None, True
                    elif word.startswith("--match-head-commit="):
                        head = word.split("=", 1)[1]
                    elif word in VALUE_FLAGS:
                        skip = True
                    elif not word.startswith("-") and selector is None:
                        selector = word
                if "--disable-auto" not in rest:
                    auto = any(word.partition("=")[0] == "--auto" for word in rest)
                    merges.append((repo, selector, None if auto else head))
        for match in re.finditer(r"repos/([\w.-]+/[\w.-]+)/pulls/(\d+)/merge\b", segment):
            head = next((word[4:] for word in words if word.startswith("sha=")), None)
            merges.append((match[1], match[2], head))
    return merges


def merged_prs(payload, view=gh_view):
    tool, args = payload.get("tool_name", ""), payload.get("tool_input", {})
    if tool in MERGE_TOOLS:
        slug = f"{args.get('owner')}/{args.get('repo')}"
        head = args.get("sha") if tool == "mcp__github__merge_pull_request" else None
        return [(args["pullNumber"], head)] if slug.lower() == REPO.lower() and args.get("pullNumber") else []
    if tool == "Bash":
        return [(selector_number(selector, repo, view), head)
                for repo, selector, head in gh_merges(args.get("command", "")) if repo.lower() == REPO.lower()]
    return []


def judge(payload, pr_refusal, view=gh_view):
    try:
        for number, head in merged_prs(payload, view):
            if not re.fullmatch("[a-f0-9]{40}", head or ""):
                return 2, "Use a one-shot squash with --match-head-commit and the full reviewed SHA."
            if reason := pr_refusal(int(number), head):
                return 2, f"Refused the merge: {reason}"
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        return 2, f"Refused the merge: could not verify the review record ({type(error).__name__})."
    return 0, ""


def main():
    payload = json.load(sys.stdin)
    try:
        from land_reviewed import manual_refusal
    except ImportError:
        def manual_refusal(number, head):
            return "could not load the review check."
    code, message = judge(payload, manual_refusal)
    if message:
        print(message, file=sys.stderr)
    return code


if __name__ == "__main__":
    sys.exit(main())
