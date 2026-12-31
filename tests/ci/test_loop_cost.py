import contextlib
import errno
import json
import os
import re
import signal
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

import loop_cost

BENCH = loop_cost.PROFILES["bench"]

GENERATOR_STUB = f"""#!{sys.executable}
import hashlib, json, sys
from pathlib import Path

plan = Path(sys.argv[sys.argv.index("--plan") + 1])
digest = hashlib.sha256((plan / "plan.json").read_bytes() + (plan / "steps.ndjson").read_bytes()).hexdigest()
print(json.dumps({{"type": "listening", "url": "https://127.0.0.1:9", "ca_file": "/dev/null",
                  "plan_digest": digest, "harness_digest": "stub"}}), flush=True)
"""


def run(engine="mysql", loop_s=4.0, server_ms=400.0, calls=100, **extra):
    result = {"engine": engine, "agents": 25, "turns": 1, "calls": calls, "elapsed_s": 10.0,
              "loop_cpu_s": loop_s / 10, "host_cpu_s": loop_s / 5}
    if engine == "mysql":
        result["server"] = {"statements": 1200, "cpu_ms": server_ms, "wait_ms": server_ms * 1.2}
    return result | extra


class ProfileTest(unittest.TestCase):
    def test_profiles_size_replies_and_tool_output(self):
        for name, profile in loop_cost.PROFILES.items():
            with self.subTest(profile=name):
                self.assertGreater(profile.reply_bytes, 0)
                self.assertIn(f"sleep {loop_cost.TOOL_SLEEP_S};", profile.command)
        real = loop_cost.PROFILES["real"]
        self.assertIn(f"head -c {real.output_bytes}", real.command)


class CostTest(unittest.TestCase):
    def test_mysql_latency_splits_elapsed_time_and_replaces_only_the_commit_timer(self):
        cost = {"query_ms": 8000, "commit_ms": 100, "inline_commits": 5,
                "round_trips": 500, "sql_bytes": 12300, "calls_per_committed_group": [25, 50, 25]}
        local = run(mysql_cost=cost, commits=100, added_rtt_ms=0)
        delayed = local | {"added_rtt_ms": 0.5}
        row = loop_cost.per_call(delayed)
        self.assertEqual(row["outside_queries_ms_per_call"], 20)
        self.assertEqual(row["query_gap_ms_per_call"], 75.2)
        self.assertEqual(row["modeled_3ms_commit_ms_per_call"], 102)
        self.assertNotIn("modeled_3ms_commit_ms_per_call", loop_cost.per_call(local))
        for other in (local, run(), delayed | {"added_rtt_ms": 1}):
            with self.assertRaisesRegex(ValueError, "workload"):
                loop_cost.compare([delayed], [other])

    def test_compare_reports_commit_causes_only_for_fully_measured_sides(self):
        cost = {"query_ms": 8000, "commit_ms": 100, "inline_commits": 5,
                "round_trips": 500, "sql_bytes": 12300, "calls_per_committed_group": [25, 50, 25]}
        legacy = run(mysql_cost=cost, commits=100, added_rtt_ms=0.5)

        def measured(count):
            causes = {"queue_observation": count, "group_idle": 100 - count}
            return legacy | {"mysql_cost": cost | {"commit_causes": causes}}

        current = [measured(20), measured(40)]
        key = "commit_queue_observation_per_call"
        for base, head, expected in (([legacy], current, ["n/a", "0.3", "n/a"]),
                                     (current, [legacy], ["0.3", "n/a", "n/a"]),
                                     ([legacy, measured(0)], current, ["n/a", "0.3", "n/a"]),
                                     (current, [measured(0)], ["0.3", "0", "-100.0%"]),
                                     ([legacy], [legacy], None)):
            with self.subTest(expected=expected):
                report = loop_cost.compare(base, head)
                self.assertEqual(report.regressed, [])
                rows = [line.split()[1:] for line in report.lines if line.startswith(key)]
                self.assertEqual(rows, [] if expected is None else [expected])

    def test_loop_is_the_busiest_thread(self):
        self.assertEqual(loop_cost.loop_thread({"10": 0.5, "12": 3.25, "13": 1.0}), ("12", 3.25))

    def test_server_cost_is_the_runs_difference(self):
        before = loop_cost.digest_totals("100\t2000000000\t5000000000\n")
        after = loop_cost.digest_totals("1300\t402000000000\t485000000000\n")
        self.assertEqual(loop_cost.server_delta(before, after), {"statements": 1200, "cpu_ms": 400.0, "wait_ms": 480.0})

    def test_per_call_divides_by_model_calls(self):
        self.assertEqual(loop_cost.per_call(run()), {
            "calls": 100, "elapsed_s": 10.0, "calls_per_s": 10.0, "loop_ms_per_call": 4.0, "host_ms_per_call": 8.0,
            "connection_ms_per_call": 100.0, "server_cpu_ms_per_call": 4.0, "server_wait_ms_per_call": 4.8, "statements_per_call": 12.0})
        self.assertNotIn("server_cpu_ms_per_call", loop_cost.per_call(run("sqlite")))

    def test_per_call_splits_server_cpu_by_target_list_and_counts_commits(self):
        row = loop_cost.per_call(run(off_list={"statements": 500, "cpu_ms": 300.0, "top": []}, commits=150))
        self.assertEqual((row["off_list_cpu_ms_per_call"], row["on_list_cpu_ms_per_call"], row["commits_per_call"]),
                         (3.0, 1.0, 1.5))

    def test_compare_gates_loop_server_cpu_and_connection_time(self):
        for head, regressed in (({}, []), ({"loop_s": 4.39}, []), ({"loop_s": 4.5}, ["loop_ms_per_call"]),
                                ({"server_ms": 500.0}, ["server_cpu_ms_per_call"]), ({"elapsed_s": 10.9}, []),
                                ({"elapsed_s": 30.0}, ["connection_ms_per_call"])):
            with self.subTest(head=head):
                self.assertEqual(loop_cost.compare([run()], [run(**head)]).regressed, regressed)
        self.assertEqual(loop_cost.compare([run("sqlite")], [run("sqlite", elapsed_s=30.0)]).regressed, [])

    def test_compare_allows_exactly_ten_percent_growth_in_per_call_times(self):
        times = ["loop_ms_per_call", "connection_ms_per_call", "server_cpu_ms_per_call"]
        for seconds, ms, expected in ((0.4399, 439.9, []), (0.44, 440, []), (0.4401, 440.1, times), (0.44001, 440.01, times)):
            with self.subTest(seconds=seconds):
                head = run(loop_cpu_s=seconds, elapsed_s=seconds, server_ms=ms)
                self.assertEqual(loop_cost.compare([run(elapsed_s=0.4)], [head]).regressed, expected)

    def test_compare_only_skips_relative_growth_at_a_zero_baseline(self):
        for base, expected in ((0, []), (0.00001, ["loop_ms_per_call"])):
            with self.subTest(base=base):
                self.assertEqual(loop_cost.compare([run(loop_cpu_s=base)], [run(loop_cpu_s=0.000012)]).regressed, expected)

    def test_compare_allows_half_a_statement_per_call_after_excluding_plumbing(self):
        for count, expected in ((900, []), (1200, []), (1240, []), (1249, []), (1250, []),
                                (1251, ["statements_per_call"]), (1260, ["statements_per_call"])):
            with self.subTest(count=count):
                head = run(plumbing=20)
                head["server"]["statements"] = count + 20
                self.assertEqual(loop_cost.compare([run()], [head]).regressed, expected)

    def test_per_call_summary_rounds_only_for_display(self):
        head = run(off_list={"statements": 51, "cpu_ms": 0}, loop_cpu_s=0.44001)
        row = json.loads(json.dumps(loop_cost.per_call(head)))
        self.assertEqual((row["off_list_statements_per_call"], row["loop_ms_per_call"]), (0.5, 4.4))
        report = loop_cost.compare([run(off_list={"statements": 0, "cpu_ms": 0})], [head])
        self.assertEqual(report.regressed, ["loop_ms_per_call", "off_list_statements_per_call"])
        self.assertTrue(any(line.startswith("off_list_statements_per_call") and "0.51" in line for line in report.lines))

    def test_compare_separates_wide_and_missing_values_under_their_headings(self):
        def sample(count):
            off_list = None if count is None else {"statements": count, "cpu_ms": 0}
            return run(calls=24000, off_list=off_list)

        def column_ends(line):
            return [field.end() for field in re.finditer(r"\S+", line)][1:4]

        for base, head, expected in ((1, 2, ["4.16667e-05", "8.33333e-05", "+100.0%"]),
                                     (24, 264, ["0.001", "0.011", "+1000.0%"]),
                                     (None, 2, ["n/a", "8.33333e-05", "n/a"]),
                                     (1, None, ["4.16667e-05", "n/a", "n/a"]),
                                     (24, 36, ["0.001", "0.0015", "+50.0%"])):
            with self.subTest(base=base, head=head):
                lines = loop_cost.compare([sample(base)], [sample(head)]).lines
                row = next(line for line in lines if line.startswith("off_list_statements_per_call"))
                self.assertEqual(row.split()[1:4], expected)
                self.assertEqual(lines[1].split(), ["measure", "base", "head", "change"])
                for line in lines[2:]:
                    self.assertEqual(column_ends(line), column_ends(lines[1]), line)

    def test_compare_shows_the_target_beside_its_measures(self):
        lines = loop_cost.compare([run()], [run()]).lines
        self.assertTrue(any(line.startswith("statements_per_call") and line.endswith("target 24") for line in lines))
        self.assertTrue(any(line.startswith("connection_ms_per_call") and line.endswith("target 10") for line in lines))
        self.assertFalse(any(line.startswith("loop_ms_per_call") and "target" in line for line in lines))

    def test_compare_judges_medians(self):
        base = [run(loop_s=4.0), run(loop_s=4.1), run(loop_s=9.0)]
        head = [run(loop_s=4.2), run(loop_s=20.0), run(loop_s=4.3)]
        self.assertEqual(loop_cost.compare(base, head).regressed, [])

    def test_compare_refuses_runs_of_different_workloads(self):
        self.assertEqual(loop_cost.compare([run(), run()], [run(), run()]).regressed, [])
        for base, head in (([run("sqlite")], [run()]), ([run()], [run(agents=1000)]), ([run()], [run(turns=2)]),
                           ([run(), run(agents=1000)], [run()]), ([run()], [run(), run(turns=2)]),
                           ([run()], [run(profile="real")])):
            label = [loop_cost.workload(r) for r in base + head]
            with self.subTest(runs=label), self.assertRaises(ValueError):
                loop_cost.compare(base, head)


class TargetListTest(unittest.TestCase):
    def test_only_plain_target_statements_are_on_the_list(self):
        cases = (
            ("START TRANSACTION", True), ("COMMIT", True),
            ("UPDATE `store` SET `commit_seq` = IF ( `epoch` = ? AND `commit_seq` = ? , `commit_seq` + ?, ... ) WHERE `slot` = ?", True),
            ("SELECT `s` . `session_ref` , `state` . `detail` FROM SESSION `s` LEFT JOIN `session_state` `state` ON "
             "`state` . `session_ref` = `s` . `session_ref` WHERE `s` . `session_ref` IN (...)", True),
            ("INSERT INTO `conversation_entry` ( `session_ref` , `session_position` ) VALUES (...)", True),
            ("UPDATE `action_operation` SET `resolution_code` = ? WHERE `action_id` = ?", True),
            ("WITH `said` AS ( SELECT `m` . `session_ref` FROM `admission` `m` ) SELECT * FROM `said`", False),
            ("INSERT INTO `conversation_entry` ( `session_ref` ) SELECT `op` . `session_ref` FROM `model_call` `op`", False),
            ("UPDATE `session_state` SET `next_position` = `next_position` WHERE `session_ref` = ? AND "
             "( ( SELECT CASE WHEN COUNT ( * ) = ? THEN ? END FROM `content` `c` ) < ? )", False),
            ("SELECT `a` . `x` FROM `action_operation` `a` JOIN `model_call` `o` ON ? JOIN SESSION `s` ON ?", False),
            ("INSERT INTO `model_output_item` ( `operation_id` ) VALUES (...)", False),
            ("SELECT `content_id` FROM `content` WHERE `digest` IN (...)", False),
            ("SAVEPOINT `rui_write`", False), ("SELECT ?", False),
            ("CREATE TABLE `store` ( `slot` INT8 NOT NULL )", None), ("ALTER TABLE `turn` ADD COLUMN `x` INT8", None),
            ("SET @? = ? , @? = ?", None), ("SET @r1 = ?", None), ("PREPARE `s00ab` FROM ?", None),
            ("SET NAMES `utf8mb4` COLLATE `utf8mb4_0900_bin`", False), ("EXECUTE `s00ab` USING @`r1`", False))
        for statement, expected in cases:
            with self.subTest(statement=statement[:60]):
                self.assertIs(loop_cost.on_target_list(statement), expected)

    def test_off_list_sums_only_off_list_statements(self):
        digests = [{"count": 10, "cpu_ms": 1.0, "statement": "COMMIT"},
                   {"count": 30, "cpu_ms": 9.0, "statement": "WITH `x` AS ( SELECT ? ) SELECT * FROM `x`"},
                   {"count": 5, "cpu_ms": 2.0, "statement": "SAVEPOINT `rui_write`"},
                   {"count": 1, "cpu_ms": 4.0, "statement": "CREATE TABLE `t` ( `a` INT8 )"}]
        result = loop_cost.off_list(digests)
        self.assertEqual((result["statements"], result["cpu_ms"]), (35, 11.0))
        self.assertEqual([t["count"] for t in result["top"]], [30, 5])

    def test_commits_count_only_commit_digests(self):
        digests = [{"count": 10, "cpu_ms": 1.0, "statement": "COMMIT"},
                   {"count": 7, "cpu_ms": 1.0, "statement": "START TRANSACTION"},
                   {"count": 3, "cpu_ms": 1.0, "statement": "SELECT `commit_seq` FROM `store`"}]
        self.assertEqual(loop_cost.commits(digests), 10)

    def test_digests_cover_only_the_workload_interval(self):
        def sample(digest, n, cpu, elapsed, rows):
            return dict(digest=digest, count=n, cpu_ms=cpu, elapsed_ms=elapsed, rows_examined=rows,
                        statement='SELECT `shared_truncated_prefix`')

        setup = sample('a', 3, 1.5, 2, 10)
        before = [setup, sample('b', 2, .5, 1, 5)]
        new = sample('c', 4, 3, 4, 12)
        after = [setup, sample('b', 12, 2.5, 8, 9), new]
        self.assertEqual(loop_cost.digests_delta(before, after), [sample('b', 10, 2, 7, 4), new])

    def test_compare_allows_half_an_off_list_statement_per_call(self):
        def counted(off, calls=100):
            return run(calls=calls, off_list={"statements": off, "cpu_ms": 100.0, "top": []})

        for head, regressed in ((1200, []), (1230, []), (1250, []), (1251, ["off_list_statements_per_call"]),
                                (1300, ["off_list_statements_per_call"]), (900, [])):
            with self.subTest(head=head):
                self.assertEqual(loop_cost.compare([counted(1200)], [counted(head)]).regressed, regressed)

        base = [counted(1, 3), counted(1, 5)]
        for count, expected in ((600, []), (601, ["off_list_statements_per_call"])):
            with self.subTest(count=count):
                head = [counted(1, 3), counted(count, 500)]
                self.assertEqual(loop_cost.compare(base, head).regressed, expected)


class HostMemoryTest(unittest.TestCase):
    def series(self, *readings):
        observations = iter(readings)
        ticks = iter([False] * (len(readings) - 1) + [True])

        def read():
            value = next(observations)
            if isinstance(value, Exception):
                raise value
            return value

        return loop_cost.measure_memory(read, lambda interval: next(ticks))

    def test_memory_includes_every_interval_and_a_distinct_final_read(self):
        self.assertEqual(self.series(3000, 5000, 4000), {"peak": 5000, "end": 4000})
        self.assertEqual(self.series(3000, 6000), {"peak": 6000, "end": 6000})
        self.assertEqual(self.series(7000), {"peak": 7000, "end": 7000})

    def test_missing_required_read_invalidates_the_entire_peak_with_its_cause(self):
        failure = PermissionError("smaps denied")
        for readings in ((failure, 6000), (6000, failure, 7000), (6000, failure),
                         (6000, failure, ValueError("no metric")), (ValueError("no metric"),)):
            with self.subTest(readings=readings):
                with self.assertRaises(ValueError) as failed:
                    self.series(*readings)
                self.assertIs(failed.exception.__cause__, next(r for r in readings if isinstance(r, Exception)))

    def test_per_call_carries_the_peak_only_when_the_run_measured_it(self):
        self.assertEqual(loop_cost.per_call(run(host_private_dirty_kib={"peak": 10000, "end": 9000}))["host_private_dirty_peak_kib"],
                         10000)
        self.assertNotIn("host_private_dirty_peak_kib", loop_cost.per_call(run()))

    def test_compare_shows_the_peak_without_gating_it(self):
        base = [run(host_private_dirty_kib={"peak": 10000, "end": 9000})]
        head = [run(host_private_dirty_kib={"peak": 20000, "end": 9000}),
                run(host_private_dirty_kib={"peak": 14000, "end": 9000})]
        report = loop_cost.compare(base, head)
        self.assertEqual(report.regressed, [])
        rows = [line.split() for line in report.lines if line.startswith("host_private_dirty_peak_kib")]
        self.assertEqual(rows, [["host_private_dirty_peak_kib", "10000", "17000", "+70.0%"]])

    def test_compare_marks_an_older_file_without_the_peak_as_not_available(self):
        report = loop_cost.compare([run()], [run(host_private_dirty_kib={"peak": 17000, "end": 9000})])
        rows = [line.split() for line in report.lines if line.startswith("host_private_dirty_peak_kib")]
        self.assertEqual(rows, [["host_private_dirty_peak_kib", "n/a", "17000", "n/a"]])

    @unittest.skipUnless(os.path.exists("/proc/self/smaps_rollup"), "needs procfs smaps_rollup")
    def test_sampler_reads_a_live_host_and_fails_a_gone_one(self):
        def measure(pid):
            return loop_cost.measure_memory(lambda: loop_cost.smaps_rollup(pid, "Private_Dirty"), lambda _: True)

        self.assertGreater(measure(os.getpid())["peak"], 0)
        gone = subprocess.Popen([sys.executable, "-c", "pass"])
        gone.wait()
        with self.assertRaises(ValueError) as failed:
            measure(gone.pid)
        self.assertIsInstance(failed.exception.__cause__, FileNotFoundError)


@contextlib.contextmanager
def interrupt_at(function, event):
    def interrupt(frame, kind, arg):
        if kind == event and frame.f_code is function.__code__:
            raise KeyboardInterrupt(f"{function.__name__} interrupted")

    previous = sys.getprofile()
    try:
        sys.setprofile(interrupt)
        yield
    finally:
        sys.setprofile(previous)


def while_handling_failure(check):
    try:
        raise LookupError("earlier operation")
    except LookupError as earlier:
        check()
        assert not getattr(earlier, "__notes__", ())


class MeasurementWorkersTest(unittest.TestCase):
    def test_steady_window_requires_both_snapshots_and_keeps_the_failed_read(self):
        begun = {"begin_ns": 0, "end_ns": 0}
        for failed in (None, "begin", "end"):
            with self.subTest(failed=failed):
                points = iter(("begin", "end"))

                def snapshot():
                    point = next(points)
                    if point == failed:
                        raise OSError(f"{point} snapshot failed")
                    return point

                if failed:
                    with self.assertRaisesRegex(OSError, f"{failed} snapshot failed"):
                        loop_cost.sample_window(begun, snapshot, str)
                else:
                    drained, samples = loop_cost.sample_window(begun, snapshot, str)
                    self.assertEqual((drained, tuple(samples)), ("drained", ("begin", "end")))

    def test_generator_failure_waits_for_inflight_snapshot_and_keeps_both_errors(self):
        entered, release = threading.Event(), threading.Event()

        def snapshot():
            entered.set()
            self.assertTrue(release.wait(5))
            raise OSError("snapshot failed")

        def receive(message):
            self.assertTrue(entered.wait(5))
            release.set()
            raise AssertionError("generator departed")

        with self.assertRaisesRegex(AssertionError, "generator departed") as failure:
            loop_cost.sample_window({"begin_ns": 0, "end_ns": 0}, snapshot, receive)
        self.assertIn("snapshot failed", str(failure.exception.__notes__))

    def test_cancellation_after_the_first_snapshot_skips_the_pending_second_one(self):
        started = threading.Event()
        readings = []

        def snapshot():
            readings.append(threading.current_thread())
            started.set()

        def receive(message):
            self.assertTrue(started.wait(5))
            raise KeyboardInterrupt()

        begun = {"begin_ns": 0, "end_ns": time.monotonic_ns() + 60 * loop_cost.NS}
        with self.assertRaises(KeyboardInterrupt):
            loop_cost.sample_window(begun, snapshot, receive)
        self.assertEqual(len(readings), 1)
        self.assertFalse(readings[0].is_alive())

    def test_interrupted_launch_cancels_the_pending_window_before_return(self):
        before = set(threading.enumerate())
        readings = []
        pending = time.monotonic_ns() + 5 * loop_cost.NS
        with self.assertRaisesRegex(KeyboardInterrupt, "start interrupted"), interrupt_at(threading.Thread.start, "return"):
            loop_cost.sample_window({"begin_ns": pending, "end_ns": pending}, lambda: readings.append(1), str)
        self.assertEqual(set(threading.enumerate()) - before, set())
        self.assertEqual(readings, [])

    def test_failed_stop_closes_both_readers_while_the_writer_is_alive(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        child = self.enterContext(subprocess.Popen([sys.executable, "-c", "import signal; signal.pause()"],
                                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        self.addCleanup(child.kill)
        stdout, stderr = child.stdout, child.stderr
        rescue = threading.Timer(5, child.kill)
        self.addCleanup(rescue.cancel)
        rescue.start()
        before = set(threading.enumerate())
        with self.assertRaisesRegex(KeyboardInterrupt, "kill interrupted"), interrupt_at(subprocess.Popen.kill, "call"):
            with loop_cost.serving_host(lambda: (child, {}), root):
                pass
        self.assertEqual(set(threading.enumerate()) - before, set())
        self.assertIsNone(child.poll())
        self.assertTrue(stdout.closed and stderr.closed)

    def output(self, size):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        child = subprocess.Popen([sys.executable, "-c", f"import sys; sys.stdout.buffer.write(b'x' * {size}); "
                                  "sys.stderr.buffer.write(b'tail')"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.enterContext(child)
        self.addCleanup(child.kill)
        return root, child

    def test_a_retry_reports_host_disposal_and_preserves_both_reader_failures(self):
        class Diagnostics:
            def close(self):
                raise OSError("diagnostics failed")

        def failing_close(stream, name):
            close = stream.close

            def fail():
                close()
                raise OSError(f"{name} failed")

            stream.close = fail

        def check():
            root, child = self.output(0)
            child.rui_diagnostics = diagnostics
            failing_close(child.stdout, "stdout")
            failing_close(child.stderr, "stderr")
            first = "diagnostics" if diagnostics else "stderr"
            with self.assertRaisesRegex(OSError, f"{first} failed") as failure:
                with loop_cost.serving_host(lambda: (child, {}), root):
                    self.assertEqual(child.wait(timeout=5), 0)
            notes = str(getattr(failure.exception, "__notes__", ()))
            self.assertIn("stdout failed", notes)
            if diagnostics:
                self.assertIn("stderr failed", notes)

        for diagnostics in (None, Diagnostics()):
            with self.subTest(diagnostics=diagnostics):
                while_handling_failure(check)

    def test_host_output_reaches_both_files_before_return(self):
        root, child = self.output(1024 * 1024)
        with loop_cost.serving_host(lambda: (child, {}), root):
            self.assertEqual(child.wait(timeout=5), 0)
        self.assertEqual((root / "host.stdout").read_bytes(), b"x" * (1024 * 1024))
        self.assertEqual((root / "host.stderr").read_bytes(), b"tail")

    @unittest.skipUnless(Path("/dev/full").exists(), "needs /dev/full")
    def test_a_failed_sink_still_drains_the_host_and_reports_write_or_close_failure(self):
        for size in (1, 1024 * 1024):
            with self.subTest(size=size):
                root, child = self.output(size)
                (root / "host.stdout").symlink_to("/dev/full")
                with self.assertRaises(OSError) as failed:
                    with loop_cost.serving_host(lambda: (child, {}), root):
                        self.assertEqual(child.wait(timeout=5), 0)
                self.assertEqual(failed.exception.errno, errno.ENOSPC)
                self.assertEqual((root / "host.stderr").read_bytes(), b"tail")


class LoadgenTest(unittest.TestCase):
    def test_an_override_names_the_binary_without_building(self):
        self.assertEqual(loop_cost.loadgen_choice({"RUI_LOADGEN": "/opt/loadgen"}, "/usr/bin/go"),
                         ("binary", "/opt/loadgen"))
        self.assertEqual(loop_cost.loadgen_choice({"RUI_LOADGEN": "/opt/loadgen"}, None), ("binary", "/opt/loadgen"))

    def test_without_an_override_the_go_toolchain_builds_it(self):
        self.assertEqual(loop_cost.loadgen_choice({}, "/usr/bin/go"), ("build", "/usr/bin/go"))

    def test_without_an_override_or_go_the_build_is_refused(self):
        with self.assertRaisesRegex(SystemExit, "Go toolchain"):
            loop_cost.loadgen_choice({}, None)

    def test_only_shell_users_get_agent_directories(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        rows = [{'agent': 0, 'action': None}]
        self.assertEqual(loop_cost.prepare_tools(root, rows), [])
        self.assertEqual(list(root.iterdir()), [])
        rows.extend({'agent': i, 'action': {'kind': kind}} for i, kind in enumerate(('read_transcript', 'shell', 'read')))
        self.assertEqual(loop_cost.prepare_tools(root, rows), ['read_transcript', 'shell'])
        self.assertFalse((root / 'agent-0').exists())
        self.assertEqual(list((root / 'agent-1').iterdir()), [])
        self.assertIn('Synthetic check', (root / 'agent-2/demo/SKILL.md').read_text())

    def test_shell_setup_cannot_replace_a_planned_call(self):
        setup = {'agent': 0, 'kind': 'shell_open', 'proof': 'verified'}
        planned = [{'agent': 0, 'kind': kind} for kind in ('shell', 'read', None)]
        self.assertEqual(loop_cost.workload_calls([setup, *planned], 4, 3), planned)
        for calls in (planned, [setup, *planned[:-1]], [setup, setup, *planned], [dict(setup, proof='none'), *planned]):
            with self.assertRaises(AssertionError):
                loop_cost.workload_calls(calls, len(calls), 3)

    def test_fixed_plan_gives_every_agent_every_turn_call_without_a_window(self):
        header, rows = loop_cost.fixed_plan(2, 2, "bench")
        self.assertEqual({key: header[key] for key in ("mode", "warmup_ns", "window_ns", "cutoff_reply_bytes")},
                         {"mode": "fixed", "warmup_ns": 0, "window_ns": 0, "cutoff_reply_bytes": 0})
        self.assertEqual([(r["agent"], r["turn"], r["call"]) for r in rows],
                         [(a, t, c) for a in (0, 1) for t in (0, 1) for c in range(BENCH.calls_per_turn)])
        self.assertEqual([(r["agent"], r["turn"]) for r in rows if "prompt" in r],
                         [(a, t) for a in (0, 1) for t in (0, 1)])
        self.assertTrue(all(r["call"] == 0 for r in rows if "prompt" in r))
        self.assertEqual({(r["agent"], r["turn"], r["call"]) for r in rows if "offset_ns" in r}, {(0, 0, 0), (1, 0, 0)})
        for row in rows:
            with self.subTest(row=(row["agent"], row["turn"], row["call"])):
                self.assertEqual((row["first_ns"], row["events_per_s"], row["reply_bytes"]),
                                 (round(loop_cost.FIRST_TOKEN_S * loop_cost.NS), loop_cost.TOKENS_PER_S, BENCH.reply_bytes))
                if row["call"] == BENCH.calls_per_turn - 1:
                    self.assertIsNone(row["action"])
                else:
                    self.assertEqual(row["action"]["kind"], "shell")
                    self.assertEqual(row["action"]["command"], BENCH.command)
                    self.assertEqual(row["action"]["sleep_ns"], loop_cost.TOOL_SLEEP_S * loop_cost.NS)
                    self.assertEqual(row["action"]["description"], "Run tests")


class GeneratorHealthTest(unittest.TestCase):
    def test_only_a_timing_claim_refuses_an_invalid_generator(self):
        late = "frame_late_p99 7144068ns exceeds 5000000ns"
        cases = [
            ("valid", [], True, None),
            ("valid", [], False, None),
            ("invalid", [late], True, f"load generator was the limit: {late}"),
            ("invalid", [late, "release_late_p99 9ns exceeds 5ns"], True,
             f"load generator was the limit: {late}; release_late_p99 9ns exceeds 5ns"),
            ("invalid", [late], False, None),
        ]
        for verdict, reasons, timing_claim, expected in cases:
            with self.subTest(verdict=verdict, reasons=reasons, timing_claim=timing_claim):
                self.assertEqual(loop_cost.generator_refusal(verdict, reasons, timing_claim), expected)


class FailingMysql:
    url = "mysql://unused/rui_loop_cost_x"

    def __init__(self):
        self.dropped = False

    def create(self, rui):
        raise RuntimeError("database refused")

    def drop(self):
        self.dropped = True


class Affinity:
    def __init__(self, cpus, *, refuse=None):
        self.cpus = cpus
        self.refuse = refuse

    def sched_getaffinity(self, pid):
        assert pid == 0
        return self.cpus

    def sched_setaffinity(self, pid, cpus):
        assert pid == 0
        if (self.cpus, cpus) == self.refuse:
            raise OSError("affinity refused")
        self.cpus = cpus


class SetupFailureTest(unittest.TestCase):
    def setUp(self):
        stub_dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        stub = stub_dir / "loadgen"
        stub.write_text(GENERATOR_STUB + "sys.stdin.read()\n")
        stub.chmod(0o755)
        self.stub = str(stub)

    def measure(self, rui, mysql=None):
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        argv = sys.argv
        affinity = Affinity({0, 1, 2})
        refused = []

        def attempt():
            try:
                loop_cost.measure(Path(rui), "mysql" if mysql else "sqlite", 1, 1, ({0}, {1}), mysql, scratch,
                                  binary=self.stub, scheduler=affinity)
            except RuntimeError as error:
                refused.append(error)

        thread = threading.Thread(target=attempt, daemon=True)
        thread.start()
        thread.join(60)
        self.assertFalse(thread.is_alive(), "measure hung after a setup failure")
        self.assertEqual(list(scratch.iterdir()), [])
        self.assertEqual(len(refused), 1)
        self.assertEqual(affinity.cpus, {0, 1, 2})
        self.assertIs(sys.argv, argv)
        return refused[0]

    def test_generator_failure_keeps_both_output_errors_through_host_cleanup(self):
        Path(self.stub).write_text(GENERATOR_STUB + """
sys.stdin.readline()
print(json.dumps({"type": "failed", "reason": "preparation failed"}), flush=True)
""")
        host = Path(self.stub).parent / "host"
        host.write_text(f"#!{sys.executable}\n" + """
import signal, sys
from pathlib import Path
root = Path(sys.argv[sys.argv.index('--store') + 1]).parent
(root / 'host.stdout').mkdir()
(root / 'host.stderr').mkdir()
print('ready execution=enabled socket=fixture store=fixture', flush=True)
signal.pause()
""")
        host.chmod(0o755)
        argv = sys.argv
        with self.assertRaisesRegex(AssertionError, "preparation failed") as failed:
            loop_cost.measure(host, "sqlite", 1, 1, (None, None), profile="mixed", binary=self.stub)
        self.assertIs(sys.argv, argv)
        detail = str(getattr(failed.exception, "__notes__", ()))
        self.assertIn("host.stdout", detail)
        self.assertIn("host.stderr", detail)

    def test_a_retry_reports_refused_caller_affinity_after_successful_work(self):
        affinity = Affinity({0, 1, 2}, refuse=({1}, {0, 1, 2}))

        def check():
            with self.assertRaisesRegex(OSError, "affinity refused"):
                with loop_cost.cleanup_scope() as defer:
                    loop_cost.pin({1}, affinity, defer)
                    self.assertEqual(affinity.cpus, {1})
            self.assertEqual(affinity.cpus, {1})

        while_handling_failure(check)

    def test_database_refusal_stays_primary_when_caller_affinity_cannot_be_restored(self):
        affinity = Affinity({0, 1, 2}, refuse=({1}, {0, 1, 2}))
        with self.assertRaisesRegex(RuntimeError, "database refused") as failed:
            loop_cost.measure(Path("/usr/bin/false"), "mysql", 1, 1, ({0}, {1}), FailingMysql(),
                              binary=self.stub, scheduler=affinity)
        self.assertIn("affinity refused", str(getattr(failed.exception, "__notes__", ())))
        self.assertEqual(affinity.cpus, {1})

    def test_readiness_failure_keeps_both_the_launch_and_restoration_errors(self):
        affinity = Affinity({0, 1, 2}, refuse=({0}, {1}))
        mysql = FailingMysql()
        mysql.create = lambda rui: None
        with self.assertRaisesRegex(RuntimeError, "Host exited before ready") as failed:
            loop_cost.measure(Path("/usr/bin/true"), "mysql", 1, 1, ({0}, {1}), mysql, binary=self.stub, scheduler=affinity)
        self.assertIn("affinity refused", str(getattr(failed.exception, "__notes__", ())))
        self.assertTrue(mysql.dropped)
        self.assertEqual(affinity.cpus, {0, 1, 2})

    def test_workload_restore_failure_reaps_the_ready_host_before_database_drop(self):
        Path(self.stub).write_text(GENERATOR_STUB + "sys.stdin.readline()\n")
        host = Path(self.stub).parent / "host"
        host.write_text(f"#!{sys.executable}\n" + """
import os, signal, sys
from pathlib import Path
if sys.argv[2] == 'serve':
    Path(__file__).with_suffix('.pid').write_text(str(os.getpid()))
    print('ready execution=enabled socket=fixture store=fixture', flush=True)
    signal.pause()
""")
        host.chmod(0o755)
        affinity = Affinity({0, 1, 2}, refuse=({0}, {1}))

        class Database(FailingMysql):
            reaped = False

            def create(self, rui):
                pass

            def commit_seq(self):
                raise AssertionError("sampling began after workload affinity was refused")

            def drop(self):
                pid = int(host.with_suffix(".pid").read_text())
                try:
                    if os.waitpid(pid, os.WNOHANG)[0] == 0:
                        os.kill(pid, signal.SIGKILL)
                        os.waitpid(pid, 0)
                except ChildProcessError:
                    self.reaped = True
                raise OSError("drop failed")

        def check():
            mysql = Database()
            with self.assertRaisesRegex(OSError, "affinity refused") as failed:
                loop_cost.measure(host, "mysql", 1, 1, ({0}, {1}), mysql, binary=self.stub, scheduler=affinity)
            self.assertTrue(mysql.reaped)
            self.assertIn("drop failed", str(getattr(failed.exception, "__notes__", ())))
            self.assertEqual(affinity.cpus, {0, 1, 2})

        check()
        while_handling_failure(check)

    def test_database_disposal_preserves_the_measurement_error(self):
        class FailedDrop(FailingMysql):
            def drop(self):
                raise OSError("database cleanup failed")

        failure = self.measure("/usr/bin/false", FailedDrop())
        self.assertEqual(str(failure), "database refused")
        self.assertIn("database cleanup failed", str(failure.__notes__))

    def test_mysql_runs_reclaim_scratch_after_host_failure(self):
        root = Path(self.stub).parent
        host = root / "host"
        host.write_text(f"""#!{sys.executable}
import sys
from pathlib import Path
if sys.argv[2] == 'serve':
    runtime = next((Path(a.split('=', 1)[1]) for a in sys.argv if a.startswith('interface.dir=')),
                   Path(__file__).parent / 'unowned')
    scratch = runtime / 'scratch'
    scratch.mkdir(parents=True, exist_ok=True)
    (scratch / 'history-memo-1-1.tmp').touch()
    Path(__file__).with_suffix('.runtime').write_text(str(runtime))
    sys.exit(1)
""")
        host.chmod(0o755)
        for _ in range(2):
            mysql = FailingMysql()
            mysql.create = lambda rui: None
            self.measure(host, mysql)
            self.assertTrue(mysql.dropped)
            self.assertFalse(Path(host.with_suffix(".runtime").read_text()).exists())

    def test_a_refused_database_is_reported_and_dropped(self):
        mysql = FailingMysql()
        self.assertIsInstance(self.measure("/usr/bin/false", mysql), RuntimeError)
        self.assertTrue(mysql.dropped)

    def test_bash_stays_foreground_for_the_turn_budget(self):
        host = Path(self.stub).parent / "host"
        host.write_text(f"""#!{sys.executable}
import sys
from pathlib import Path
Path(__file__).with_suffix('.args').write_text(' '.join(sys.argv))
sys.exit(1)
""")
        host.chmod(0o755)
        self.measure(host)
        budget_ms = loop_cost.mixed_workload.TURN_TIMEOUT_S * 1000
        self.assertIn(f"--set execution.backgroundAfterMs={budget_ms}", host.with_suffix(".args").read_text())

    def test_a_host_that_never_starts_is_reported(self):
        self.measure("/usr/bin/false")


class MixedWorkloadTest(unittest.TestCase):
    def test_mixed_comparison_reports_window_not_a_latency_or_regression_gate(self):
        sample = run(profile='mixed', turns=None, window={'agents': 25, 'calls_per_s': 15, 'provider_late_ms': {'p95': 4},
                                                      'turnaround_ms': {'bash': {'p50': 30}}, 'bash_overhead_ms': {'p99': 7}})
        row = loop_cost.per_call(sample)
        self.assertNotIn('connection_ms_per_call', row)
        self.assertEqual(row['bash_turnaround_ms_p50'], 30)
        self.assertEqual(row['bash_overhead_ms_p99'], 7)
        self.assertEqual(row['window_calls_per_s'], 15)
        self.assertFalse(loop_cost.compare([sample], [sample | {'calls': 12}]).regressed)

    def test_accelerated_schedule_offers_enough_work_for_a_hundred_calls_per_second(self):
        mixed = loop_cost.mixed_workload
        for speed in (1, 2):
            offered = 0
            for agent in range(1000):
                plan = mixed.schedule(agent, speed)
                now = next(plan)
                for call in plan:
                    now += call.duration_s
                    if now >= mixed.WARMUP + mixed.SECONDS:
                        break
                    offered += now >= mixed.WARMUP
                    now += call.delay
            self.assertLess(70 * speed, offered / mixed.SECONDS)
            self.assertGreater(90 * speed, offered / mixed.SECONDS)


class FixtureSocketTest(unittest.TestCase):
    def test_read_once_reports_bytes_timeout_retry_or_closed(self):
        import fixture_socket

        class Socket:
            def __init__(self, outcome):
                self.outcome = outcome

            def recv(self, size):
                if isinstance(self.outcome, Exception):
                    raise self.outcome
                return self.outcome

        cases = (
            (b"abc", fixture_socket.BYTES),
            (b"", fixture_socket.CLOSED),
            (TimeoutError(), fixture_socket.TIMEOUT),
            (ssl.SSLWantReadError(), fixture_socket.RETRY),
            (ssl.SSLWantWriteError(), fixture_socket.RETRY),
            (ConnectionResetError(104, "reset by peer"), fixture_socket.CLOSED),
        )
        for outcome, kind in cases:
            with self.subTest(outcome=repr(outcome)):
                read = fixture_socket.read_once(Socket(outcome))
                self.assertEqual(read.kind, kind)
                if kind == fixture_socket.BYTES:
                    self.assertEqual(read.data, b"abc")
                if kind == fixture_socket.CLOSED:
                    self.assertTrue(read.reason)
        self.assertIn("ConnectionResetError", fixture_socket.read_once(Socket(ConnectionResetError(104, "x"))).reason)


if __name__ == "__main__":
    unittest.main()
