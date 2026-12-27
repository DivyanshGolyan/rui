from pathlib import Path
import subprocess
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
import host_process
import store_rounds_cases as rounds
from store_rounds_cases import idle_round_trips


class Clock:
    def __init__(self, *wakeups):
        self.now = 0
        self.wakeups = iter(wakeups)

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now = max(self.now + seconds, next(self.wakeups, 0))


class IdleRoundTripsTest(unittest.TestCase):
    def test_activity_counts_for_five_seconds_after_the_first_post_warmup_sample(self):
        for first in (2, 3, 8):
            with self.subTest(first=first):
                clock = Clock(1, first, first + 1, first + 4.9, first + 5)
                queries = (1, first - 0.1, first + 1, first + 4.99)

                def count():
                    return sum(at <= clock.now for at in queries)

                self.assertEqual(idle_round_trips(count, clock), 2)

    def test_quiet_still_requires_a_full_interval_after_a_late_sample(self):
        clock = Clock(8, 12.9, 13)
        self.assertEqual(idle_round_trips(lambda: 0, clock), 0)
        self.assertGreaterEqual(clock.now, 13)

    def test_waiting_for_the_baseline_count_does_not_measure_idle_time(self):
        clock = Clock(2, 7, 9)

        def count():
            clock.now = max(clock.now, 4)
            return int(clock.now >= 8)

        self.assertEqual(idle_round_trips(count, clock), 1)

    def test_a_stalled_poll_cannot_certify_quiet(self):
        for wakeups in ((30,), (2, 30)):
            with self.subTest(wakeups=wakeups), self.assertRaises(host_process.WaitTimeout):
                idle_round_trips(lambda: 0, Clock(*wakeups))


class MeasurementLifetimeTest(unittest.TestCase):
    def setUp(self):
        self.threads = set(threading.enumerate())
        self.databases = set()
        self.command = "import sys; sys.stdin.buffer.read()"
        self.primary = RuntimeError("Host readiness failed")
        self.schema_error = self.drop_error = self.write_error = None
        self.timeout = False
        self.child = None
        self.popen = subprocess.Popen
        self.enterContext(patch.object(rounds, "ssl"))
        self.enterContext(patch.object(subprocess, "run", self.run_command))
        self.enterContext(patch.object(subprocess, "Popen", self.launch))
        self.enterContext(patch.object(rounds.frame_host, "wait_for_host", side_effect=self.primary))

    def run_command(self, args, **options):
        if args[0] == "openssl":
            self.root = Path(args[args.index("-keyout") + 1]).parent
            return
        if args[0] == "rui":
            return SimpleNamespace(stdout="install schema")
        self.assertEqual(args, ["admin"])
        query = options["input"]
        if query.startswith("CREATE DATABASE"):
            self.databases.add(query.split()[2])
        if "install schema" in query and self.schema_error:
            raise self.schema_error
        if query.startswith("DROP DATABASE"):
            if self.drop_error:
                raise self.drop_error
            self.databases.remove(query.split()[-1])
        return SimpleNamespace(stdout="")

    def launch(self, args, **options):
        self.log = options["stderr"]
        self.child = self.popen([sys.executable, "-c", self.command], **options)
        self.stdin = self.child.stdin
        self.addCleanup(self.log.close)
        self.addCleanup(host_process.stop_process, self.child)
        self.addCleanup(host_process.close_stdin, self.child)
        if self.write_error:
            self.enterContext(patch.object(self.stdin, "write", side_effect=self.write_error))
        if self.timeout:
            wait = self.child.wait

            def wait_for_kill(timeout):
                self.child.wait = wait
                raise subprocess.TimeoutExpired("Host", timeout)

            self.child.wait = wait_for_kill
        return self.child

    def check_failure(self, primary):
        with patch.object(sys, "argv", [__file__, "/unused/rui"]), self.assertRaises(type(primary)) as raised:
            rounds.measure("rui", "admin", "unused.sock", "unused", "fixture")
        self.assertIs(raised.exception, primary)
        if not self.drop_error:
            self.assertFalse(self.databases)
        if self.child is not None:
            self.assertIsNotNone(self.child.returncode)
            self.assertTrue(self.stdin.closed and self.child.stdout.closed and self.log.closed)
        self.assertFalse(self.root.exists())
        self.assertFalse(set(threading.enumerate()) - self.threads)

    def test_schema_failure_drops_the_created_database_and_retires_both_servers(self):
        self.schema_error = subprocess.CalledProcessError(1, "schema")
        self.check_failure(self.schema_error)

    def test_broken_frame_write_still_closes_stdin_and_reaps_the_host(self):
        self.write_error = BrokenPipeError("frame write failed")
        self.check_failure(self.write_error)
        self.assertEqual(self.child.returncode, 0)

    def test_host_exit_after_eof_is_checked_even_when_readiness_failed(self):
        self.command += "; sys.exit(9)"
        self.check_failure(self.primary)
        self.assertEqual(self.child.returncode, 9)
        self.assertRegex(" ".join(self.primary.__notes__), r"\b9\b")

    def test_timeout_kills_and_reaps_without_losing_the_measurement_or_drop_failure(self):
        self.command += "; import threading; threading.Event().wait()"
        self.timeout = True
        self.drop_error = subprocess.CalledProcessError(1, "drop refused")
        self.check_failure(self.primary)
        self.assertLess(self.child.returncode, 0)
        notes = " ".join(self.primary.__notes__)
        self.assertIn("TimeoutExpired", notes)
        self.assertIn("drop refused", notes)
