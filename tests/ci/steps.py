#!/usr/bin/env python3
"""Run a job's named steps and record each one that fails, for a promotion to replay.

Each argument is NAME=COMMAND. Every step runs, in order, under `bash -euc`,
even after an earlier one fails, and the job fails when any step did. A step
that writes results gets a fresh, not yet created `$STEP_OUTPUT`: NAME under
--output-root, which this creates. Under GitHub Actions each failed step's name and command are
appended to the job's failure record, unexpanded, so promotion.py replays the
same command in another commit's tree with that tree's environment. The
command list in the workflow is the only copy of each command.
"""
import argparse
from collections import deque
import json
import os
import re
from pathlib import Path
import subprocess
import sys


def record_path():
    temp = os.environ.get("RUNNER_TEMP")
    return Path(temp) / "rui-failed-steps.jsonl" if temp else None


EXCERPT_LINES = 30
EXCERPT_WIDTH = 300
FAILURE_MARK = re.compile(r"^(?:error: |FAIL\b|Traceback \(|thread \d+ panic|[\w.]*(?:Error|Exception): |.*\bfailed: exit=)")
FAILURE_MARKS = 10


def excerpt_of(output):
    lines = output.splitlines()
    tail = lines[-EXCERPT_LINES:]
    marks = list(dict.fromkeys(line for line in lines[:len(lines) - len(tail)] if FAILURE_MARK.match(line)))
    marks = marks[:FAILURE_MARKS]
    return [line[:EXCERPT_WIDTH] for line in (*marks, *(["..."] if marks else []), *tail)]


def record_failure(name, argv, output=""):
    if path := record_path():
        entry = dict(name=name, argv=argv)
        if excerpt := excerpt_of(output):
            entry["excerpt"] = excerpt
        with open(path, "a") as record:
            print(json.dumps(entry), file=record)


def failures(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def group_line(name, command):
    return f"::group::{name}: {command}"


END_GROUP = "::endgroup::"


def failed_line(name, code):
    return f"::error::{name} failed (exit {code})"


# GitHub Actions: a job log shows the workflow command `::group::x` as `##[group]x`.
def logged(line):
    return re.sub(r"^::(\w+)::", r"##[\1]", line)


def parse(step):
    name, separator, command = step.partition("=")
    if not (separator and name and command.strip()) or "/" in name:
        raise argparse.ArgumentTypeError(f"expected NAME=COMMAND, got {step!r}")
    return name, command


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-root", type=Path, help="parent of each step's $STEP_OUTPUT")
    parser.add_argument("steps", nargs="+", type=parse, metavar="NAME=COMMAND")
    args = parser.parse_args()
    if len({name for name, _ in args.steps}) != len(args.steps):
        parser.error("step names must be unique")
    if args.output_root:
        args.output_root.mkdir(parents=True, exist_ok=True)
    failed = []
    for name, command in args.steps:
        argv = ["bash", "-euc", command]
        env = dict(os.environ)
        if args.output_root:
            env["STEP_OUTPUT"] = str(args.output_root / name)
        print(group_line(name, command), flush=True)
        tail = deque(maxlen=EXCERPT_LINES)
        process = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                   errors="replace")
        for line in process.stdout:
            print(line, end="", flush=True)
            tail.append(line)
        code = process.wait()
        print(END_GROUP, flush=True)
        if code:
            print(failed_line(name, code), flush=True)
            failed.append(name)
            record_failure(name, argv, "".join(tail))
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as output:
            for name, _ in args.steps:
                print(f"- {name}: {'failed' if name in failed else 'passed'}", file=output)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
