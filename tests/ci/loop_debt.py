#!/usr/bin/env python3
import subprocess
import sys
from pathlib import Path

from caller_errors import git

ROOT = Path(__file__).resolve().parents[2]
SOURCES = "src"
MARK = ".loop_debt = true"
RULE = "src/store/rsql.zig"
MESSAGE = ("statements marked .loop_debt = true grow from {trusted} on trusted main to {current}; "
           "a statement the per-call loop runs reads or writes one table by key or by one index range")


def marks(text):
    return sum(MARK in line for line in text.splitlines())


def current_marks(root=ROOT):
    return sum(marks(path.read_text()) for path in (root / SOURCES).rglob("*.zig"))


def trusted_marks(root, base):
    try:
        found = git(root, "grep", "-c", "-F", MARK, base, "--", SOURCES)
    except subprocess.CalledProcessError as failure:
        if failure.returncode == 1:
            return 0
        raise
    return sum(int(line.rsplit(":", 1)[1]) for line in found.splitlines())


def growth(trusted, current):
    return [MESSAGE.format(trusted=trusted, current=current)] if current > trusted else []


def debt_growth(root=ROOT):
    base = git(root, "merge-base", "HEAD", "origin/main")
    if "loop_debt" not in git(root, "show", f"{base}:{RULE}"):
        return []
    return growth(trusted_marks(root, base), current_marks(root))


def main():
    found = debt_growth()
    if found:
        print("\n".join(found), file=sys.stderr)
    return int(bool(found))


if __name__ == "__main__":
    sys.exit(main())
