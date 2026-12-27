#!/usr/bin/env python3
"""File each CI failure under its cause: one issue per signature, reopened when it recurs.

A cause is a signature: the failing fixture and its raising line, a Zig test,
or a gate's own error, read from the jobs' full logs. Each signature has one
`ci-red` issue that recurrences comment on. A later green run never closes it;
the commit that fixes the fixture or its owner says `Fixes #N`, and a failure
on a commit containing that fix reopens the issue.

Each cause also names its escape class: why the ready PR tier did not run the
failing check. The label is the record of that class. A new issue whose class a
selection rule can fix, and which had an issue in the 14 days before this run,
is flagged, since the PR tier then needs that rule.
"""
import argparse
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import time

from infra_cause import cause as infra_verdict, needs_log
from promotion_lines import BISECT_PREFIX, EXCERPT_PREFIX, SUSPECT_PREFIX
from collections import namedtuple

from qualification import FULL_PARTS, matrix_name
import steps


LABEL = "ci-red"
ESCAPE_LABEL = "escape:"
REPEAT_LABEL = "escape-repeat"
REPEAT_WINDOW = timedelta(days=14)
FIXABLE = frozenset({"own-files", "promotion-only", "live-mysql", "macos", "upgrade"})
ESCAPE_REASONS = {
    "own-files": "the PR tier runs this target only when the diff touches its own files, so a change elsewhere skips it.",
    "promotion-only": "the PR tier never runs this target, whatever the diff touches.",
    "live-mysql": "the PR job starts no MySQL server, so a live MySQL leg runs only in Promote.",
    "macos": "the ready PR tier runs no macOS job, so Promote is the first check to run this one.",
    "upgrade": "the ready PR tier never runs the previous-release upgrade check, which tests the release executables.",
    "pr-tier": "the PR tier did run this target, so its selection or a test that fails only in combination let the failure through.",
    "cold-cache-timeout": "a cold cache takes longer than the PR tier's warm runs, so the step's time limit is reached only in Promote.",
    "unknown": "no rule places this job or target in a class, so it needs classifying by hand.",
}
WHOLE_TIER_JOB = re.compile(r"\b(?:renderer|release_build) /|\bcache execution\b")
MACOS_JOB = re.compile(r"\bmacos")
UPGRADE_JOB = re.compile(r"\bupgrade \(")
COLD_STEP = re.compile(r"build|compile|test|run (?:required|selected)", re.IGNORECASE)
MYSQL = re.compile(r"mysql", re.IGNORECASE)
DIALECT_STEP = "Require that the live MySQL dialect check ran"
SHARD_TARGETS = re.compile(r"\(([^()]+)\)\s*$")
PART_TARGETS = {matrix_name("check-full", part): "check-full" for part in FULL_PARTS}
FIXED_BY = re.compile(r"Fixed by ([0-9a-f]{40})\b")
STATE = re.compile(r"<!-- ci-signature: (\{.*?\}) -->")
STAMP = re.compile(r"^﻿?\d{4}-\d\d-\d\dT[\d:.]+Z ", re.M)
FIXTURE = re.compile(r'^\s*run_case \S+ (\S+) [^\n]*?"\$directory/(?!host_process\.py")([^"]+)"', re.M)
RECORD = re.compile(r"^([a-z0-9-]+) (passed|failed): exit=\d+.*$", re.M)
# Zig: "failed command:" follows any step with stderr, passing or not; only an exit or signal line
# before it marks the step failed.
COMMAND = re.compile(r"^error: process (?:exited with code \d+|terminated with signal \w+)(?: \(expected exited with code 0\))?\n"
                     r"failed command: (.+)$", re.M)
CHECK_SH = re.compile(r"""(?:^|[/\s'"])check\.sh(?=$|[\s'"])""")
SCRIPT = re.compile(r"tests/integration/[\w./-]+\.py")
LAUNCHER = "tests/integration/host_process.py"
LAUNCHED = re.compile(r"tests/integration/host_process\.py (\S+) (?:\w+=\S+ )*(?:env )?(?:\w+=\S+ )*(\S+)")
# Node: node:test reports a failure of its own (assertion, timeout, hook, cancellation);
# a parent suite reports only subtestsFailed.
NODE_FAIL = re.compile(r"^( *)not ok \d+ - (.+)\n(?:\1  .*\n)*?\1  location: '[^']*?((?:clients|tests)/[\w./-]+?):\d+:\d+'\n"
                       r"(?:\1  .*\n)*?\1  failureType: '(?!subtestsFailed')", re.M)
FAILED_COMMAND = re.compile(r"^failed command: (.+)$", re.M)
# Zig: a compile error names its repository source; notes follow it; the compile's own
# summary line ends the run of errors before its failed command.
ZIG_COMPILE = re.compile(r"^((?!zig-pkg/|\.zig-cache/|/)[\w./-]+\.zig):(\d+):(\d+): error: (.+)$", re.M)
ZIG_COMPILE_END = re.compile(r"^error: \d+ compilation errors?$", re.M)


def step_group_pattern():
    def shown(line, **groups):
        text = re.escape(steps.logged(line))
        for placeholder, group in groups.items():
            text = text.replace(placeholder, group)
        return text
    return re.compile("^" + shown(steps.group_line("STEPNAME", "STEPCOMMAND"), STEPNAME=r"(?P<name>[\w.-]+)",
                                  STEPCOMMAND=r"(?P<command>[^\n]*)")
                      + r"\n(?P<output>.*?)^" + shown(steps.END_GROUP) + r"\n"
                      + shown(steps.failed_line("STEPNAME", "STEPCODE"), STEPNAME=r"(?P=name)", STEPCODE=r"\d+") + "$",
                      re.M | re.S)


STEP_GROUP = step_group_pattern()
ZIG_CRASH = re.compile(r"^error: '(.+)' (terminated with signal \w+|failed(?: \([\w.]+\))?)", re.M)
# Zig: a failing assertion can print its diagnostics between the test's name and its
# FAIL record; the record never lies past the next numbered test.
ZIG_FAIL = re.compile(r"^\d+/\d+ (\S[^\n]*?)\.\.\.(?:(?!\n\d+/\d+ ).)*?FAIL \((\w+)\)$", re.M | re.S)
UNITTEST = re.compile(r"^(?:ERROR|FAIL): \w+ \(([\w.]+)\)[^\n]*\n-{70}\n(.*?)(?=^[=-]{70}$|\Z)", re.M | re.S)
GATE = re.compile(r"^([a-z][\w-]*(?: [\w-]+)*) gate failed: (.+)$", re.M)
WHITESPACE = re.compile(r"^([^\s:][^:\n]*):\d+: (trailing whitespace|new blank line at EOF|space before tab in indent|"
                        r"indent with spaces|tab in indent|leftover conflict marker)\.$", re.M)
WHITESPACE_PATHS = 10
CARETS = re.compile(r"[\s~^]+")
FRAME = re.compile(r'^  File "([^"]+)", line \d+, in \S+$')
MATRIX_FAILURE = re.compile(r"^FAIL \d+ [\w-]+$", re.M)
TRACEBACK = "Traceback (most recent call last):"
CHAIN = ("During handling of the above exception, another exception occurred:",
         "The above exception was the direct cause of the following exception:")
AGGREGATE_STEPS = ("Require every selected ", "Name each failed job and its cause")
PROMOTION_LINE = re.compile(rf"^(?:{re.escape(SUSPECT_PREFIX)}|{re.escape(BISECT_PREFIX)}|{re.escape(EXCERPT_PREFIX)}).+$",
                            re.M)
UNPARSED_TAIL_LINES = 40
STEP_EXIT = "##[error]Process completed with exit code"
# GitHub: an issue body over 65536 characters is refused.
DETAIL_LINE_WIDTH = 400
DETAIL_CHARS = 30000
TRUNCATED = "... (truncated; the run's log has the rest)"
ESCAPE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
LOG_RETRY_DELAYS = (10, 30)


@dataclass
class Cause:
    signature: str
    paths: list = field(default_factory=list)
    detail: str = ""
    zig_test: str = ""
    python_test: str = ""
    zig_binary: str = ""
    escape: str = ""
    steps: list = field(default_factory=list)


def gh(*args):
    try:
        return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout
    except subprocess.CalledProcessError as error:
        # gh: older releases print escaped output without the newer --allow-escape-sequences opt-in.
        if "--allow-escape-sequences" not in args or "unknown flag: --allow-escape-sequences" not in (error.stderr or ""):
            raise
        return subprocess.run(["gh", *(arg for arg in args if arg != "--allow-escape-sequences")],
                              check=True, capture_output=True, text=True).stdout


def untimed(log):
    return STAMP.sub("", log.lstrip("﻿"))


def fixture_path(script):
    path = Path(os.path.normpath(script))
    return path.as_posix() if path.is_relative_to("tests/integration") else None


def fixtures(check_sh=Path("tests/integration/check.sh")):
    return {name: path for name, script in FIXTURE.findall(check_sh.read_text())
            if (path := fixture_path(f"tests/integration/{script}"))}


def raising_lines(log, path):
    own = tuple("/" + name for name in (path, re.sub(r"_integration\.py$", "_cases.py", path)))
    lines = log.splitlines()
    raised = []
    for start, line in enumerate(lines):
        if line != TRACEBACK:
            continue
        if raised and start >= 2 and lines[start - 2] in CHAIN:
            raised.pop()
        code, index = "", start + 1
        while index < len(lines) and (frame := FRAME.match(lines[index])):
            index += 1
            source = []
            while index < len(lines) and lines[index].startswith("    "):
                if not CARETS.fullmatch(lines[index]):
                    source.append(lines[index].strip())
                index += 1
            if frame[1].endswith(own):
                code = " ".join(source)
        error = lines[index] if index < len(lines) else ""
        exception = error.partition(":")[0]
        if code.strip() and exception and not re.search(r"\s", exception):
            raised.append((f"{code} raised {exception}", error))
        else:
            raised.append(None)
    return raised


def zig_paths(test):
    module = re.split(r"\.(?:decltest|test)\.", test, maxsplit=1)[0]
    if "." in module:
        path = Path("src", module.replace(".", "/") + ".zig")
        if path.is_file():
            return [str(path)]
    matches = sorted(Path("src").rglob(module.split(".", 1)[0] + ".zig"))
    return [str(matches[0])] if len(matches) == 1 else []


def step_start(log, end):
    closed = [match.end() for match in FAILED_COMMAND.finditer(log, 0, end)]
    closed += [match.end() for match in RECORD.finditer(log, 0, end)]
    return max(closed, default=0)


def zig_binary(log, start):
    command = FAILED_COMMAND.search(log, start)
    if command is None or RECORD.search(log, start, command.start()):
        return ""
    lower = step_start(log, start)
    diagnostics = list(ZIG_CRASH.finditer(log, lower, command.start()))
    diagnostics += list(ZIG_FAIL.finditer(log, lower, command.start()))
    if len(diagnostics) != 1:
        return ""
    try:
        words = shlex.split(command[1])
    except ValueError:
        return ""
    return Path(words[0]).name if words else ""


def case_output(log, records, index):
    record = records[index]
    after = log[record.end():records[index + 1].start() if index + 1 < len(records) else len(log)]
    if index == 0:
        return after, log[:record.start()]
    return after, log[records[index - 1].end():record.start()]


@dataclass(frozen=True)
class FixtureFailure:
    path: str | None
    assertion: Cause | None
    case: str = ""

    def report(self):
        return self.assertion or Cause(f"{self.path or self.case}: exit without a parsed traceback",
                                       [self.path] if self.path else [])


def fixture_failures(path, spans, case=""):
    if not path:
        return [FixtureFailure(None, None, case)]
    for span in spans:
        *failed_cases, tail = MATRIX_FAILURE.split(span)
        lines = []
        for output in failed_cases:
            lines.extend(raising_lines(output, path) or [None])
        lines.extend(raising_lines(tail, path))
        if any(lines) or failed_cases:
            return [FixtureFailure(path, Cause(f"{path}: {line[0]}", [path], line[1]) if line else None, case)
                    for line in lines]
    return [FixtureFailure(path, None, case)]


def case_failures(output, records, cases):
    for index, record in enumerate(records):
        name, verdict = record.groups()
        if verdict != "failed":
            continue
        path = cases.get(name)
        after, before = case_output(output, records, index)
        neighbour = cases.get(records[index - 1][1]) if index else None
        spans = (after,) if neighbour == path else (after, before)
        yield from fixture_failures(path, spans, name)


def direct_fixture(command, output):
    scripts = SCRIPT.findall(command)
    for script in scripts:
        path = fixture_path(script)
        if path != LAUNCHER:
            return scripts[0], fixture_failures(path, (output,)) if path else []
    return None, []


def command_outputs(log):
    start = 0
    for marker in FAILED_COMMAND.finditer(log):
        if failed := COMMAND.search(log, start, marker.end()):
            yield failed[1], log[start:failed.start()]
        else:
            yield None, log[start:marker.start()]
        start = marker.end()
    yield None, log[start:]


@dataclass(frozen=True)
class FailedCommand:
    first_script: str | None
    fixtures: list[FixtureFailure]


@dataclass(frozen=True)
class FailureEvidence:
    commands: list[FailedCommand]
    standalone: list[FixtureFailure]
    other: list[Cause]


def failure_evidence(log, cases):
    commands, standalone, found = [], [], []
    for command, output in command_outputs(log):
        records = list(RECORD.finditer(output))
        failures = list(case_failures(output, records, cases))
        if command and CHECK_SH.search(command):
            commands.append(FailedCommand(None, failures))
            continue
        standalone.extend(failures)
        if not command:
            continue
        if records:
            output = output[records[-1].end():]
        script, failures = direct_fixture(command, output)
        commands.append(FailedCommand(script, failures))
        if not script and (launched := LAUNCHED.search(command)):
            nodes = [Cause(f"node test '{failure[2]}' failed", [failure[3]]) for failure in NODE_FAIL.finditer(output)]
            found += nodes or [Cause(f"{LAUNCHER} {launched[1]} {launched[2]}: exit without a parsed failure")]
    for end in ZIG_COMPILE_END.finditer(log):
        for error in ZIG_COMPILE.finditer(log, step_start(log, end.start()), end.start()):
            path, line, column, message = error.groups()
            found.append(Cause(f"zig compile error: {path}: {message}", [path], f"{path}:{line}:{column}: error: {message}"))
    for group in STEP_GROUP.finditer(log):
        output = group["output"]
        if not COMMAND.search(output) and not RECORD.search(output):
            _, failures = direct_fixture(group["command"], output)
            for failure in failures:
                cause = failure.report()
                cause.steps = [group["name"]]
                found.append(cause)
    for crash in ZIG_CRASH.finditer(log):
        test, how = crash.groups()
        following = log[crash.end():].split("\n")[1:4]
        detail = "\n".join(line.strip() for line in following if line.startswith("  "))
        found.append(Cause(f"zig test '{test}' {how}", zig_paths(test), detail, zig_test=test, zig_binary=zig_binary(log, crash.end())))
    for failure in ZIG_FAIL.finditer(log):
        test, error = failure.groups()
        found.append(Cause(f"zig test '{test}' failed ({error})", zig_paths(test), zig_test=test,
                           zig_binary=zig_binary(log, failure.end())))
    for test, output in UNITTEST.findall(log):
        modules = sorted(Path("tests").rglob(test.split(".", 1)[0] + ".py"))
        paths = [str(modules[0])] if len(modules) == 1 else []
        lines = raising_lines(output, paths[0]) if paths else []
        failure, detail = next(filter(None, reversed(lines)), ("failed", ""))
        found.append(Cause(f"python test '{test}': {failure}", paths, detail, python_test=test))
    for gate, message in GATE.findall(log):
        found.append(Cause(f"{gate} gate failed: {message}"))
    if problems := WHITESPACE.findall(log):
        paths = sorted({path for path, _ in problems})
        detail = "\n".join(f"{path}: {kind}" for path, kind in problems[:5])
        found.append(Cause("whitespace check (git diff --check) failed", paths[:WHITESPACE_PATHS],
                           f"{len(problems)} problems in {len(paths)} files, first:\n{detail}"))
    return FailureEvidence(commands, standalone, found)


def failure_causes(log, cases, keep_unexplained=False):
    evidence = failure_evidence(untimed(log), cases)
    failures = evidence.standalone + [fixture for command in evidence.commands for fixture in command.fixtures]
    found = [fixture.assertion for fixture in failures if fixture.assertion]
    found += evidence.other
    found += [fixture.report() for fixture in failures
              if not fixture.assertion and (keep_unexplained or fixture.path or not found)]
    unique = {}
    for cause in found:
        kept = unique.setdefault((cause.signature, cause.zig_binary), cause)
        if kept is not cause:
            kept.steps += [step for step in cause.steps if step not in kept.steps]
    for cause in unique.values():
        if cause.steps:
            cause.detail = "\n".join(filter(None, (*(f"step: {step}" for step in sorted(cause.steps)), cause.detail)))
    return list(unique.values())


def compile_targets(log):
    lines = untimed(log).splitlines()
    for index in range(len(lines) - 1, -1, -1):
        line = lines[index]
        if line.startswith("zig build ci-build "):
            for arg in shlex.split(line):
                if arg.startswith("-Dci-targets="):
                    return arg.partition("=")[2].split(",")
        if line.strip().startswith("TARGETS: "):
            value = "\n".join(lines[index:]).lstrip().removeprefix("TARGETS: ")
            try:
                targets, _ = json.JSONDecoder().raw_decode(value)
            except ValueError:
                continue
            if isinstance(targets, list) and all(isinstance(target, str) for target in targets):
                return targets
    return []


def signature_state(body):
    match = STATE.search(body or "")
    return json.loads(match[1]) if match else None


def bounded(detail):
    lines = [line if len(line) <= DETAIL_LINE_WIDTH else line[:DETAIL_LINE_WIDTH] + " ..."
             for line in detail.splitlines()]
    text = "\n".join(lines)
    return text if len(text) <= DETAIL_CHARS else text[:DETAIL_CHARS].rsplit("\n", 1)[0] + "\n" + TRUNCATED


def fenced(text):
    fence = "~" * max(3, 1 + max((len(run) for run in re.findall(r"~+", text)), default=0))
    return [fence, text, fence]


def render(state, detail, escape=""):
    lines = ["CI failed with this signature:", "", *fenced(state["signature"])]
    if detail:
        lines += ["", *fenced(bounded(detail))]
    paths = ", ".join(f"`{path}`" for path in state["paths"]) or "none known"
    lines += ["", f"Fixture or test paths: {paths}. Close this with `Fixes #N` in the commit that "
                  "fixes the fixture or its owner; a later green run alone does not fix it."]
    if escape:
        lines += ["", f"Escape class: {escape}: {ESCAPE_REASONS[escape.split(':')[0]]}"]
    lines += ["", f"<!-- ci-signature: {json.dumps(state, sort_keys=True)} -->"]
    return "\n".join(lines)


def known_issues(repository):
    rows = json.loads(gh("issue", "list", "--repo", repository, "--state", "all", "--label", LABEL,
                         "--limit", "1000", "--json", "number,state,body,labels,createdAt"))
    return [(row["number"], row["state"], state,
             next((label["name"][len(ESCAPE_LABEL):] for label in row["labels"] if label["name"].startswith(ESCAPE_LABEL)), ""),
             datetime.fromisoformat(row["createdAt"].replace("Z", "+00:00")))
            for row in rows if (state := signature_state(row["body"]))]


def repeat_of(escape, issues, now):
    if not escape or escape.split(":")[0] not in FIXABLE:
        return None
    earlier = [number for number, _, _, kind, created in issues if kind == escape and now - REPEAT_WINDOW <= created]
    return max(earlier, default=None)


def ensure_labels(repository, colours):
    for label, colour in colours:
        gh("label", "create", label, "--repo", repository, "--force", "--color", colour)


def fixing_commit(repository, number):
    pages = json.loads(gh("api", f"repos/{repository}/issues/{number}/timeline?per_page=100",
                          "--paginate", "--slurp"))
    fix = None
    for event in (event for page in pages for event in page):
        named = FIXED_BY.match(event.get("body") or "") if event.get("event") == "commented" else None
        if event.get("event") == "closed" and event.get("commit_id"):
            fix = event["commit_id"]
        elif named:
            fix = named[1]
    return fix


def contains(repository, sha, ancestor):
    status = json.loads(gh("api", f"repos/{repository}/compare/{ancestor}...{sha}"))["status"]
    return status in ("ahead", "identical")


def file_cause(repository, issues, cause, workflow, sha, url, labels, now, prior):
    note = f"{workflow} failed on `{sha}`: {url}"
    matches = sorted((row for row in issues if row[2]["signature"] == cause.signature),
                     key=lambda row: (row[1] == "OPEN", row[0]))
    if matches:
        number, state, recorded, kind, created = matches[-1]
        fix = state != "OPEN" and fixing_commit(repository, number)
        if fix and not contains(repository, sha, fix):
            gh("issue", "comment", str(number), "--repo", repository,
               "--body", f"{note}. This predates its fix `{fix}`, so the issue stays closed.")
            return number
        recorded.update(last_sha=sha, workflows=sorted({*recorded["workflows"], workflow}))
        ensure_labels(repository, [(label, "D93F0B") for label in labels])
        gh("issue", "edit", str(number), "--repo", repository, "--body", render(recorded, cause.detail, kind),
           *(arg for label in labels for arg in ("--add-label", label)))
        if state != "OPEN":
            gh("issue", "reopen", str(number), "--repo", repository)
            issues[issues.index(matches[-1])] = (number, "OPEN", recorded, kind, created)
            note = f"Failed again after its fix. {note}"
        gh("issue", "comment", str(number), "--repo", repository, "--body", note)
        return number
    recorded = dict(signature=cause.signature, paths=cause.paths, workflows=[workflow], last_sha=sha)
    title = f"CI red: {cause.signature}"
    if len(title) > 200:
        title = title[:197] + "..."
    repeat = repeat_of(cause.escape, prior, now)
    escape_labels = [f"{ESCAPE_LABEL}{cause.escape}"] if cause.escape else []
    escape_labels += [REPEAT_LABEL] if repeat else []
    ensure_labels(repository, [(LABEL, "B60205"), *((label, "D93F0B") for label in labels),
                               *((label, "FBCA04" if label.startswith(ESCAPE_LABEL) else "D93F0B") for label in escape_labels)])
    args = ["issue", "create", "--repo", repository, "--title", title,
            "--body", render(recorded, cause.detail, cause.escape) + f"\n\nFirst seen: {note}"]
    for label in (LABEL, *labels, *escape_labels):
        args += ["--label", label]
    created = gh(*args).strip()
    number = int(created.rsplit("/", 1)[-1])
    issues.append((number, "OPEN", recorded, cause.escape, now))
    if repeat:
        gh("issue", "comment", str(number), "--repo", repository,
           "--body", f"Second {cause.escape} escape in 14 days (#{repeat}): add a narrow select_tests rule (see #1965 unit 2)")
    return created


def job_log(repository, job_id):
    for delay in (*LOG_RETRY_DELAYS, None):
        try:
            return gh("api", "--allow-escape-sequences", f"repos/{repository}/actions/jobs/{job_id}/logs")
        except subprocess.CalledProcessError as failure:
            print(f"::warning::Log of job {job_id} unavailable: {(failure.stderr or '').strip()}")
        if delay is None:
            return None
        time.sleep(delay)


def action_rows(path, key):
    pages = json.loads(gh("api", "--paginate", "--slurp", path))
    rows = [row for page in pages for row in page[key]]
    if (not pages or any(page.get("total_count") != len(rows) for page in pages)
            or len({row["id"] for row in rows}) != len(rows)):
        raise ValueError(f"incomplete {key} from {path}")
    return rows


def run_jobs(repository, run_id, attempt=None):
    suffix = f"/attempts/{attempt}" if attempt is not None else ""
    path = f"repos/{repository}/actions/runs/{run_id}{suffix}/jobs?per_page=100"
    jobs = action_rows(path, "jobs")
    if attempt is not None:
        run_id, attempt = int(run_id), int(attempt)
        if any(job.get("run_id", run_id) != run_id or job.get("run_attempt", attempt) != attempt for job in jobs):
            raise ValueError(f"jobs from another run or attempt in {path}")
    return jobs


def failed_steps(job):
    return [step["name"] for step in job.get("steps") or () if step.get("conclusion") == "failure"]


def aggregate_only(job):
    failed = failed_steps(job)
    return bool(failed) and all(name.startswith(AGGREGATE_STEPS) for name in failed)


def annotations(repository, job):
    try:
        notes = json.loads(gh("api", f"repos/{repository}/check-runs/{job['id']}/annotations"))
    except subprocess.CalledProcessError:
        return []
    return [note["message"] for note in notes]


def cause_targets(cause, cases):
    if cause.zig_binary:
        return [cause.zig_binary]
    names = []
    for path in cause.paths:
        names += [name for name, file in cases.items() if file == path]
        if path.endswith(".py"):
            names.append(Path(path).stem.replace("_", "-"))
    return names


def shard_targets(job):
    named = SHARD_TARGETS.search(job["name"])
    return [PART_TARGETS.get(token, token) for token in named[1].split("+")] if named else []


EscapeOwners = namedtuple("EscapeOwners", "own_files selected unit_roots never fixtures covers")


def escape_owners():
    from select_tests import FIXTURES, PR_NEVER_TARGETS, PR_OWN_FILE_TARGETS, PR_SELECTED_TARGETS, PR_UNIT_ROOTS, covers
    return EscapeOwners(own_files=PR_OWN_FILE_TARGETS, selected=PR_SELECTED_TARGETS, unit_roots=PR_UNIT_ROOTS, never=PR_NEVER_TARGETS,
                        fixtures=frozenset(FIXTURES), covers=covers)


def target_class(target, leg, owners):
    if target in owners.own_files:
        return f"own-files:{target}"
    if leg:
        return f"live-mysql:{target}"
    if target in owners.unit_roots or target in owners.selected:
        return "pr-tier"
    if target in owners.never:
        return f"promotion-only:{target}"
    if target in owners.fixtures:
        return "pr-tier"
    return "unknown"


def cause_text(job, cause):
    failed = failed_steps(job)
    parsed = not re.match(r"[^\n]*: job '", cause.signature)
    text = [cause.signature] if parsed else []
    text += [*cause.paths, cause.zig_test, cause.python_test, cause.zig_binary]
    if failed == [DIALECT_STEP]:
        text += failed
    return text


def escape_class(job, cause, owners, cases):
    steps = job.get("steps") or ()
    timed = job.get("conclusion") == "timed_out" or any(step.get("conclusion") == "cancelled" for step in steps)
    stopped = [step["name"] for step in steps if step.get("conclusion") == "cancelled"] if timed else failed_steps(job)
    if timed and any(COLD_STEP.search(name) for name in stopped):
        return "cold-cache-timeout"
    if UPGRADE_JOB.search(job["name"]):
        return "upgrade"
    if MACOS_JOB.search(job["name"]):
        return "macos"
    if WHOLE_TIER_JOB.search(job["name"]):
        return "promotion-only"
    leg = any(MYSQL.search(part) for part in cause_text(job, cause) if part)
    shard = shard_targets(job)
    named = [name for name in cause_targets(cause, cases)
             if not shard or any(owners.covers(name, {target}) for target in shard)]
    targets = named or shard
    classes = {target_class(target, leg, owners) for target in targets} if targets else {"unknown"}
    if len(classes) == 1:
        return classes.pop()
    if leg:
        return "live-mysql"
    return "unknown"


def unparsed_cause(log, workflow, job):
    # GitHub: a timed-out job marks the step it stopped in cancelled, not failed.
    failed = failed_steps(job) or [step["name"] for step in job.get("steps") or ()
                                   if step.get("conclusion") == "cancelled"]
    where = (f"failed at step{'s' if len(failed) > 1 else ''} " + ", ".join(f"'{name}'" for name in failed)
             if failed else "failed with no failed step recorded")
    text = untimed(log)
    excerpted = any(line.startswith(EXCERPT_PREFIX) for line in text.splitlines())
    lines = text.splitlines()
    end = next((index + 1 for index, line in enumerate(lines) if line.startswith(STEP_EXIT)), len(lines))
    tail = "" if excerpted else "\n".join(ESCAPE.sub("", line) for line in lines[max(0, end - UNPARSED_TAIL_LINES):end])
    return Cause(f"{workflow}: job '{job['name']}' {where}", detail=tail)


def job_causes(log, cases, workflow, job):
    if log is None:
        return [Cause(f"{workflow}: job '{job['name']}' log unavailable")]
    causes = failure_causes(log, cases) or [unparsed_cause(log, workflow, job)]
    verdicts = PROMOTION_LINE.findall(untimed(log))
    if verdicts:
        scope = ([f"The job '{job['name']}' failed with {len(causes)} causes; each line above locates one "
                  "failed step, and a step with several causes names only its earliest."]
                 if len(causes) > 1 else [])
        for cause in causes:
            cause.detail = "\n".join(filter(None, (cause.detail, *verdicts, *scope)))
    return causes


def main(now=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workflow", required=True, help="name recorded on each issue")
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--label", action="append", default=[])
    args = parser.parse_args()
    repository = os.environ["GITHUB_REPOSITORY"]
    url = f"https://github.com/{repository}/actions/runs/{args.run_id}"
    now = now or datetime.now(timezone.utc)
    issues, cases = known_issues(repository), fixtures()
    prior = list(issues)
    owners = escape_owners()
    failed = []
    for job in run_jobs(repository, args.run_id):
        if job["conclusion"] not in ("failure", "timed_out") or aggregate_only(job):
            continue
        try:
            log = job_log(repository, job["id"])
            infra = infra_verdict(job, annotations(repository, job), log if needs_log(job) else None)[0] == "infra"
            causes = job_causes(log, cases, args.workflow, job)
        except subprocess.CalledProcessError as error:
            failed.append(f"job {job['name']!r}: {gh_failure(error)}")
            continue
        for cause in causes:
            cause.escape = "" if infra else escape_class(job, cause, owners, cases)
            try:
                filed = file_cause(repository, issues, cause, args.workflow, args.sha, url, args.label, now, prior)
                print(filed)
                print(verdict_line(job, cause, filed))
            except subprocess.CalledProcessError as error:
                failed.append(f"cause {cause.signature!r}: {gh_failure(error)}")
    if failed:
        raise SystemExit("Not filed:\n" + "\n".join(failed))


def verdict_line(job, cause, filed):
    issue = "#" + str(filed).strip().rsplit("/", 1)[-1]
    fields = (job["name"], ", ".join(failed_steps(job)) or "no failed step", cause.signature[:300],
              cause.escape or "no escape class", issue)
    return "::notice title=" + VERDICT_TITLE + "::" + " | ".join(map(command_data, fields))


def command_data(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


VERDICT_TITLE = "Promotion verdict"


def gh_failure(error):
    command = " ".join(str(part) for part in error.cmd[:4])
    return f"{command} exited {error.returncode}: {(error.stderr or '').strip()[:300]}"


if __name__ == "__main__":
    main()
