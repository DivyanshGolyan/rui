#!/usr/bin/env python3
"""Execute the existing selected DAGs, without caching their acceptance."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time

from select_tests import execution_batches
from build_artifact import RELEASE_EXECUTABLE, compile_options, pr_ci, refuse_stale_table
import quarantine
from report_issue import fixtures
from steps import record_failure

RETRIED = "one automatic retry"
TEST_TIMEOUT = "5m"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("targets", help="JSON array from the selector")
    parser.add_argument("--check-part", choices=("all", "execution", "callers", "both", "units", "processes"), default="all")
    materialization = parser.add_mutually_exclusive_group()
    materialization.add_argument("--ci-artifacts", help="Verified emitted executables from this run's producer")
    materialization.add_argument("--in-place", action="store_true", help="Compile and execute one Linux PR batch together")
    parser.add_argument("--parallel-clock-witnesses", action="store_true",
                        help="Run the two independent real-clock witnesses together when both are selected")
    parser.add_argument("--execution-processes-only", action="store_true",
                        help="Run the process portion of full execution with the other selected targets")
    parser.add_argument("--retry", action="store_true",
                        help="Rerun a failed batch once; the selector allows it only without strict paths")
    parser.add_argument("--quarantine", choices=("off", "admission", "promotion"), default="off",
                        help="Rerun a batch that failed only on listed flakes (quarantine.json); admission "
                             "then passes a second such failure, promotion fails it")
    args = parser.parse_args()
    targets = json.loads(args.targets)
    if args.parallel_clock_witnesses and not args.ci_artifacts:
        parser.error("Concurrent clock witnesses require verified compiled inputs")
    if args.execution_processes_only and args.check_part not in {"execution", "both"}:
        parser.error("The process portion requires the full execution part")
    batches = execution_batches(targets, args.check_part, parallel_clock_witnesses=args.parallel_clock_witnesses,
                                execution_processes_only=args.execution_processes_only)
    if args.in_place:
        if not pr_ci() or args.check_part != "all" or len(batches) != 1:
            parser.error("In-place acceptance requires one whole Linux PR batch")
        refuse_stale_table()
    for index, batch in enumerate(batches):
        returncode, output = execute(batch, args.ci_artifacts, in_place=args.in_place)
        if returncode and args.quarantine != "off" and (flakes := listed(output)):
            note = (f"{' '.join(batch)} failed only on listed flakes ({issues(flakes)}); "
                    "rerunning it once. A listed flake still needs its fix.")
            print(f"::warning::{note}", flush=True)
            summarize(note)
            returncode, output = execute(batch, args.ci_artifacts, in_place=args.in_place)
            if not returncode:
                summarize(f"{' '.join(batch)} passed on its rerun after failing on listed flakes.")
            elif args.quarantine == "admission" and (again := listed(output)):
                note = (f"{' '.join(batch)} failed again only on listed flakes ({issues(again)}). Not blocking PR "
                        "admission; promotion blocks on two consecutive failures.")
                print(f"::warning::{note}", flush=True)
                summarize(note)
                returncode = 0
        elif returncode and args.retry:
            note = (f"{' '.join(batch)} failed (exit {returncode}); {RETRIED}. "
                    "A pass after this retry is a flake to fix, not a clean pass.")
            print(f"::warning::{note}", flush=True)
            summarize(note)
            returncode, _ = execute(batch, args.ci_artifacts, in_place=args.in_place)
            if not returncode:
                summarize(f"{' '.join(batch)} passed on its automatic retry after failing.")
        if returncode:
            record_failure(' '.join(batch), command(batch, in_place=args.in_place), output)
            summarize(f"Executed {' '.join(batch)}: failed (exit {returncode}). "
                      "Inspect the failed step. Retained artifacts are diagnostics, not acceptance.")
            if skipped := [target for later in batches[index + 1:] for target in later if not target.startswith("-")]:
                note = f"Not run after that failure: {', '.join(skipped)}."
                print(note, flush=True)
                summarize(note)
            raise SystemExit(returncode)
    summarize(f"Executed {', '.join(targets)} (partition {args.check_part}): passed. Fresh execution.")


def listed(output):
    return quarantine.listed(output, quarantine.entries(), quarantine.today(), fixtures())


def issues(flakes):
    return ", ".join(f"#{flake['issue']} owned by {flake['owner']}" for flake in flakes)


def summarize(line):
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            print(line, file=summary)


def command(batch, ci_artifacts=None, *, in_place=False):
    artifacts = ["-Dci-artifacts=" + ci_artifacts] if ci_artifacts else []
    if ci_artifacts:
        executable = Path(ci_artifacts) / RELEASE_EXECUTABLE
        if executable.is_file():
            artifacts.append(f"-Drui-under-test={executable}")
    if in_place:
        mode = [*compile_options(batch, pr_mode=True), "-Dci-fresh-tests=true"]
    else:
        mode = ["-Dpr-ci=true"] if pr_ci() else []
    return ["zig", "build", *batch, *mode, *artifacts, "--summary", "all", "--test-timeout", TEST_TIMEOUT]


def execute(batch, ci_artifacts, *, in_place=False):
    print("Executing: " + " ".join(batch), flush=True)
    start = time.monotonic()
    output = []
    with subprocess.Popen(command(batch, ci_artifacts, in_place=in_place), env=dict(os.environ, RUI_UNIT_TEST_TIMEOUT=TEST_TIMEOUT),
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace") as process:
        for line in process.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            output.append(line)
    returncode = process.returncode
    print(f"Completed {' '.join(batch)}: {time.monotonic() - start:.3f}s; exit {returncode}", flush=True)
    return returncode, "".join(output)


if __name__ == "__main__":
    main()
