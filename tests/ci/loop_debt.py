#!/usr/bin/env python3
import subprocess
import sys
from pathlib import Path

import trusted_main

ROOT = Path(__file__).resolve().parents[2]
SOURCES = "src"
RULE = "src/store/rsql.zig"
MARKS = {
    "loop_debt": {".loop_debt = true": 1},
    "plan_debt": {".plan_debt = .mysql": 1, ".plan_debt = .sqlite": 1, ".plan_debt = .both": 2},
}
MESSAGE = ("per-call loop debt (.loop_debt and .plan_debt marks) grows from {trusted} on trusted main to {current}; "
           "a statement the per-call loop runs reads or writes one table by key or by one index range")


def marks(text, fields=tuple(MARKS)):
    weights = [(mark, weight) for field in fields for mark, weight in MARKS[field].items()]
    return sum(weight for line in text.splitlines() for mark, weight in weights if mark in line)


def current_marks(fields, root=ROOT):
    return sum(marks(path.read_text(), fields) for path in (root / SOURCES).rglob("*.zig"))


def trusted_marks(root, base, fields):
    patterns = [arg for field in fields for mark in MARKS[field] for arg in ("-e", mark)]
    if not patterns:
        return 0
    try:
        found = trusted_main.git(root, "grep", "-h", "-F", *patterns, base, "--", SOURCES).decode()
    except subprocess.CalledProcessError as failure:
        if failure.returncode == 1:
            return 0
        raise
    return marks(found, fields)


def growth(trusted, current):
    return [MESSAGE.format(trusted=trusted, current=current)] if current > trusted else []


def debt_growth(root=ROOT):
    base = trusted_main.merge_base(root)
    rule = trusted_main.text(root, base, RULE)
    if rule is None:
        raise trusted_main.missing(base, RULE)
    fields = tuple(field for field in MARKS if field in rule)
    return growth(trusted_marks(root, base, fields), current_marks(fields, root))


def main():
    found = debt_growth()
    if found:
        print("\n".join(found), file=sys.stderr)
    return int(bool(found))


if __name__ == "__main__":
    sys.exit(main())
