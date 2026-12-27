import json
import os
import select
import socket
import subprocess
import sys
import threading
import unittest

import host_process

from pause_client import ChildExited, PauseClient, PauseError

BINARY = sys.argv.pop(1)
POINT = "action.before_handoff"


class ObservedSocket:
    def __init__(self, sock):
        self.sock = sock
        self.wait_sent = threading.Event()

    def sendall(self, data):
        self.sock.sendall(data)
        if json.loads(data)["op"] == "wait":
            self.wait_sent.set()

    def __getattr__(self, name):
        return getattr(self.sock, name)


class Fixture(unittest.TestCase):
    def launch(self, stdin=subprocess.PIPE):
        parent, child = socket.socketpair()
        self.process = subprocess.Popen([BINARY, str(child.fileno())], pass_fds=(child.fileno(),), stdin=stdin, stdout=subprocess.PIPE)
        child.close()
        self.socket = ObservedSocket(parent)
        self.client = PauseClient(self.socket, self.process)
        self.addCleanup(self.cleanup_process)

    def cleanup_process(self):
        self.client.close()
        try:
            self.process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.communicate()

    def expect_byte(self, expected):
        output = self.process.stdout
        self.assertTrue(select.select([output], [], [], 5)[0], f"missing {expected!r}")
        self.assertEqual(os.read(output.fileno(), 1), expected)

    def send_action(self, action):
        self.process.stdin.write(bytes([action]))
        self.process.stdin.flush()

    def arrive(self, action):
        self.send_action(action)
        self.expect_byte(b"A")


class InputTest(Fixture):
    def test_unreadable_input_is_not_clean_eof(self):
        with open(os.devnull, "wb") as write_only:
            self.launch(stdin=write_only)
        self.client.start()
        self.assertEqual(self.client.wait_child_exit(timeout=5)["returncode"], 1)


class SocketTest(Fixture):
    def setUp(self):
        self.launch()

    def test_driver_observes_and_releases_each_blocking_arrival(self):
        self.client.arm(POINT)
        self.client.start()
        for occurrence in (1, 2):
            self.arrive(255)
            arrival = self.client.wait(POINT, {"action": 255})
            self.assertEqual(arrival["occurrence"], occurrence)
            self.client.release(arrival["id"])
            self.expect_byte(b"R")

    def test_unarmed_blocking_action_leaves_the_next_command_runnable(self):
        self.client.arm(POINT, {"action": 0})
        self.client.start()
        self.send_action(255)
        self.arrive(0)
        arrival = self.client.wait(POINT, {"action": 0})
        self.client.release(arrival["id"])
        self.expect_byte(b"R")

    def test_closed_before_registration_fails_without_reporting_a_parked_closure(self):
        self.client.arm(POINT)
        self.client.start()
        self.arrive(1)
        self.client.close()
        self.expect_byte(b"R")
        self.send_action(255)
        self.assertEqual(self.client.wait_child_exit(timeout=5)["returncode"], 1)
        self.assertEqual(self.process.stdout.read(), b"")

    def test_failed_arrival_aborts_without_waiting_for_release(self):
        self.client.arm(POINT)
        self.client.start()
        self.process.stdout.close()
        self.send_action(255)
        self.assertEqual(self.client.wait_child_exit(timeout=5)["returncode"], 1)

    def test_failed_wake_interrupts_the_input_wait(self):
        self.client.arm(POINT)
        self.client.start()
        self.arrive(1)
        self.process.stdout.close()
        self.client.close()
        self.assertEqual(self.client.wait_child_exit(timeout=5)["returncode"], 1)

    def test_arrival_precedes_release_even_when_driver_waits_on_the_socket_first(self):
        self.client.arm(POINT)
        self.client.start()
        self.send_action(1)
        first = self.client.wait(POINT, {"action": 1})
        self.client.release(first["id"])
        self.expect_byte(b"A")
        self.expect_byte(b"R")

    def test_wake_can_release_other_work_while_blocked(self):
        self.client.arm(POINT)
        self.client.start()
        self.arrive(1)
        first = self.client.wait(POINT, {"action": 1})
        self.arrive(255)
        self.client.release(first["id"])
        self.expect_byte(b"R")
        self.client.close()
        self.expect_byte(b"C")

    def test_failed_wake_aborts_a_blocking_wait(self):
        self.client.arm(POINT)
        self.client.start()
        self.arrive(1)
        first = self.client.wait(POINT, {"action": 1})
        self.arrive(255)
        self.process.stdout.close()
        try:
            self.client.release(first["id"])
        except PauseError as exc:
            if not isinstance(exc, ChildExited):
                self.assertIsInstance(exc.__cause__, (EOFError, OSError))
        self.assertEqual(self.client.wait_child_exit(timeout=5)["returncode"], 1)

    def test_pau_8_arm_ack_then_repeated_arrivals(self):
        self.client.arm(POINT)
        with self.assertRaisesRegex(PauseError, "AlreadyArmed"):
            self.client.arm(POINT)
        self.client.start()
        with self.assertRaisesRegex(PauseError, "AlreadyStarted"):
            self.client.arm(POINT)
        for number in (1, 2):
            self.arrive(number)
            arrival = self.client.wait(POINT, {"action": number})
            self.assertEqual(arrival["occurrence"], number)
            self.assertEqual(arrival["context"]["action"], number)
            self.client.release(arrival["id"])
            self.expect_byte(b"R")

    def test_pau_9_wait_does_not_block_other_requests(self):
        self.client.arm(POINT)
        self.client.start()
        result = []
        thread = threading.Thread(target=lambda: result.append(self.client.wait(POINT)))
        thread.start()
        self.assertTrue(self.socket.wait_sent.wait(5))
        with self.assertRaisesRegex(PauseError, "UnknownArrival"):
            self.client.release(999)
        self.arrive(5)
        thread.join(timeout=5)
        self.assertFalse(thread.is_alive())
        self.client.release(result[0]["id"])
        self.expect_byte(b"R")

    def test_pau_10_eof_closes_owner_and_releases_worker(self):
        self.client.arm(POINT)
        self.client.start()
        self.arrive(255)
        self.client.close()
        self.expect_byte(b"C")

    def test_pau_11_child_death_while_parked_reports_status(self):
        self.client.arm(POINT)
        self.client.start()
        self.arrive(255)
        self.process.kill()
        self.assertEqual(self.client.wait_child_exit(timeout=5), {"event": "child_exit", "pid": self.process.pid, "returncode": -9})
        with self.assertRaises(ChildExited) as raised:
            self.client.wait(POINT, {"action": 2})
        self.assertEqual(raised.exception.pid, self.process.pid)
        self.assertEqual(raised.exception.returncode, -9)

    def test_pau_12_disconnect_unblocks_start_barrier(self):
        self.client.close()
        self.assertNotEqual(self.process.wait(timeout=5), 0)

    def test_pau_13_watchdog_bounds_wait(self):
        self.client.arm(POINT)
        self.client.start()
        self.client.timeout = 0.05
        with self.assertRaises(TimeoutError):
            self.client.wait(POINT)

    def test_pau_13_watchdog_bounds_send_backpressure(self):
        writer, reader = socket.socketpair()
        writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        client = None
        try:
            # Darwin: sosend ignores MSG_DONTWAIT when waiting for space, so only O_NONBLOCK makes send()
            # refuse a full buffer.
            writer.setblocking(False)
            try:
                while True:
                    writer.send(b"x" * 4096)
            except BlockingIOError:
                pass
            writer.setblocking(True)
            client = PauseClient(writer, timeout=0.05)
            started = threading.Event()
            outcome = []
            def call():
                started.set()
                try:
                    client.arm(POINT, context={"pad": "y" * 65536})
                except Exception as exc:
                    outcome.append(exc)
            thread = threading.Thread(target=call)
            thread.start()
            self.assertTrue(started.wait(5))
            thread.join(timeout=5)
            self.assertFalse(thread.is_alive())
            self.assertIsInstance(outcome[0], TimeoutError)
        finally:
            if client is not None:
                client.close()
            else:
                writer.close()
            reader.close()

    def test_pau_14_independent_eof_is_not_child_exit(self):
        self.client.arm(POINT)
        self.client.start()
        result = []
        def wait():
            try:
                self.client.wait(POINT)
            except Exception as exc:
                result.append(exc)
        thread = threading.Thread(target=wait)
        thread.start()
        self.assertTrue(self.socket.wait_sent.wait(5))
        with self.assertRaisesRegex(PauseError, "UnknownArrival"):
            self.client.release(999)
        self.client.close()
        thread.join(timeout=5)
        self.assertFalse(thread.is_alive())
        self.assertIsNone(self.process.poll())
        self.assertEqual(len(result), 1)
        self.assertIsInstance(result[0], PauseError)
        self.assertNotIsInstance(result[0], ChildExited)


if __name__ == "__main__":
    host_process.enter()
    unittest.main()
