#!/usr/bin/env python3
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tests" / "ci"))

REPO = "DivyanshGolyan/rui"


def ready_call(payload):
    tool, args = payload.get("tool_name", ""), payload.get("tool_input", {})
    if f"{args.get('owner')}/{args.get('repo')}" != REPO:
        return None
    if tool == "mcp__github__create_pull_request":
        return None, args.get("head"), args.get("body"), args.get("base") or "main"
    if tool == "mcp__github__update_pull_request" and args.get("draft") is False:
        return args.get("pullNumber"), None, args.get("body"), None
    return None


def refusal(call, api, judge=None):
    from pr_shape import ready_refusal
    judge = judge or ready_refusal
    from conflict_alert import pages
    number, head, body, base = call
    if number:
        pr = api("GET", f"repos/{REPO}/pulls/{number}")
        files = list(pages(api, f"repos/{REPO}/pulls/{number}/files?"))
        body = pr["body"] or "" if body is None else body
        base = pr["base"]["ref"]
    else:
        files = api("GET", f"repos/{REPO}/compare/{base}...{head}")["files"]
        body = body or ""
    reason = judge([row["filename"] for row in files], body, base=f"origin/{base}", repo=REPO, number=number)
    return f"Refused: this PR would fail admission on its body. {reason}" if reason else None


def main(stdin=None, api=None):
    call = ready_call(json.load(stdin or sys.stdin))
    if call is None:
        return 0
    if api is None:
        from conflict_alert import github as api
    try:
        reason = refusal(call, api)
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, TypeError) as error:
        print(f"warning: could not judge the PR body ({error}); not blocking.", file=sys.stderr)
        return 0
    if reason:
        print(reason, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
