#!/usr/bin/env python3
"""Shake selected targets to expose latent scheduling races before CI load does.

A latent race is a test that passes only because one thread or process usually
runs before another. Two shakers, chosen after replaying five known races
(#1815, #1892, #1784, #1721, #1706):

- starve: the targets share two cores with busy loops, so every wait that is
  really a deadline runs out (#1815's class).
- stall: each run stalls one syscall at one call site by a fixed delay, chosen
  from a seed, through strace's fault injection. No code changes; it reaches Zig
  binaries, Python fixtures and their children alike (#1892's class).

Every failure prints the command that reproduces it, and `file` keeps one open
issue labelled race-sweep current, apart from main's ci-red issues. A stall run under strace
is slower than an untraced one, so confirm a failure on the fixed code and with
a deterministic replay before calling it a race.
"""
import argparse
import json
import os
import random
import select
import shlex
import signal
import subprocess
import sys
from typing import NamedTuple

SYSCALLS = ("sendmsg", "write", "futex", "read")
WHERE = ("enter", "exit")
# strace: counts each thread's calls separately, so when=N stalls the Nth call of every thread that makes one.
MAX_CALL = 160
DELAY_MS = 250
HOGS = 8
REAP_SECONDS = 5
CORES = "0,1"
LABEL = "race-sweep"


class Stall(NamedTuple):
    syscall: str
    where: str
    call: int

    def argv(self):
        return ["strace", "-f", "-qq", "-o", "/dev/null", "-e", f"trace={self.syscall}",
                "-e", f"inject={self.syscall}:delay_{self.where}={DELAY_MS * 1000}:when={self.call}"]


def stalls(seed: int, runs: int) -> list[Stall]:
    chooser = random.Random(seed)
    return [Stall(chooser.choice(SYSCALLS), chooser.choice(WHERE), chooser.randint(1, MAX_CALL))
            for _ in range(runs)]


def selected(targets: str) -> list[str]:
    return ["python3", "-B", "tests/ci/run_selected.py", targets, "--ci-artifacts", ".zig-cache/o/ci-compiled"]


def starved(command: list[str]) -> list[str]:
    return ["taskset", "-c", CORES, *command]


def report(line: str):
    print(line, flush=True)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as stream:
            stream.write(line + "\n")


def execute(command: list[str]) -> int:
    return subprocess.run(command).returncode


def force_reap(hog: subprocess.Popen):
    if hog.poll() is not None:
        return
    descriptor = os.pidfd_open(hog.pid)
    try:
        signal.pidfd_send_signal(descriptor, signal.SIGKILL)
        ready = select.poll()
        ready.register(descriptor, select.POLLIN)
        ready.poll(REAP_SECONDS * 1000)
        if hog.poll() is None:
            raise TimeoutError(f"could not reap pid {hog.pid}")
    finally:
        os.close(descriptor)


def retire_loops(hogs: list[subprocess.Popen], phase: str) -> list[str]:
    problems = []
    for index, hog in enumerate(hogs, 1):
        try:
            if (code := hog.poll()) is not None:
                problems.append(f"busy loop {index} exited {phase} (exit {code})")
        except BaseException as error:
            problems.append(f"busy loop {index} poll failed {phase}: {error!r}")

    for index, hog in enumerate(hogs, 1):
        if hog.returncode is not None:
            continue
        try:
            hog.kill()
            hog.wait(timeout=REAP_SECONDS)
        except BaseException as error:
            problems.append(f"busy loop {index} cleanup failed: {error!r}")
            try:
                force_reap(hog)
            except BaseException as recovery:
                problems.append(f"busy loop {index} (pid {hog.pid}) recovery failed: {recovery!r}")
    return problems


def starve(targets: str, *, launch=None, run=None, say=report) -> int:
    launch = launch or subprocess.Popen
    run = run or execute
    command = starved(selected(targets))
    hogs = []
    phase = "before the target"
    status = None
    primary = None
    try:
        for _ in range(HOGS):
            hogs.append(launch(starved(["sh", "-c", "while :; do :; done"])))
        if all(hog.poll() is None for hog in hogs):
            phase = "during the target"
            status = run(command)
    except BaseException as error:
        primary = error
        raise
    finally:
        problems = retire_loops(hogs, phase)
        if primary is not None:
            for problem in problems:
                primary.add_note(problem)

    if problems:
        target = "target skipped" if status is None else f"target exit {status}"
        verdict = f"failed ({target}): " + "; ".join(problems)
        status = status or 1
    else:
        verdict = "passed" if status == 0 else f"failed (exit {status})"
        verdict += f" on {CORES} beside {HOGS} busy loops"
    say(f"- starve {targets}: {verdict}; reproduce: `{shlex.join(command)}` with the busy loops running")
    return status


def stall(targets: str, seed: int, runs: int, run=execute, say=report) -> int:
    failed = 0
    for index, chosen in enumerate(stalls(seed, runs)):
        command = [*chosen.argv(), *selected(targets)]
        status = run(command)
        verdict = "passed" if status == 0 else f"failed (exit {status})"
        say(f"- stall {index + 1}/{runs} (seed {seed}) {chosen.syscall} {chosen.where} call {chosen.call}: "
            f"{verdict}; reproduce: `{shlex.join(command)}`")
        failed += status != 0
    return 1 if failed else 0


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def file(run_url: str, sha: str, call=gh) -> str:
    body = (f"Race sweep failed on `{sha}`: {run_url}\n\n"
            "The run's step summary gives each failure's reproduction command. "
            "See docs/verification/gates.md#race-sweep before calling one a race.")
    found = call("issue", "list", "--label", LABEL, "--state", "open", "--json", "number", "--jq", ".[0].number").strip()
    if found:
        call("issue", "comment", found, "--body", body)
        return found
    call("label", "create", LABEL, "--force", "--color", "fbca04",
         "--description", "A nightly race sweep found a latent scheduling race")
    return call("issue", "create", "--title", "Race sweep found a latent race", "--label", LABEL, "--body", body).strip()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    for mode in ("starve", "stall"):
        shaker = modes.add_parser(mode)
        shaker.add_argument("targets", help="JSON array of selector targets")
        shaker.add_argument("--seed", type=int, default=0)
        shaker.add_argument("--runs", type=int, default=2)
    filer = modes.add_parser("file")
    filer.add_argument("--run-url", required=True)
    filer.add_argument("--sha", required=True)
    args = parser.parse_args(argv)
    if args.mode == "file":
        print(file(args.run_url, args.sha))
        return 0
    if not json.loads(args.targets):
        raise SystemExit("race_sweep: no targets")
    if args.mode == "starve":
        return starve(args.targets)
    return stall(args.targets, args.seed, args.runs)


if __name__ == "__main__":
    sys.exit(main())
