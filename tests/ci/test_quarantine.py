from contextlib import redirect_stdout
from datetime import date, timedelta
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import native_runtime
import quarantine
import run_selected
from report_issue import fixtures

ROOT = Path(__file__).resolve().parents[2]
CODEX = "tests/integration/codex_h2_integration.py"
FLAKE = dict(
    signature=f'{CODEX}: assert "transport reactor initialization failure: HttpsProxySchemeUnsupported" '
              'in required.stderr, required raised AssertionError',
    path=CODEX, issue=1093, owner="DivyanshGolyan", added="2026-11-09", expires="2026-11-23")
FLAKY_RUN = f"""\
Traceback (most recent call last):
  File "/home/runner/work/rui/rui/{CODEX}", line 449, in <module>
    catalog_unusable_proxy_run()
  File "/home/runner/work/rui/rui/{CODEX}", line 365, in catalog_unusable_proxy_run
    assert "transport reactor initialization failure: HttpsProxySchemeUnsupported" in required.stderr, required
AssertionError: CompletedProcess(args=['rui'], returncode=1, stderr='[internal_unexpected]')
error: process exited with code 1
failed command: python3 /home/runner/work/rui/rui/{CODEX} ./.zig-cache/o/ci-compiled/rui-release-safe
"""
OTHER_FIXTURE = """\
Traceback (most recent call last):
  File "/home/runner/work/rui/rui/tests/integration/transport_h2_integration.py", line 80, in <module>
    assert reply.status == 200, reply
AssertionError: 503
error: process exited with code 1
failed command: python3 /home/runner/work/rui/rui/tests/integration/transport_h2_integration.py ./rui
"""
SILENT_GATE = """\
error: process exited with code 1
failed command: ./.zig-cache/o/abc/frame-gate
"""
ZIG_TEST = """\
3/40 h2.test.settings ack...FAIL (TestUnexpectedResult)
error: process exited with code 1
failed command: ./.zig-cache/o/abc/test-http
"""
WRAPPER = "error: process exited with code 1\nfailed command: sh tests/integration/check.sh ./rui\n"
IMAGE = "tests/integration/read_image_integration.py"
RESTORATION = "tests/integration/terminal_restoration_integration.py"


def failed_case(case, path):
    return (f"{case} failed: exit=1\nTraceback (most recent call last):\n"
            f'  File "{ROOT / path}", line 2, in <module>\n'
            "    assert ready\nAssertionError\n")


def assertion_entry(path):
    return dict(FLAKE, path=path, signature=f"{path}: assert ready raised AssertionError")


def summary(failed, total=4):
    return f"Build Summary: {total - failed}/{total} steps succeeded ({failed} failed)\n"


def listed(output, day="2026-11-10", flakes=(FLAKE,)):
    return quarantine.listed(output, list(flakes), day, fixtures())


class ListTest(unittest.TestCase):
    def test_the_committed_list_is_valid(self):
        self.assertEqual(quarantine.problems(quarantine.entries(), ROOT), [])

    def test_each_rule_rejects_its_violation(self):
        cases = {
            "an owner": dict(FLAKE, owner=""),
            "an issue": dict(FLAKE, issue=None),
            "a window over 14 days": dict(FLAKE, expires="2026-11-24"),
            "an expiry after it was added": dict(FLAKE, expires="2026-11-09"),
            "ISO dates": dict(FLAKE, expires="next week"),
            "a strict path (recovery)": dict(FLAKE, path="tests/integration/bash_integration.py",
                                             signature="tests/integration/bash_integration.py: x raised E"),
            "an upgrade test": dict(FLAKE, path="tests/integration/upgrade_integration.py",
                                    signature="tests/integration/upgrade_integration.py: x raised E"),
            "a Store unit test": dict(FLAKE, path="src/store/tests.zig", signature="zig test 'store x' failed (E)"),
            "a Store test named outside src/store": dict(FLAKE, path="src/tests.zig",
                                                         signature="zig test 'store.tests.x' failed (E)"),
            "a Store test whose name has apostrophes": dict(FLAKE, path="src/start_report.zig", signature=(
                "zig test 'start_report.test.a launched Host's start failure is refused with its Store's "
                "codes only' failed (TestUnexpectedResult)")),
            "a crashed Store test": dict(FLAKE, path="src/tests.zig",
                                         signature="zig test 'store.tests.x' terminated with signal SIGABRT"),
            "a Store fixture": dict(FLAKE, path="tests/integration/store_rounds_cases.py",
                                    signature="tests/integration/store_rounds_cases.py: x raised E"),
            "the fixture's path first": dict(FLAKE, signature="assert x raised AssertionError"),
            "an existing file": dict(FLAKE, path="tests/integration/gone.py",
                                     signature="tests/integration/gone.py: x raised E"),
            "exactly the six fields": dict(FLAKE, reason="flaky"),
        }
        for rule, entry in cases.items():
            with self.subTest(rule):
                self.assertNotEqual(quarantine.problems([entry], ROOT), [])
        self.assertNotEqual(quarantine.problems([FLAKE, FLAKE], ROOT), [], "a signature is listed once")
        self.assertEqual(quarantine.problems([FLAKE], ROOT), [])

    def test_a_fixture_exit_without_a_traceback_is_not_a_listable_signature(self):
        for path in (CODEX, IMAGE):
            with self.subTest(path):
                fallback = dict(assertion_entry(path), signature=f"{path}: exit without a parsed traceback")
                self.assertNotEqual(quarantine.problems([fallback], ROOT), [])
                self.assertEqual(quarantine.problems([assertion_entry(path)], ROOT), [])

    def test_a_failing_line_that_mentions_a_store_does_not_make_a_store_test(self):
        entry = dict(FLAKE, path=RESTORATION, signature=f'{RESTORATION}: caller = spawn([str(fixture.RUI), '
                     '"session", "resume", "--store", str(store), "--", session]) raised PermissionError')
        self.assertEqual(quarantine.problems([entry], ROOT), [])


class ListedTest(unittest.TestCase):
    def test_a_run_failing_only_on_a_listed_signature_is_a_listed_flake(self):
        self.assertEqual(listed(FLAKY_RUN + summary(1)), [FLAKE])

    def test_checked_native_failures_keep_the_same_quarantine_scope(self):
        checked = FLAKY_RUN.replace('error: process exited with code 1',
                                   'error: process exited with code 1 (expected exited with code 0)')
        self.assertEqual(listed(checked + summary(1)), [FLAKE])
        self.assertEqual(listed(checked + OTHER_FIXTURE + summary(2)), [])

    def test_any_other_failure_in_the_batch_keeps_it_red(self):
        for name, output in (("another fixture", FLAKY_RUN + OTHER_FIXTURE + summary(2)),
                             ("a Zig test", FLAKY_RUN + ZIG_TEST + summary(2)),
                             ("a gate failing without a parsed cause", FLAKY_RUN + SILENT_GATE + summary(2)),
                             ("a failed step without a command, such as a compile error", FLAKY_RUN + summary(2)),
                             ("no build summary", FLAKY_RUN)):
            with self.subTest(name):
                self.assertEqual(listed(output), [])
        self.assertEqual(listed(OTHER_FIXTURE + summary(1)), [])

    def test_each_failed_command_needs_its_own_evidence(self):
        image = failed_case("read-image", IMAGE)
        both = image + failed_case("terminal-restoration", RESTORATION)
        flakes = [FLAKE, assertion_entry(IMAGE), assertion_entry(RESTORATION)]
        silent = f"error: process exited with code 1\nfailed command: python3 {CODEX} ./rui\n"
        for name, log in (("silent wrapper", FLAKY_RUN + WRAPPER),
                          ("silent direct fixture", FLAKY_RUN + silent),
                          ("silent first wrapper", WRAPPER + image + WRAPPER),
                          ("two cases in one wrapper", both + WRAPPER + WRAPPER),
                          ("only passed cases", FLAKY_RUN + "read-image passed: exit=0\n" + WRAPPER),
                          ("unknown case", FLAKY_RUN + "unknown failed: exit=1\n" + WRAPPER),
                          ("record outside a wrapper", FLAKY_RUN + WRAPPER + image),
                          ("record after a complete batch", FLAKY_RUN + image + WRAPPER + image)):
            with self.subTest(name):
                self.assertEqual(listed(log + summary(2), flakes=flakes), [])
        self.assertEqual(listed(both + WRAPPER + summary(1), flakes=flakes), flakes[1:])
        self.assertEqual(listed(both + WRAPPER + summary(1), flakes=flakes[:2]), [])
        self.assertEqual(listed(FLAKY_RUN * 2 + summary(2)), [FLAKE])
        self.assertCountEqual(listed(FLAKY_RUN + image + WRAPPER + summary(2), flakes=flakes), flakes[:2])
        repeated = (image + WRAPPER) * 2
        self.assertEqual(listed(repeated + summary(2), flakes=flakes), [assertion_entry(IMAGE)])
        self.assertEqual(listed(repeated + summary(1), flakes=flakes), [])
        self.assertEqual(listed(repeated + summary(3), flakes=flakes), [])

    def test_every_independent_failure_in_one_command_must_be_listed(self):
        path = "tests/integration/mysql_loss_integration.py"
        before, commit = [dict(FLAKE, path=path, signature=f"{path}: assert {name} raised AssertionError")
                          for name in ("before", "commit")]
        command = f"error: process exited with code 1\nfailed command: python3 {path} --rui 2 ./rui\n"

        def failure(name):
            return (f'Traceback (most recent call last):\n  File "/w/{path}", line 5, in run_case\n'
                    f"    assert {name}\nAssertionError\nFAIL 2 {name}\n")

        for first, second in (("before", "commit"), ("commit", "before")):
            with self.subTest(first):
                log = failure(first) + failure(second) + command + summary(1)
                self.assertEqual(listed(log, flakes=[commit]), [])
                self.assertCountEqual(listed(log, flakes=[before, commit]), [before, commit])
        self.assertEqual(listed(failure("commit") * 2 + command + summary(1), flakes=[commit]), [commit])
        for missing in ("FAIL 2 before\n", "AssertionError: no stack\nFAIL 2 before\n"):
            for output in (missing + failure("commit"), failure("commit") + missing):
                with self.subTest(output):
                    self.assertEqual(listed(output + command + summary(1), flakes=[commit]), [])

    def test_an_unparsed_failure_beside_a_listed_assertion_still_blocks(self):
        record = "read-image failed: exit=1\n"
        parsed = failed_case("read-image", IMAGE).removeprefix(record)
        for incomplete in (parsed.replace("    assert ready\n", ""), "Traceback (most recent call last):\n"):
            for output in (parsed + incomplete, incomplete + parsed):
                with self.subTest(output):
                    self.assertEqual(listed(record + output + WRAPPER + summary(1), flakes=[assertion_entry(IMAGE)]), [])

    def test_a_failed_command_must_name_the_listed_script_or_the_check_driver(self):
        fixture = Path(CODEX)
        for command in (f"tests/integration/host_process.py exec python3 {CODEX}",
                        fixture.parent / "subdir" / ".." / fixture.name):
            with self.subTest(command):
                log = FLAKY_RUN.replace(f"failed command: python3 /home/runner/work/rui/rui/{CODEX}",
                                        f"failed command: python3 {command}")
                self.assertEqual(listed(log + summary(1)), [])
        unrelated = WRAPPER.replace("check.sh", "othercheck.sh")
        self.assertEqual(listed(failed_case("read-image", IMAGE) + unrelated + summary(1),
                                flakes=[assertion_entry(IMAGE)]), [])

    def test_an_exception_without_a_raising_line_cannot_be_listed(self):
        log = (f'Traceback (most recent call last):\n  File "/w/{IMAGE}", line 2, in main\nAssertionError\n'
               f'error: process exited with code 1\nfailed command: python3 {IMAGE} ./rui\n')
        incomplete = dict(FLAKE, path=IMAGE, signature=f"{IMAGE}:  raised AssertionError")
        self.assertEqual(listed(log + summary(1), flakes=[incomplete]), [])
        self.assertNotEqual(quarantine.problems([incomplete], ROOT), [])

    def test_listing_fallback_text_cannot_explain_a_failed_command_or_case(self):
        direct = f"error: process exited with code 1\nfailed command: python3 {IMAGE} ./rui\n"
        record = "read-image failed: exit=1\n"
        fallback = dict(assertion_entry(IMAGE), signature=f"{IMAGE}: exit without a parsed traceback")
        flakes = [FLAKE, fallback, assertion_entry(RESTORATION)]
        partial = failed_case("terminal-restoration", RESTORATION) + record
        for log in (direct, record + WRAPPER, partial + WRAPPER):
            with self.subTest(log):
                self.assertEqual(listed(log + summary(1), flakes=flakes), [])
                self.assertEqual(listed(FLAKY_RUN + log + summary(2), flakes=flakes), [])

    def test_a_listing_counts_only_from_its_first_to_its_last_day(self):
        self.assertEqual(listed(FLAKY_RUN + summary(1), day="2026-11-23"), [FLAKE])
        self.assertEqual(listed(FLAKY_RUN + summary(1), day="2026-11-24"), [], "expired: blocks again")
        self.assertEqual(listed(FLAKY_RUN + summary(1), day="2026-11-08"), [])


class RunSelectedTest(unittest.TestCase):

    def verdict(self, mode, *runs):
        code, calls, _ = self.selected(mode, runs, '["codex-h2-integration"]')
        return code, len(calls)

    def selected(self, mode, runs, targets):
        runs = list(runs)
        calls = []

        def execute(batch, artifacts, *, in_place=False, build_options=(), process_phase=None):
            self.assertFalse(in_place)
            calls.append(batch)
            return runs.pop(0)

        with tempfile.TemporaryDirectory() as scratch, \
                patch.dict(os.environ, GITHUB_STEP_SUMMARY=str(Path(scratch, "summary")), RUNNER_TEMP=scratch), \
                patch.object(run_selected, "execute", execute), \
                patch.object(quarantine, "entries", return_value=[FLAKE]), \
                patch.object(quarantine, "today", return_value="2026-11-10"), \
                patch.object(sys, "argv", ["run_selected.py", targets, "--quarantine", mode]), \
                redirect_stdout(io.StringIO()) as output:
            try:
                run_selected.main()
                code = 0
            except SystemExit as exit:
                code = exit.code
            summary = Path(scratch, "summary").read_text() if Path(scratch, "summary").exists() else ""
        return code, calls, output.getvalue() + summary

    FLAKY = (1, FLAKY_RUN + summary(1))
    PASS = (0, "")
    REAL = (1, OTHER_FIXTURE + summary(1))

    def test_admission_reruns_a_listed_flake_and_does_not_block_on_it(self):
        self.assertEqual(self.verdict("admission", self.FLAKY, self.PASS), (0, 2))
        self.assertEqual(self.verdict("admission", self.FLAKY, self.FLAKY), (0, 2))
        self.assertEqual(self.verdict("admission", self.FLAKY, self.REAL), (1, 2))

    def test_promotion_blocks_only_on_two_consecutive_failures(self):
        self.assertEqual(self.verdict("promotion", self.FLAKY, self.PASS), (0, 2))
        self.assertEqual(self.verdict("promotion", self.FLAKY, self.FLAKY), (1, 2))

    def test_a_real_failure_or_a_strict_change_never_reruns(self):
        self.assertEqual(self.verdict("admission", self.REAL), (1, 1))
        self.assertEqual(self.verdict("off", self.FLAKY), (1, 1))

    def test_an_unexplained_peer_blocks_quarantine_on_either_attempt(self):
        mixed = (1, FLAKY_RUN + WRAPPER + summary(2))
        for mode, runs, expected in (("promotion", (mixed, self.PASS), (1, 1)),
                                     ("admission", (self.FLAKY, mixed), (1, 2))):
            with self.subTest(mode):
                self.assertEqual(self.verdict(mode, *runs), expected)

    def test_runtime_and_build_runner_apply_the_same_promotion_quarantine(self):
        today = date.fromisoformat(quarantine.today())
        flake = dict(assertion_entry(IMAGE), added=(today - timedelta(days=1)).isoformat(),
                     expires=(today + timedelta(days=1)).isoformat())
        actor = native_runtime.FIXTURES + native_runtime.compiled.RELEASE_EXECUTABLE

        listed_failure = failed_case("read-image", IMAGE)
        unlisted_failure = failed_case("terminal-restoration", RESTORATION)
        for log, attempts in (("read-image passed: exit=0\n", 1), (listed_failure, 2),
                              (unlisted_failure, 1), (listed_failure + unlisted_failure, 1)):
            status = int("failed: exit=" in log)
            for label in ("build", "runtime"):
                with self.subTest(log=log.splitlines()[0], runner=label), tempfile.TemporaryDirectory() as scratch:
                    directory = Path(scratch)
                    shutil.copy2(quarantine.__file__, directory / "quarantine.py")
                    (directory / "quarantine.json").write_text(json.dumps({"flakes": [flake]}))
                    plan = directory / native_runtime.PLAN
                    path = "tests/integration/check.sh"
                    argv = [sys.executable, "-c", f"print({log!r}, end=''); raise SystemExit({status})", path, actor]
                    plan.write_text(json.dumps({"callers": [
                        dict(id=0, dependencies=[], test_protocol=False, argv=[sys.executable, "-c", "pass"]),
                        dict(id=1, dependencies=[0], test_protocol=False, argv=argv),
                    ]}))
                    build_log = log
                    if status:
                        build_log += f"error: process exited with code 1\nfailed command: sh {path}\n" + summary(1)
                    zig = directory / "zig"
                    (directory / "stock-run.log").write_text(build_log)
                    zig.write_text(f'#!/bin/sh\ncat "$(dirname "$0")/stock-run.log"\nexit {status}\n')
                    zig.chmod(0o755)
                    cli = [sys.executable, "-B", "-m", "run_selected", '["check-full"]',
                           "--check-part", "callers", "--quarantine", "promotion"]
                    if label == "runtime":
                        cli += ["--ci-artifacts", scratch, "--runtime-plan", str(plan)]
                    environment = dict(os.environ, PATH=f"{scratch}{os.pathsep}{os.environ['PATH']}", RUNNER_TEMP=scratch,
                                       PYTHONPATH=os.pathsep.join((scratch, str(ROOT / "tests/ci"))),
                                       GITHUB_STEP_SUMMARY=str(directory / "summary"),
                                       RUI_FAILURE_ARTIFACTS=str(directory / "failures"))
                    result = subprocess.run(cli, cwd=ROOT, env=environment, capture_output=True, text=True)
                    self.assertEqual(result.returncode, status, result.stderr)
                    self.assertEqual(result.stdout.count("Executing: "), attempts, result.stdout)
                    self.assertEqual("rerunning it once" in result.stdout, attempts == 2)

    def test_the_first_red_batch_stops_the_rest_and_names_every_target_not_run(self):
        targets = '["host-launch-integration", "host-stop-integration", "test-native", "upgrade-integration"]'
        batches = [["host-stop-integration", "test-native"], ["host-launch-integration"], ["upgrade-integration"]]
        for failing, not_run in ((0, "Not run after that failure: host-launch-integration, upgrade-integration."),
                                 (1, "Not run after that failure: upgrade-integration."),
                                 (2, None)):
            with self.subTest(failing=failing):
                code, calls, report = self.selected("admission", [self.PASS] * failing + [self.REAL], targets)
                self.assertEqual(code, 1)
                self.assertEqual(calls, batches[:failing + 1])
                self.assertEqual(report.count("Not run after that failure"), 2 if not_run else 0)
                if not_run:
                    self.assertIn(not_run, report)

if __name__ == "__main__":
    unittest.main()
