from concurrent.futures import Future
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.parse import urlsplit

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


def back_up_writer(writer):
    sock = writer.get_extra_info("socket")
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    writer.write(b"x" * (1024 * 1024))
    return writer, writer.transport.get_write_buffer_size()


class RelayLifetimeTest(unittest.TestCase):
    def setUp(self):
        self.root = self.enterContext(host_process.short_interface_directory())
        self.listener = self.enterContext(os_semantics.unix_stream())
        self.listener.bind(str(self.root / 'server'))
        self.listener.listen()
        self.listener.settimeout(5)
        self.client = self.enterContext(os_semantics.unix_stream())
        self.client.settimeout(5)

    def connect(self, relay):
        relay.start()
        self.client.connect(relay.listen)
        server = self.enterContext(self.listener.accept()[0])
        server.settimeout(5)
        return server

    def test_retirement_closes_the_socket_even_when_a_write_cannot_flush(self):
        pending = Future()

        class BackedUpRelay(rounds.Relay):
            async def _serve(self, reader, writer):
                pending.set_result(back_up_writer(writer))
                await super()._serve(reader, writer)

        relay = BackedUpRelay(str(self.root / 'relay'), str(self.root / 'server'))
        try:
            server = self.connect(relay)
            writer, queued = pending.result(timeout=5)
            self.assertGreater(queued, 0)
            sock = writer.get_extra_info("socket")
            self.client.sendall(b"x")
            self.assertEqual(server.recv(1), b"x")
        finally:
            relay.close()
        self.assertEqual(sock.fileno(), -1)

    def test_failed_read_closes_both_peers_before_retirement_and_reports_the_original_error(self):
        failure = OSError('failed client read')

        class FailedRead(rounds.Relay):
            async def _serve(self, reader, writer):
                reader.set_exception(failure)
                await super()._serve(reader, writer)

        relay = FailedRead(str(self.root / 'relay'), str(self.root / 'server'))
        try:
            server = self.connect(relay)
            self.assertEqual(server.recv(1), b'')
            self.assertEqual(self.client.recv(1), b'')
        finally:
            with self.assertRaises(OSError) as raised:
                relay.close()
        self.assertIs(raised.exception, failure)

    def test_completed_and_cancelled_handlers_both_report_failed_shutdown(self):
        flushed, pending = Future(), Future()
        flush_error = OSError('wait for close failed')
        abort_error = OSError('abort failed')

        class FailedShutdown(rounds.Relay):
            async def _serve(self, reader, writer):
                wait_closed = writer.wait_closed

                async def failed_wait():
                    await wait_closed()
                    flushed.set_result(None)
                    raise flush_error

                def failed_abort():
                    raise abort_error

                if not flushed.done():
                    writer.wait_closed = failed_wait
                else:
                    writer.transport.abort = failed_abort
                    pending.set_result(back_up_writer(writer))
                await super()._serve(reader, writer)

        relay = FailedShutdown(str(self.root / 'relay'), str(self.root / 'server'))
        try:
            server = self.connect(relay)
            server.shutdown(socket.SHUT_WR)
            self.assertEqual(self.client.recv(1), b'')
            flushed.result(timeout=5)
            peer = self.enterContext(os_semantics.unix_stream())
            peer.connect(relay.listen)
            upstream = self.enterContext(self.listener.accept()[0])
            upstream.settimeout(5)
            writer, queued = pending.result(timeout=5)
            self.assertGreater(queued, 0)
            sock = writer.get_extra_info("socket")
            peer.sendall(b'x')
            self.assertEqual(upstream.recv(1), b'x')
        finally:
            with self.assertRaises(OSError) as raised:
                relay.close()
        self.assertIs(raised.exception, flush_error)
        self.assertIn(str(abort_error), ' '.join(raised.exception.__notes__))
        self.assertEqual(sock.fileno(), -1)


ADMIN = """
from pathlib import Path

root = Path(__file__).parent
sql = sys.stdin.read()
with (root / 'queries').open('a') as log:
    print(sql.strip(), file=log)
if sql.startswith('CREATE DATABASE'):
    if (root / 'refuse_create').exists():
        sys.exit(4)
    (root / sql.split()[2]).touch(exist_ok=False)
if 'install schema' in sql and (root / 'refuse_schema').exists():
    sys.exit(2)
if sql.startswith('DROP DATABASE'):
    if (root / 'refuse_drop').exists():
        sys.exit(3)
    (root / sql.split()[-1]).unlink()
"""


HOST = """
import http.server
import json
import os
from pathlib import Path
import signal

import os_semantics

root = Path(__file__).parent
if sys.argv[1] == 'store':
    if (root / 'refuse_launch').exists():
        Path(__file__).chmod(0o600)
    print('install schema')
    sys.exit(0)
signal.alarm(60)
(root / 'pid').write_text(str(os.getpid()))
if (root / 'refuse_frame').exists():
    sys.exit(0)
size = int.from_bytes(sys.stdin.buffer.read(4), 'big')
settings = json.loads(sys.stdin.buffer.read(size))
path = Path(settings['interface']['dir']) / 'rui.sock'
(root / 'endpoint').write_text(settings['providers']['openai']['endpoint'])

class Ready(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers['Content-Length']))
        self.send_response(503 if (root / 'refuse_ready').exists() else 200)
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(b'{"ready":true}')

with os_semantics.UnixStreamServer(str(path), Ready) as server:
    server.timeout = 10
    server.handle_request()
sys.stdin.buffer.read()
(root / 'eof').touch()
if (root / 'ignore_eof').exists():
    signal.pause()
if (root / 'bad_exit').exists():
    sys.exit(9)
"""


class MeasurementLifetimeTest(unittest.TestCase):
    def setUp(self):
        self.bin = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.parent = self.enterContext(host_process.short_interface_directory())
        self.admin = self.bin / 'admin'
        self.rui = self.bin / 'rui'
        integration = str(Path(os_semantics.__file__).parent)
        for path, script in ((self.admin, ADMIN), (self.rui, HOST)):
            path.write_text(f'#!{sys.executable}\nimport sys\nsys.path.insert(0, {integration!r})\n' + script)
            path.chmod(0o700)
        self.threads = set(threading.enumerate())
        self.descriptors = len(os_semantics.open_descriptor_names(os.getpid()))

    def use_fixture(self, password='unused', **options):
        with rounds.round_trip_fixture(self.rui, self.admin, 'unused.sock', password,
                                       parent=self.parent, **options) as (root, sock, relay, _):
            self.assertTrue(root.is_dir())
            self.assertTrue(sock.is_socket())
            self.assertTrue(Path(relay.listen).is_socket())
            self.assertEqual(len(list(self.bin.glob('rui_rounds_*'))), 1)

    def check_retired(self):
        if not (self.bin / 'refuse_drop').exists():
            self.assertEqual(list(self.bin.glob('rui_rounds_*')), [])
        if (self.bin / 'pid').exists():
            with self.assertRaises(ChildProcessError):
                os.waitpid(int((self.bin / 'pid').read_text()), os.WNOHANG)
        self.assertEqual(list(self.parent.iterdir()), [])
        self.assertFalse(set(threading.enumerate()) - self.threads)
        self.assertEqual(len(os_semantics.open_descriptor_names(os.getpid())), self.descriptors)

    def test_success_retires_the_fixture_before_the_next_measurement(self):
        for _ in range(2):
            self.use_fixture()
            self.check_retired()
            (self.bin / 'eof').unlink()

    def test_upstream_connect_failure_reaches_the_measurement_even_with_another_failure(self):
        for other in (None, RuntimeError('measurement failed')):
            with self.subTest(other=other), self.assertRaises(type(other) if other else FileNotFoundError) as raised:
                with rounds.round_trip_fixture(self.rui, self.admin, str(self.parent / 'missing'), 'unused',
                                               parent=self.parent) as (_, _, relay, _):
                    with os_semantics.unix_stream() as peer:
                        peer.settimeout(5)
                        peer.connect(relay.listen)
                        self.assertEqual(peer.recv(1), b'')
                    if other:
                        raise other
            if other:
                self.assertIs(raised.exception, other)
                self.assertIn('FileNotFoundError', ' '.join(getattr(other, '__notes__', ())))
            self.check_retired()

    def test_retirement_waits_for_the_h2_request(self):
        with rounds.round_trip_fixture(self.rui, self.admin, 'unused', 'unused', parent=self.parent) as (root, *_):
            port = urlsplit((self.bin / 'endpoint').read_text()).port
            tls = ssl.create_default_context(cafile=root / 'cert.pem')
            tls.set_alpn_protocols(['h2'])
            before = set(threading.enumerate())
            raw = self.enterContext(socket.create_connection(('127.0.0.1', port), timeout=5))
            client = self.enterContext(tls.wrap_socket(raw, server_hostname='localhost'))
            self.assertEqual(client.selected_alpn_protocol(), 'h2')
            self.assertTrue(client.recv(4096))
            worker, = set(threading.enumerate()) - before
            join = worker.join

            def close_peer_and_join(timeout=None):
                client.close()
                join(timeout)

            worker.join = close_peer_and_join
        try:
            self.assertFalse(worker.is_alive())
        finally:
            client.close()
            join(5)
        self.check_retired()

    def test_bad_exit_fails_an_otherwise_successful_measurement(self):
        (self.bin / 'bad_exit').touch()
        with self.assertRaisesRegex(AssertionError, r'\b9\b'):
            self.use_fixture()
        self.assertTrue((self.bin / 'eof').exists())
        self.check_retired()

    def test_refused_drop_fails_an_otherwise_successful_measurement(self):
        (self.bin / 'refuse_drop').touch()
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            self.use_fixture()
        self.assertEqual(raised.exception.returncode, 3)
        self.check_retired()

    def test_failed_relay_bind_still_retires_the_h2_listener(self):
        self.parent = self.parent / ('x' * os_semantics.UNIX_PATH_LIMIT)
        self.parent.mkdir()
        with self.assertRaises(RuntimeError) as raised:
            self.use_fixture()
        self.assertIsInstance(raised.exception.__cause__, os_semantics.UnixPathTooLong)
        self.check_retired()

    def test_refused_create_cannot_remove_someone_elses_database(self):
        (self.bin / 'refuse_create').touch()
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            self.use_fixture()
        self.assertEqual(raised.exception.returncode, 4)
        self.assertNotIn('DROP DATABASE', (self.bin / 'queries').read_text())
        self.check_retired()

    def test_schema_failure_drops_the_created_database_and_retires_both_servers(self):
        (self.bin / 'refuse_schema').touch()
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            self.use_fixture()
        self.assertEqual(raised.exception.returncode, 2)
        self.assertIn('DROP DATABASE', (self.bin / 'queries').read_text())
        self.check_retired()

    def test_refused_host_launch_closes_the_log_and_drops_the_database(self):
        (self.bin / 'refuse_launch').touch()
        with self.assertRaises(PermissionError):
            self.use_fixture()
        self.assertIn('DROP DATABASE', (self.bin / 'queries').read_text())
        self.check_retired()

    def test_broken_frame_write_still_closes_stdin_and_reaps_the_host(self):
        (self.bin / 'refuse_frame').touch()
        with self.assertRaises(BrokenPipeError):
            self.use_fixture(password='x' * (1024 * 1024))
        self.assertTrue((self.bin / 'pid').exists())
        self.check_retired()

    def test_host_exit_after_eof_is_checked_even_when_readiness_failed(self):
        (self.bin / 'refuse_ready').touch()
        (self.bin / 'bad_exit').touch()
        with self.assertRaisesRegex(AssertionError, '503') as raised:
            self.use_fixture()
        self.assertRegex(' '.join(raised.exception.__notes__), r'\b9\b')
        self.assertTrue((self.bin / 'eof').exists())
        self.check_retired()

    def test_timeout_kills_and_reaps_without_losing_the_measurement_or_drop_failure(self):
        for mode in ('refuse_ready', 'ignore_eof', 'refuse_drop'):
            (self.bin / mode).touch()
        with self.assertRaisesRegex(AssertionError, '503') as raised:
            self.use_fixture(exit_timeout=0)
        self.assertTrue((self.bin / 'pid').exists())
        self.check_retired()
        notes = ' '.join(raised.exception.__notes__)
        self.assertIn('TimeoutExpired', notes)
        self.assertIn('CalledProcessError', notes)
        database, = self.bin.glob('rui_rounds_*')
        self.assertIn(database.name, notes)
