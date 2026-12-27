from concurrent.futures import Future
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
import host_process
import os_semantics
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


class RelayLifetimeTest(unittest.TestCase):
    def test_retirement_closes_the_socket_even_when_a_write_cannot_flush(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        listener = self.enterContext(os_semantics.unix_stream())
        listener.bind(str(root / "server"))
        listener.listen()
        client = self.enterContext(os_semantics.unix_stream())
        pending = Future()
        connect = os_semantics.open_unix_connection

        async def fill_socket(path):
            reader, writer = await connect(path)
            sock = writer.get_extra_info("socket")
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            writer.write(b"x" * (1024 * 1024))
            pending.set_result((writer, writer.transport.get_write_buffer_size()))
            return reader, writer

        relay = rounds.Relay(str(root / "relay"), str(root / "server"))
        with patch.object(os_semantics, "open_unix_connection", fill_socket):
            try:
                relay.start()
                client.connect(relay.listen)
                writer, queued = pending.result(timeout=5)
                sock = writer.get_extra_info("socket")
                self.assertGreater(queued, 0)
            finally:
                relay.close()
        self.assertEqual(sock.fileno(), -1)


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
        self.endpoints = []
        self.enterContext(patch.object(rounds, "ssl"))
        self.enterContext(patch.object(subprocess, "run", self.run_command))
        self.enterContext(patch.object(subprocess, "Popen", self.launch))
        self.ready = self.enterContext(patch.object(rounds.frame_host, "wait_for_host"))
        self.enterContext(patch.object(sys, "argv", [__file__, "/unused/rui"]))
        import h2_fixture
        endpoint = h2_fixture.Endpoint

        def listen(*args, **kwargs):
            server = endpoint(*args, **kwargs)
            self.endpoints.append(server)
            return server

        self.enterContext(patch.object(h2_fixture, "Endpoint", listen))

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
        self.ready.side_effect = self.primary
        with self.assertRaises(type(primary)) as raised:
            rounds.measure("rui", "admin", "unused.sock", "unused", "fixture")
        self.assertIs(raised.exception, primary)
        self.check_retired()

    def check_retired(self):
        if not self.drop_error:
            self.assertFalse(self.databases)
        if self.child is not None:
            self.assertIsNotNone(self.child.returncode)
            self.assertTrue(self.stdin.closed)
            self.assertTrue(self.child.stdout.closed)
            self.assertTrue(self.log.closed)
        self.assertFalse(self.root.exists())
        for endpoint in self.endpoints:
            self.assertEqual(endpoint.fileno(), -1)
        self.assertFalse(set(threading.enumerate()) - self.threads)

    def use_fixture(self):
        with rounds.round_trip_fixture("rui", "admin", "unused.sock", "unused"):
            self.assertTrue(self.root.is_dir())
            self.assertEqual(len(self.databases), 1)
            self.assertIsNone(self.child.poll())

    def test_success_retires_the_fixture_before_the_next_measurement(self):
        for _ in range(2):
            self.use_fixture()
            self.check_retired()
            self.assertEqual(self.child.returncode, 0)

    def test_bad_exit_fails_an_otherwise_successful_measurement(self):
        self.command += "; sys.exit(9)"
        with self.assertRaisesRegex(AssertionError, r"\b9\b"):
            self.use_fixture()
        self.check_retired()

    def test_refused_drop_fails_an_otherwise_successful_measurement(self):
        self.drop_error = subprocess.CalledProcessError(1, ["admin"])
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            self.use_fixture()
        self.assertIs(raised.exception, self.drop_error)
        self.check_retired()

    def test_failed_relay_bind_still_retires_the_h2_listener(self):
        refusal = OSError("bind failed")
        with patch.object(rounds.os_semantics, "start_unix_server", side_effect=refusal), self.assertRaises(RuntimeError) as raised:
            self.use_fixture()
        self.assertIs(raised.exception.__cause__, refusal)
        self.check_retired()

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
        self.drop_error = subprocess.CalledProcessError(1, ["admin"])
        self.check_failure(self.primary)
        self.assertEqual(self.child.returncode, -signal.SIGKILL)
        notes = " ".join(self.primary.__notes__)
        self.assertIn("TimeoutExpired", notes)
        self.assertIn("CalledProcessError", notes)
        self.assertIn(next(iter(self.databases)), notes)
