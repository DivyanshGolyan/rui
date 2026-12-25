#!/usr/bin/env python3
"""Review PR N with GPT-6.3 Astra, print the result, then archive the chat and every chat it started.

Also runs on another machine: `ssh BOX 'cd CHECKOUT && python3 - N' < tests/ci/astra_review.py`.
"""
import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

MODEL = "gpt-6.3-astra"
WAIT_SECONDS = 30 * 60


def to_archive(sessions, root):
    found = [root]
    for creator in found:
        found += [row["reference"] for row in sessions
                  if row["creator"] == creator and row["reference"] not in found]
    active = {row["reference"] for row in sessions if row["archive_state"] == "active"}
    return [reference for reference in reversed(found) if reference in active]


def command(argv, *, input="", cwd=None):
    return subprocess.run(argv, input=input, cwd=cwd, stdout=subprocess.PIPE, encoding="utf-8", check=True).stdout


def list_sessions(rui, run):
    listing = json.loads(run([rui, "session", "list", "--all", "--include-archived"]))
    if listing["next"] is not None:
        raise RuntimeError("`rui session list` returned only one page")
    return listing["sessions"]


def archive(rui, session, run):
    for reference in to_archive(list_sessions(rui, run), session):
        run([rui, "session", "archive", "--session", reference])


def review(number, rui, run, out):
    checkout = Path(run(["git", "rev-parse", "--show-toplevel"]).strip())
    run(["git", "fetch", "-q", "origin", f"pull/{number}/head", "main"])
    head = run(["git", "ls-remote", "origin", f"refs/pull/{number}/head"]).split()[0]
    tree = checkout.parent / f"review-{number}-{head[:9]}"
    if tree.exists():
        raise RuntimeError(f"{tree} already exists: another review of this head is running or left it behind")
    run(["git", "worktree", "add", "-q", "--detach", str(tree), head])
    receipt = json.loads(run([rui, "session", "start", "--model", MODEL, "--label", f"Review PR #{number}"],
                             input=f"Review PR #{number}. Follow .claude/agents/pr-reviewer.md.", cwd=tree))
    session, key = receipt["context"]["session"], receipt["context"]["key"]
    try:
        run([rui, "request", "wait", key, "--timeout-seconds", str(WAIT_SECONDS)])
        out.write(run([rui, "request", "read-result", key]))
        out.write("\n")
        out.flush()
    except (subprocess.CalledProcessError, KeyboardInterrupt) as error:
        raise RuntimeError(f"The result was not read, so {session} stays active and {tree} stays in place. "
                           f"Request key {key}: {error}") from error
    archive(rui, session, run)
    run(["git", "worktree", "remove", "--force", str(tree)])
    print(session, file=out)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("pr", type=int)
    number = parser.parse_args(argv).pr
    rui = shutil.which("rui") or str(Path.home() / ".local/bin/rui")
    try:
        review(number, rui, command, sys.stdout)
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, RuntimeError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
