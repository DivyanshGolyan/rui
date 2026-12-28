from contextlib import contextmanager
import errno
import os
import pathlib
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest

import case_deadline

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
from host_process import wait_for
from os_semantics import process_state

SCRIPT = pathlib.Path(__file__).with_name("case_deadline.py")
HANG = "import signal; signal.alarm(30); signal.pause()"
CASE = """
import os, signal, sys

if os.fork() == 0:
    signal.signal(signal.SIGTERM, getattr(signal, sys.argv[1]))
    print(os.getpid(), flush=True)
os.read(0, 1)
"""
THREADED_CASE = """
import ctypes, os, signal, threading

if os.fork():
    os.wait()
else:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)

    def echo():
        print(os.getpid(), flush=True)
        while request := os.read(0, 1):
            os.write(1, request)

    threading.Thread(target=echo).start()
    ctypes.CDLL(None).pthread_exit(None)
"""


class CaseDeadlineTest(unittest.TestCase):
    def run_case(self, seconds, *command, env=None):
        return subprocess.run([sys.executable, str(SCRIPT), str(seconds), *command], env=env,
                              capture_output=True, text=True, timeout=60, process_group=0)

    def test_a_finished_case_keeps_its_exit_status(self):
        for status in (0, 3):
            with self.subTest(status=status):
                result = self.run_case(30, "sh", "-c", f"exit {status}")
                self.assertEqual(result.returncode, status, result)
                self.assertEqual(result.stderr, "")

    def test_the_wrapper_owns_the_wait_even_if_its_caller_ignores_sigchld(self):
        launch = """
import os, signal, sys
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
os.execv(sys.executable, [sys.executable, *sys.argv[1:]])
"""
        result = subprocess.run([sys.executable, "-c", launch, str(SCRIPT), "30", "sh", "-c", "exit 3"],
                                timeout=60, process_group=0)
        self.assertEqual(result.returncode, 3)

    def test_an_expired_case_reports_the_deadline_and_exits_124(self):
        result = self.run_case(0, sys.executable, "-c", HANG)
        self.assertEqual(result.returncode, 124, result)
        self.assertIn("still running after 0s", result.stderr)

    def test_an_unconfirmed_group_stop_is_reported_alongside_the_timeout(self):
        with tempfile.TemporaryDirectory() as directory:
            for mode in ("missing", "empty"):
                with self.subTest(mode=mode):
                    if mode == "empty":
                        ps = pathlib.Path(directory) / "ps"
                        ps.write_text("#!/bin/sh\nexit 0\n")
                        ps.chmod(0o700)
                    result = self.run_case(0, sys.executable, "-c", HANG, env=dict(os.environ, PATH=directory))
                    self.assertEqual(result.returncode, 124, result)
                    self.assertIn("group retirement unconfirmed", result.stderr)

    def refuse(self, group, sig):
        raise PermissionError(errno.EPERM, "Operation not permitted")

    def test_a_refused_kill_passes_once_the_group_has_only_zombies(self):
        with subprocess.Popen([sys.executable, "-c", "pass"], process_group=0) as leader:
            wait_for(lambda: process_state(leader.pid), "unreaped exit",
                     ready=lambda state: state and state.startswith("Z"))
            case_deadline.kill_group(leader.pid, kill=self.refuse)

    def test_a_refused_kill_of_a_live_member_fails_and_names_it(self):
        with self.ready_group(CASE, "SIG_DFL") as (leader, pid):
            try:
                with self.assertRaises(PermissionError) as refused:
                    case_deadline.kill_group(leader.pid, grace=1, kill=self.refuse)
                self.assertEqual(refused.exception.errno, errno.EPERM)
                self.assertIn(f"process group {leader.pid} to stop", str(refused.exception))
                self.assertIn(str(pid), str(refused.exception))
            finally:
                case_deadline.kill_group(leader.pid)

    def test_killing_a_group_stops_its_members_and_accepts_a_gone_group(self):
        with self.ready_group(CASE, "SIG_IGN") as (leader, pid):
            case_deadline.kill_group(leader.pid)
            self.assertEqual(leader.wait(timeout=30), -signal.SIGKILL)
        self.assertIsNone(case_deadline.wait_for_group_exit(leader.pid, time.monotonic() + 30))
        case_deadline.kill_group(leader.pid)

    @contextmanager
    def ready_group(self, *case):
        with subprocess.Popen([sys.executable, "-c", *case], process_group=0,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as leader:
            self.assertTrue(select.select([leader.stdout], [], [], 30)[0], "descendant readiness")
            pid = int(leader.stdout.readline())
            self.assertEqual(os.getpgid(pid), leader.pid)
            yield leader, pid

    def assert_retired(self, leader, pid):
        self.assertTrue(select.select([leader.stdout], [], [], 0)[0], "worker still holds the pipe")
        self.assertEqual(leader.stdout.read(1), b"")
        self.assertEqual(leader.returncode, -signal.SIGTERM)
        with self.assertRaises(ChildProcessError):
            os.waitpid(leader.pid, os.WNOHANG)
        state = process_state(pid)
        self.assertTrue(state is None or state.startswith("Z"), (pid, state))

    def test_cleanup_reaps_the_leader_and_leaves_no_live_descendant(self):
        for disposition in ("SIG_DFL", "SIG_IGN"):
            with self.subTest(disposition=disposition), self.ready_group(CASE, disposition) as (leader, pid):
                if disposition == "SIG_IGN":
                    leader.terminate()
                    wait_for(lambda: process_state(leader.pid), "leader exit before escalation",
                             ready=lambda state: state and state.startswith("Z"))
                self.assertEqual(case_deadline.stop_group(leader, term_grace=1), [])
                self.assert_retired(leader, pid)

    @unittest.skipUnless(sys.platform == "linux", "Linux reports an exited main thread as a zombie")
    def test_cleanup_stops_a_worker_whose_main_thread_has_exited(self):
        with self.ready_group(THREADED_CASE) as (leader, pid):
            wait_for(lambda: process_state(pid), "main thread exit",
                     ready=lambda state: state and state.startswith("Z"))
            leader.stdin.write(b"x")
            leader.stdin.flush()
            self.assertTrue(select.select([leader.stdout], [], [], 30)[0], "worker reply")
            self.assertEqual(leader.stdout.read(1), b"x")
            self.assertEqual(case_deadline.stop_group(leader, term_grace=1), [])
            self.assert_retired(leader, pid)

    @contextmanager
    def fail_ps_once(self, command, *, after_first=False):
        with tempfile.TemporaryDirectory() as directory:
            ps = pathlib.Path(directory) / "ps"
            os.mkfifo(ps.with_suffix(".fifo"))
            script = "#!/bin/sh\n"
            if after_first:
                script += """if [ ! -e "$0.seen" ]; then
    > "$0.seen"
    PATH="${PATH#*:}" exec ps "$@"
fi
"""
            ps.write_text(script + f'rm "$0"\n{command}\n')
            ps.chmod(0o700)
            search = os.environ["PATH"]
            os.environ["PATH"] = f"{directory}{os.pathsep}{search}"
            try:
                yield
            finally:
                os.environ["PATH"] = search
            self.assertFalse(ps.exists(), "ps did not reach the injected failure")

    def test_a_late_ps_keeps_a_live_group_pending(self):
        with self.ready_group(CASE, "SIG_IGN") as (leader, pid):
            with self.subTest(signal="refused KILL"), self.fail_ps_once('read line < "$0.fifo"', after_first=True):
                with self.assertRaises(PermissionError) as refused:
                    case_deadline.kill_group(leader.pid, grace=1, kill=self.refuse)
                self.assertEqual(refused.exception.errno, errno.EPERM)
                self.assertIn(str(pid), str(refused.exception))
            with self.subTest(signal="TERM"), self.fail_ps_once('read line < "$0.fifo"', after_first=True):
                failures = case_deadline.stop_group(leader, term_grace=1)
                self.assert_retired(leader, pid)
                self.assertEqual(failures, [])

    def test_successful_escalation_preserves_a_failed_term_observation(self):
        for command, error in (('read line < "$0.fifo"', "timed out"), ("exit 7", "exit status 7")):
            with self.subTest(error=error), self.ready_group(CASE, "SIG_IGN") as (leader, pid):
                with self.fail_ps_once(command):
                    failures = case_deadline.stop_group(leader, term_grace=1)
                self.assert_retired(leader, pid)
                self.assertEqual(len(failures), 1, failures)
                self.assertIn("SIGTERM", failures[0])
                self.assertIn(error, failures[0])


if __name__ == "__main__":
    unittest.main()
