#!/usr/bin/env python3
"""Execute the existing selected DAGs; the plan alone decides what a PR carries instead."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

from select_tests import execution_batches, execution_groups
from build_artifact import RELEASE_EXECUTABLE, compile_options, pr_ci
import quarantine
from report_issue import COMMAND, fixtures
from steps import record_failure

RETRIED = "one automatic retry"
TEST_TIMEOUT = "5m"
STOP_GRACE_SECONDS = 5
STOPPED = ("::warning::Stopped the rest of this build at its first failed step. "
           "Other steps may also be failing.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("targets", help="JSON array from the selector")
    parser.add_argument("--check-part", choices=("all", "execution", "callers", "both", "units", "processes"), default="all")
    materialization = parser.add_mutually_exclusive_group()
    materialization.add_argument("--ci-artifacts", help="Verified emitted executables from this run's producer")
    materialization.add_argument("--in-place", action="store_true", help="Compile and execute one Linux PR batch together")
    materialization.add_argument("--rui-under-test", help="Verified release executable for the selected native target")
    parser.add_argument("--runtime-plan", type=Path, help="Verified native process plan from this run's producer")
    parser.add_argument("--screen-observer", help="Verified baseline screen observer for the native target")
    parser.add_argument("--parallel-clock-witnesses", action="store_true",
                        help="Run the two independent real-clock witnesses together when both are selected")
    parser.add_argument("--execution-processes-only", action="store_true",
                        help="Run the process portion of full execution with the other selected targets")
    parser.add_argument("--overlap-darwin-execution", action="store_true",
                        help="Overlap independent macOS process fixtures with the shared batch")
    parser.add_argument("--retry", action="store_true",
                        help="Rerun a failed batch once; the selector allows it only without strict paths")
    parser.add_argument("--quarantine", choices=("off", "admission", "promotion"), default="off",
                        help="Rerun a batch that failed only on listed flakes (quarantine.json); admission "
                             "then passes a second such failure, promotion fails it")
    parser.add_argument("--stop-at-first-failure", action="store_true",
                        help="End a batch once a step's process fails; ignored with --retry or any "
                             "quarantine.json entry, which need the whole batch")
    args = parser.parse_args()
    args.stop_at_first_failure = args.stop_at_first_failure and not args.retry and not quarantine.entries()
    if args.stop_at_first_failure:
        signal.signal(signal.SIGTERM, lambda number, _: sys.exit(128 + number))
    targets = json.loads(args.targets)
    if args.runtime_plan and (not args.ci_artifacts or targets != ["check-full"] or
                              args.check_part not in {"callers", "processes"}):
        parser.error("A runtime plan requires an isolated check-full process partition")
    if args.parallel_clock_witnesses and not args.ci_artifacts:
        parser.error("Concurrent clock witnesses require verified compiled inputs")
    if args.execution_processes_only and args.check_part not in {"execution", "both"}:
        parser.error("The process portion requires the full execution part")
    if args.overlap_darwin_execution and (
            args.check_part != "both" or not args.execution_processes_only
            or not args.ci_artifacts or not (Path(args.ci_artifacts) / RELEASE_EXECUTABLE).is_file()):
        parser.error("Overlapping macOS execution requires both partitions and verified release inputs")
    if args.screen_observer and (not args.rui_under_test or len(targets) != 1 or args.check_part != "all"):
        parser.error("A prebuilt screen observer requires one native target and a release executable")
    batches = execution_batches(targets, args.check_part, parallel_clock_witnesses=args.parallel_clock_witnesses,
                                execution_processes_only=args.execution_processes_only)
    if args.in_place:
        if not pr_ci() or args.check_part != "all" or len(batches) != 1:
            parser.error("In-place acceptance requires one whole Linux PR batch")
    build_options = []
    if args.rui_under_test:
        build_options.append(f"-Drui-under-test={args.rui_under_test}")
    if args.screen_observer:
        build_options.extend((f"-Dci-targets={targets[0]}", f"-Dci-screen-observer={args.screen_observer}"))
    groups = execution_groups(batches, overlap_darwin_execution=args.overlap_darwin_execution)
    for index, group in enumerate(groups):
        results = [run_batch(invocation, args, build_options) for invocation in group]
        if failure := next((code for code in results if code), 0):
            if skipped := [target for later in groups[index + 1:] for batch in later
                           for target in batch.args if not target.startswith("-")]:
                note = f"Not run after that failure: {', '.join(skipped)}."
                print(note, flush=True)
                summarize(note)
            raise SystemExit(failure)
    summarize(f"Executed {', '.join(targets)} (partition {args.check_part}): passed. Fresh execution.")


def run_batch(invocation, args, build_options):
    batch, phase = invocation
    name = " ".join(batch)
    options = dict(in_place=args.in_place, build_options=build_options, process_phase=phase)
    if args.runtime_plan:
        options["runtime"] = (args.runtime_plan, args.check_part)
    if args.stop_at_first_failure:
        options["stop_at_first_failure"] = True
    returncode, output = execute(batch, args.ci_artifacts, **options)
    if returncode and args.quarantine != "off" and (flakes := listed(output)):
        note = (f"{name} failed only on listed flakes ({issues(flakes)}); "
                "rerunning it once. A listed flake still needs its fix.")
        print(f"::warning::{note}", flush=True)
        summarize(note)
        returncode, output = execute(batch, args.ci_artifacts, **options)
        if not returncode:
            summarize(f"{name} passed on its rerun after failing on listed flakes.")
        elif args.quarantine == "admission" and (again := listed(output)):
            note = (f"{name} failed again only on listed flakes ({issues(again)}). Not blocking PR "
                    "admission; promotion blocks on two consecutive failures.")
            print(f"::warning::{note}", flush=True)
            summarize(note)
            returncode = 0
    elif returncode and args.retry:
        note = (f"{name} failed (exit {returncode}); {RETRIED}. "
                "A pass after this retry is a flake to fix, not a clean pass.")
        print(f"::warning::{note}", flush=True)
        summarize(note)
        returncode, _ = execute(batch, args.ci_artifacts, **options)
        if not returncode:
            summarize(f"{name} passed on its automatic retry after failing.")
    if returncode:
        record_failure(name, command(batch, in_place=args.in_place, process_phase=phase), output)
        summarize(f"Executed {name}: failed (exit {returncode}). "
                  "Inspect the failed step. Retained artifacts are diagnostics, not acceptance.")
    return returncode


def listed(output):
    return quarantine.listed(output, quarantine.entries(), quarantine.today(), fixtures())


def issues(flakes):
    return ", ".join(f"#{flake['issue']} owned by {flake['owner']}" for flake in flakes)


def summarize(line):
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            print(line, file=summary)


def command(batch, ci_artifacts=None, *, in_place=False, build_options=(), process_phase=None, runtime=None):
    if runtime:
        plan, part = runtime
        return [sys.executable, "-B", "tests/ci/native_runtime.py", "run", str(plan), part]
    artifacts = ["-Dci-artifacts=" + ci_artifacts] if ci_artifacts else []
    if ci_artifacts:
        executable = Path(ci_artifacts) / RELEASE_EXECUTABLE
        if executable.is_file():
            artifacts.append(f"-Drui-under-test={executable}")
    if in_place:
        mode = [*compile_options(batch, pr_mode=True), "-Dci-fresh-tests=true"]
    else:
        mode = ["-Dpr-ci=true"] if pr_ci() else []
    phase = ["env", f"RUI_DARWIN_EXECUTION_PHASE={process_phase}"] if process_phase else []
    return [*phase, "zig", "build", *batch, *mode, *artifacts, *build_options, "--summary", "all", "--test-timeout", TEST_TIMEOUT]


def end_group(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
        with contextlib.suppress(subprocess.TimeoutExpired):
            process.communicate(timeout=STOP_GRACE_SECONDS)
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def execute(batch, ci_artifacts, *, in_place=False, build_options=(), process_phase=None, runtime=None,
            stop_at_first_failure=False):
    print("Executing: " + " ".join(batch), flush=True)
    start = time.monotonic()
    output = []
    argv = command(batch, ci_artifacts, in_place=in_place, build_options=build_options, process_phase=process_phase,
                   runtime=runtime)
    stopped = False
    with subprocess.Popen(argv, env=dict(os.environ, RUI_UNIT_TEST_TIMEOUT=TEST_TIMEOUT),
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace", start_new_session=stop_at_first_failure) as process:
        try:
            previous = ""
            for line in process.stdout:
                sys.stdout.write(line)
                sys.stdout.flush()
                output.append(line)
                if stop_at_first_failure and COMMAND.search(previous + line):
                    print(STOPPED, flush=True)
                    output.append(STOPPED + "\n")
                    end_group(process)
                    stopped = True
                    break
                previous = line
        except BaseException:
            if stop_at_first_failure:
                end_group(process)
            raise
    returncode = 1 if stopped else process.returncode
    print(f"Completed {' '.join(batch)}: {time.monotonic() - start:.3f}s; exit {returncode}", flush=True)
    return returncode, "".join(output)


if __name__ == "__main__":
    main()
