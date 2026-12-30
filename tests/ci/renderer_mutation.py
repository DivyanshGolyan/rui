#!/usr/bin/env python3
"""Bounded renderer protection removals, never a mutation-score waiver.

Each check first executes against an unchanged source copy. Each mutant then
gets its own source copy and must fail its named behavioral assertion. Build
errors, crashes, missing tests, timeouts, drift and survivors fail the gate.
Compiler/package caches may be shared; test acceptance is always executed.
"""
import argparse
import dataclasses
import difflib
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import resource
import shutil
import signal
import shlex
import subprocess
import tempfile
import time

from run_selected import TEST_TIMEOUT


@dataclasses.dataclass(frozen=True)
class Check:
    target: str
    name: str

    def command(self, root):
        return ["zig", "build", self.target, "-j2", "-Dtest-filter=" + self.name,
                "--summary", "all", "--verbose", "--test-timeout", TEST_TIMEOUT]


@dataclasses.dataclass(frozen=True)
class Mutation:
    name: str
    invariant: str
    fix: str
    path: str
    before: str
    after: str
    check: Check


def logic(name):
    return Check("test-logic", name)


def native(name):
    return Check("test", name)


RETRY_CLICK = native("Ctrl-R and click submit the displayed Session retry offer and preserve the next draft")

MUTATIONS = (
    Mutation("conversation-cursor", "forward Activity reads remain exclusive at the feed cursor", "3928",
             "src/feed_scan.zig", "cursor.position = from.position;",
             "cursor.position = from.position -| 1;",
             native("session_reads forward request cursor stays exclusive during queue transitions")),
    Mutation("retry-drawn-offer", "a gesture submits the Host offer from the displayed frame", "session-retry",
             "src/chat_compose.zig", ".session_retry = displayed",
             ".session_retry = if (self.retry) |live| live.offer else displayed",
             RETRY_CLICK),
    Mutation("stale-retry-during-approval", "a waiting Action blocks a retry click from an earlier frame", "approval-one-owner",
             "src/chat_compose.zig", "if (!self.permitsRetry(self.view().send)) return .nothing;",
             "if (self.approvals.current == null and !self.permitsRetry(self.view().send)) return .nothing;",
             RETRY_CLICK),
    Mutation("loan-cursor-owner", "releasing submission cannot erase next draft or caret", "1566667d",
             "src/SessionInput.zig",
             "self.editors[submitted.bank] = self.empty(submitted.bank);",
             "self.editors[self.drafts.bank()] = self.empty(submitted.bank);",
             logic("SessionInput loan release preserves next Unicode draft and cursor")),
    Mutation("stale-message", "a delayed Message page cannot cover a later send", "67f80e38",
             "src/session_reading.zig", "return asked.place != .elsewhere and std.meta.eql(asked, now);",
             "return asked.place != .elsewhere or std.meta.eql(asked, now);",
             logic("a Message page shows only over the place, sends and requests it was asked over")),
    Mutation("stale-transcript", "a delayed older fill attaches only at its unchanged low edge", "4d5cf8ba",
             "src/feed_reads.zig", ".fill_above => std.meta.eql(started_from, edge_now),",
             ".fill_above => true or std.meta.eql(started_from, edge_now),",
             logic("feed_reads policy: opening, fair fills, stale edges, live scan and jump")),
    Mutation("tool-fold-toggle", "an open tool row shows its bounded saved output under its heading", "s4a-u5",
             "src/session_view.zig", ".parts = if (has_content and self == .open) self.open else null,",
             ".parts = if (has_content and self == .open and false) self.open else null,",
             native("SUI-126 SessionFrontend tool row Enter opens saved output in place, closes it, and reloads it open")),
    Mutation("line-band-owner", "code and tool input use the one line band owner", "u4-u5-merge",
             "src/ConversationViewport.zig", ".code, .input => colours.band,",
             ".code, .input => base.bg,",
             logic("one line band owner covers adjacent code, selected tool, its input band, its output well and plain rows")),
    Mutation("tool-fold-rebuild", "a feed read rebuilds an open tool row with its saved parts", "c1-fold-owner",
             "src/session_reads.zig", "return if (shown.open) .{ .open = shown.parts } else .closed;",
             "return if (shown.open and false) .{ .open = shown.parts } else .closed;",
             native("an open tool row shows its input and its output as parts, each whole when short and opening in place when long")),
    Mutation("tool-fold-failure", "a superseded toggle read leaves the row as it was", "c1-fold-owner",
             "src/chat_open.zig",
             "if (reader_policy.answerShows(request.asked, now)) return .{ .show = request };",
             "if (reader_policy.answerShows(request.asked, now) or true) return .{ .show = request };",
             native("SUI-126 SessionFrontend tool row Enter opens saved output in place, closes it, and reloads it open")),
    Mutation("tool-fold-quiet", "the entire stored result uses quiet foreground", "option-a",
             "src/ConversationViewport.zig", "if (kind == .output) result.fg = colours.quiet;",
             "if (kind == .output) result.fg = base.fg;",
             logic("one line band owner covers adjacent code, selected tool, its input band, its output well and plain rows")),
    Mutation("send-queued-info", "sending discards a queued closed chat-info capture", "67f80e38",
             "src/SessionFrontend.zig",
             "self.toPanel(.message_sent);\n    self.restoring_pin = null;",
             "self.restoring_pin = null;",
             native("sending a Message drops a closed chat-info capture still waiting to start")),
    Mutation("send-latest-view", "sending leaves a frozen inspection for latest conversation", "67f80e38",
             "src/SessionFrontend.zig",
             "self.toPanel(.message_sent);\n    self.restoring_pin = null;\n    try self.jumpToEnd();\n    self.screen.anchor.follow();\n}",
             "self.toPanel(.message_sent);\n    self.restoring_pin = null;\n}",
             native("sending a Message from a browsed page returns the screen to the latest conversation")),
    Mutation("paused-draft-submission", "Enter cannot send a draft while an Action waits", "52e9055d",
             "src/session_keys.zig", ".blocked => if (input.key == .enter) .needs_decision else .taken,",
             ".blocked => if (input.key == .enter) .{ .edit = .{ .send = true } } else .taken,",
             logic("every key Root hands the Session means one thing in each Session state")),
    Mutation("consent-draft-owner", "typing beside a shown Action moves focus to the retained draft", "52e9055d",
             "src/ActionConsent.zig", ".printable, .paste_finish => .{ .row = .draft, .route = .draft },",
             ".printable, .paste_finish => .{ .row = .selector, .route = .draft },",
             logic("SUI-202 the consent row moves by one table over every key, kept draft and reset")),
    Mutation("waiting-action-recovery", "a waiting Action prevents recovery of the original", "approval-one-owner",
             "src/chat_compose.zig", ".card_waits = self.waiting(),", ".card_waits = false,",
             native("a waiting Action blocks Ctrl-R and /recover for an unconfirmed original")),
    Mutation("unread-action-decision", "a partial preview cannot be approved", "4d5cf8ba",
             "src/ActionConsent.zig", "if (decision.choice == .allow_once and self.previewLimited()) return .preview_limit;",
             "if (false and decision.choice == .allow_once and self.previewLimited()) return .preview_limit;",
             native("the Action preview limit blocks Allow once but leaves Deny available")),
)


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def tracked(root):
    result = subprocess.check_output(["git", "ls-files", "-z"], cwd=root)
    paths = [Path(os.fsdecode(name)) for name in result.split(b"\0") if name]
    for path in paths:
        if (root / path).is_symlink() or not (root / path).is_file():
            raise ValueError(f"source must contain regular tracked files: {path}")
    return paths


def manifest(root, paths):
    return {str(path): {"sha256": sha(root / path), "mode": (root / path).stat().st_mode & 0o777}
            for path in paths}


def copy_source(source, destination, paths):
    destination.mkdir()
    for path in paths:
        target = destination / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source / path, target)


def apply(root, mutation):
    path = root / mutation.path
    before = path.read_text()
    count = before.count(mutation.before)
    if count != 1:
        raise ValueError(f"{mutation.name}: expected exactly one anchor, found {count}")
    after = before.replace(mutation.before, mutation.after, 1)
    path.write_text(after)
    return "".join(difflib.unified_diff(before.splitlines(True), after.splitlines(True),
                                        fromfile=mutation.path, tofile=mutation.path))


def execute(command, root, log, timeout, environment):
    start = time.monotonic()
    with log.open("wb") as output:
        process = subprocess.Popen(command, cwd=root, env=environment,
                                   stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        timed_out = False
        try:
            try:
                process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    return {"command": command, "cwd": str(root), "returncode": process.returncode,
            "timeout": timed_out, "seconds": round(time.monotonic() - start, 3),
            "log_sha256": sha(log)}


def run_check(check, root, log, timeout, environment):
    deadline = time.monotonic() + timeout
    result = execute(check.command(root), root, log, timeout, environment)
    output = log.read_text(errors="replace")
    if result["timeout"] or result["returncode"] not in (0, 1):
        result["outcome"] = classify(result, output, check)
        return result
    # Zig 0.17: the build protocol can say "failed without output", omitting the assertion error.
    binaries = []
    for line in output.splitlines():
        if line.startswith("info(verbose): "):
            command = shlex.split(line.removeprefix("info(verbose): "))
            while command and re.match(r"^[A-Za-z_][A-Za-z_0-9]*=", command[0]):
                command.pop(0)
            if command and Path(command[0]).name == "test" and Path(command[0]).is_file():
                binaries.append(Path(command[0]))
    if not result["timeout"] and len(binaries) == 1:
        binary = binaries[0]
        result["binary_sha256"] = sha(binary)
        diagnostic = log.with_suffix(".assertion.log")
        result["assertion"] = execute([str(binary)], root, diagnostic, max(0, deadline - time.monotonic()),
                                      {**environment, "RUI_TEST_EXACT_INACTIVITY": "0"})
        output += "\n" + diagnostic.read_text(errors="replace")
        if result["assertion"]["timeout"]:
            result["timeout"] = True
    result["outcome"] = classify(result, output, check)
    return result


def classify(result, output, check):
    if result["timeout"]:
        return "timeout"
    if result["returncode"] not in (0, 1):
        return "build-or-process-error"
    if re.search(r"compilation errors?|error: (?:the following command|unable to)|terminated by signal", output):
        return "build-or-process-error"
    if result["returncode"] == 0:
        named_pass = re.search(re.escape(check.name) + r"\.\.\.OK", output)
        return "passed" if named_pass and result.get("assertion", {}).get("returncode") == 0 else "no-tests"
    named_failure = re.search(r"error: '(?:[^\n]*\.)?" + re.escape(check.name) + r"' failed", output)
    assertion = False
    records = list(re.finditer(r"(?m)^\d+/\d+ ([^\n]+?)\.\.\.", output))
    for index, record in enumerate(records):
        if record[1] != check.name and not record[1].endswith("." + check.name):
            continue
        end = records[index + 1].start() if index + 1 < len(records) else len(output)
        errors = re.findall(r"(?:^|\n)FAIL \(([^)\n]+)\)(?=\n|$)", output[record.end():end])
        assertion = bool(errors and re.fullmatch(r"TestExpected\w*|TestUnexpectedResult", errors[-1]))
    if named_failure and assertion and result.get("assertion", {}).get("returncode") == 1:
        return "behavioral-kill"
    return "unclassified-failure"


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def run(source, output, selected, timeout):
    source, output = source.resolve(), output.resolve()
    if output.exists():
        raise ValueError("use a fresh evidence directory; previous failures are never overwritten")
    output.mkdir(parents=True)
    paths = tracked(source)
    original = manifest(source, paths)
    write_json(output / "source.json", original)
    environment = dict(os.environ)
    environment["ZIG_LOCAL_PKG_DIR"] = str(Path(environment.get("ZIG_LOCAL_PKG_DIR", source / "zig-pkg")).resolve())
    zig = Path(shutil.which("zig") or "missing-zig").resolve()
    report = {"revision": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=source, text=True).strip(),
              "tracked_diff": subprocess.check_output(["git", "diff", "HEAD", "--stat"], cwd=source, text=True),
              "platform": platform.platform(), "zig_sha256": sha(zig),
              "source_manifest_sha256": sha(output / "source.json"),
              "baseline": [], "mutations": [], "tree_unchanged": False}
    report_path = output / "report.json"
    low, high = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (min(low, 256), high))
    report["nofile_soft"] = resource.getrlimit(resource.RLIMIT_NOFILE)[0]
    try:
        with tempfile.TemporaryDirectory(prefix="rui-mutations-") as temporary:
            scratch = Path(temporary)
            environment["ZIG_LOCAL_CACHE_DIR"] = str(scratch / "cache")
            checks = list(dict.fromkeys(mutation.check for mutation in selected))
            baseline = scratch / "baseline"
            copy_source(source, baseline, paths)
            if manifest(baseline, paths) != original:
                raise ValueError("baseline source identity mismatch")
            for index, check in enumerate(checks):
                if manifest(baseline, paths) != original:
                    raise ValueError("baseline source changed before execution")
                log = output / f"baseline-{index}.log"
                result = run_check(check, baseline, log, timeout, environment)
                after = manifest(baseline, paths)
                result["source_unchanged"] = after == original
                if not result["source_unchanged"]:
                    write_json(output / f"baseline-{index}.source-after.json", after)
                    result["outcome"] = "source-drift"
                result.update(check=dataclasses.asdict(check))
                report["baseline"].append(result)
                write_json(report_path, report)
                if result["outcome"] != "passed":
                    raise RuntimeError(f"unchanged baseline failed: {check.name}: {result['outcome']}")
            for mutation in selected:
                isolated = scratch / mutation.name
                copy_source(source, isolated, paths)
                if manifest(isolated, paths) != original:
                    raise ValueError("mutant source identity mismatch before mutation")
                patch = apply(isolated, mutation)
                (output / f"{mutation.name}.patch").write_text(patch)
                expected = {**original, mutation.path: manifest(isolated, [Path(mutation.path)])[mutation.path]}
                if manifest(isolated, paths) != expected:
                    raise ValueError("mutation changed files outside its declared protection")
                log = output / f"{mutation.name}.log"
                result = run_check(mutation.check, isolated, log, timeout, environment)
                after = manifest(isolated, paths)
                result["source_unchanged"] = after == expected
                if not result["source_unchanged"]:
                    write_json(output / f"{mutation.name}.source-after.json", after)
                    result["outcome"] = "source-drift"
                outcome = result["outcome"]
                result.update(mutation=dataclasses.asdict(mutation), outcome="survived-gap" if outcome == "passed" else outcome)
                report["mutations"].append(result)
                write_json(report_path, report)
                print(f"{mutation.name}: {result['outcome']}", flush=True)
    finally:
        resource.setrlimit(resource.RLIMIT_NOFILE, (low, high))
        report["tree_unchanged"] = manifest(source, paths) == original and tracked(source) == paths
        write_json(report_path, report)
    return report["tree_unchanged"] and len(report["mutations"]) == len(selected) and all(
        row["outcome"] == "behavioral-kill" for row in report["mutations"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--mutation", action="append", choices=[m.name for m in MUTATIONS])
    parser.add_argument("--target", choices=sorted({m.check.target for m in MUTATIONS}),
                        help="Run one check family; omitted means every protection")
    parser.add_argument("--timeout", type=int, default=600, help="per build plus direct assertion; timeout never counts as a kill")
    args = parser.parse_args()
    selected = [m for m in MUTATIONS if (args.mutation is None or m.name in args.mutation) and
                (args.target is None or m.check.target == args.target)]
    if not selected:
        parser.error("no protections match --target and --mutation")
    try:
        return 0 if run(args.source, args.output, selected, args.timeout) else 1
    except (OSError, ValueError, RuntimeError) as error:
        print(f"renderer mutation gate failed: {error}", flush=True)
        return 1
    finally:
        report = args.output.resolve() / "report.json"
        if report.is_file():
            print(f"Evidence: {report} (logs beside it). Keep this attempt; "
                  "any rerun requires a fresh --output directory.", flush=True)
        else:
            print("No report was created. Use a fresh --output directory.", flush=True)


if __name__ == "__main__":
    raise SystemExit(main())
