
from contextlib import contextmanager
import collections
import errno
import fcntl
import json
import os
import pty
import resource
import select
import selectors
import signal
import socket
import struct
import subprocess
import sys
import termios
import threading
import time

from host_process import WAIT_HOOKS, dispose_all, stop_process
from terminal_leader import HEADER, LIMITS, frame


COLUMNS, ROWS = 80, 50
CAPTURES = {}
PTY_MASTERS = {}
PTY_LOCK = threading.RLock()
MASTERS = {}
ANSWERS = {}
LEADERS = {}
STARTING = threading.Lock()


def register_capture(master, capture):
    with PTY_LOCK:
        CAPTURES[master] = capture
        if master in PTY_MASTERS:
            PTY_MASTERS[master] = threading.current_thread()


def drain_ready(master, feed):
    for _ in range(16):
        if not select.select([master], [], [], 0)[0]:
            return False
        try:
            chunk = os.read(master, 65536)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            return False
        if not chunk:
            return False
        feed(chunk)
    return True


def capture_descriptors():
    with PTY_LOCK:
        return [master for master, owner in PTY_MASTERS.items()
                if owner is threading.current_thread() and master in CAPTURES]


def drain_captures():
    with PTY_LOCK:
        for master in capture_descriptors():
            capture = CAPTURES.get(master)
            if capture is not None:
                drain_ready(master, capture.feed)


WAIT_HOOKS.append((drain_captures, capture_descriptors))


def open_pty(columns=COLUMNS, rows=ROWS, cell_pixels=(0, 0)):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, columns * cell_pixels[0], rows * cell_pixels[1]))
    with PTY_LOCK:
        PTY_MASTERS[master] = None
        MASTERS[slave] = master
    return master, slave


def close_pty(*fds):
    with PTY_LOCK:
        for fd in fds:
            CAPTURES.pop(fd, None)
            if fd in PTY_MASTERS:
                del PTY_MASTERS[fd]
                for slave, master in list(MASTERS.items()):
                    if master == fd:
                        del MASTERS[slave]
                for master, answer in list(ANSWERS.items()):
                    if master == fd or answer == fd:
                        del ANSWERS[master]
            MASTERS.pop(fd, None)
            os.close(fd)


def write_all(fd, data, *, timeout=5, write=os.write):
    view, sent = memoryview(data), 0
    deadline = time.monotonic() + timeout
    while sent < len(view):
        try:
            count = write(fd, view[sent:])
        except BlockingIOError:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([], [fd], [], remaining)[1]:
                raise TimeoutError(f"terminal write stayed blocked after {sent} of {len(view)} bytes")
            continue
        except OSError as error:
            if error.errno == errno.EIO:
                return
            raise
        if count <= 0:
            raise OSError(f"terminal write made no progress after {sent} of {len(view)} bytes")
        sent += count


def answers_to(master):
    def write(data):
        write_all(ANSWERS.get(master, master), data)
    return write


def read_into(master, feed):
    def pump(timeout):
        if not select.select([master], [], [], timeout)[0]:
            return False
        chunk = os.read(master, 65536)
        assert chunk, "terminal closed before the resize repaint"
        feed(chunk)
        return True
    return pump


def resize_live(master, capture, columns, rows, *, pump=None, signal_process=None, on_silent=None, timeout=15):
    from terminal_screen import CELL_PIXELS
    pump = pump or read_into(master, capture.feed)
    generation, reset = capture.generation, capture.reset_generation
    fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack(
        "HHHH", rows, columns, columns * CELL_PIXELS[0], rows * CELL_PIXELS[1]))
    capture.resize(columns, rows)
    if signal_process is not None:
        signal_process.send_signal(signal.SIGWINCH)
    deadline = time.monotonic() + timeout
    while not (capture.generation > generation and capture.frame_reset_generation > reset):
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not pump(remaining):
            if on_silent is not None:
                on_silent()
            raise AssertionError(("resize repaint", columns, rows, capture.reset_generation,
                                  capture.frame_reset_generation, capture.completed))
    return capture.completed


def spawn(args, *, stdin=None, stdout=None, stderr=None, env=None, cwd=None, pass_fds=(),
          default_signals=(), rlimits=None):
    terminal = next((s for s in (stdin, stdout, stderr) if isinstance(s, int) and s >= 0 and os.isatty(s)), None)
    if terminal is None:
        raise ValueError("spawn runs a process on a PTY; none of its streams is one")
    if isinstance(stdout, int) and stdout in MASTERS:
        if isinstance(stdin, int) and stdin in MASTERS and stdin != stdout:
            ANSWERS[MASTERS[stdout]] = MASTERS[stdin]
        else:
            ANSWERS.pop(MASTERS[stdout], None)
    leader = leader_for(terminal)
    sources, opened, ends = [], [], [None, None, None]
    for number, stream in enumerate((stdin, stdout, stderr)):
        if stream is None:
            stream = number
        elif stream == subprocess.DEVNULL:
            stream = os.open(os.devnull, os.O_RDWR)
            opened.append(stream)
        elif stream == subprocess.PIPE:
            read, write = os.pipe()
            ours, stream = (write, read) if number == 0 else (read, write)
            opened.append(stream)
            ends[number] = os.fdopen(ours, "wb" if number == 0 else "rb", buffering=0)
        sources.append(stream)
    limits = {number: resource.getrlimit(number) for number in LIMITS}
    limits.update(rlimits or {})
    umask = os.umask(0)
    os.umask(umask)
    request = {
        "args": [os.fspath(a) for a in args],
        "env": {
            "RUI_TEST_UPGRADE_RELEASES_URL": "",
            **(os.environ if env is None else env),
            "RUI_TEST_SETTLE": "1",
        },
        "cwd": None if cwd is None else os.fspath(cwd), "umask": umask, "limits": sorted(limits.items()),
        "targets": [0, 1, 2, *pass_fds], "mask": sorted(signal.pthread_sigmask(signal.SIG_BLOCK, [])),
        "ignored": [int(s) for s in signal.valid_signals() if signal.getsignal(s) == signal.SIG_IGN],
        "default_signals": [int(s) for s in default_signals],
    }
    try:
        try:
            reply = leader.request({"spawn": request}, sources + list(pass_fds))
        except LeaderGone:
            leader = leader_for(terminal, gone=leader)
            reply = leader.request({"spawn": request}, sources + list(pass_fds))
    finally:
        for fd in opened:
            os.close(fd)
    if "pid" not in reply:
        for end in ends:
            if end is not None:
                end.close()
        raise OSError(reply["errno"], os.strerror(reply["errno"]), reply["filename"])
    return TerminalProcess(leader, reply["pid"], request["args"], *ends)


def leader_for(terminal, gone=None):
    with STARTING:
        for device, leader in list(LEADERS.items()):
            if leader is gone or leader.process.poll() is not None:
                leader.close()
                del LEADERS[device]
        device = os.fstat(terminal).st_rdev
        if device not in LEADERS:
            LEADERS[device] = Leader(terminal)
        return LEADERS[device]


class LeaderGone(Exception):
    """A leader ended through hangup before it read a request."""


class Leader:

    def __init__(self, terminal):
        ours, theirs = socket.socketpair()
        self.terminal = os.dup(terminal)
        try:
            self.process = subprocess.Popen([sys.executable, "-I", "-S", "-c",
                "import sys; sys.path.insert(0, sys.argv[1]); import terminal_leader; "
                "sys.exit(terminal_leader.lead(int(sys.argv[2])))",
                os.path.dirname(os.path.abspath(__file__)), str(theirs.fileno())],
                stdin=terminal, stdout=subprocess.DEVNULL, start_new_session=True, pass_fds=(theirs.fileno(),))
        except BaseException:
            os.close(self.terminal)
            ours.close()
            theirs.close()
            raise
        theirs.close()
        self.channel = ours
        self.buffer = b""
        self.statuses = {}
        self.replies = collections.deque()
        self.ended = self.reading = False
        self.turn = threading.Condition()
        self.requests = threading.Lock()
        try:
            ready = self.reply()
            if not ready["ready"]:
                raise OSError(ready["errno"], "test PTY leader could not own its terminal")
        except BaseException:
            self.channel.close()
            self.process.wait()
            os.close(self.terminal)
            raise

    def pump(self, deadline):
        with self.turn:
            if self.reading:
                self.turn.wait(None if deadline is None else max(0, deadline - time.monotonic()))
                return
            self.reading = True
        try:
            while len(self.buffer) < HEADER.size or len(self.buffer) < HEADER.size + HEADER.unpack_from(self.buffer)[0]:
                if self.ended:
                    return
                wait = None if deadline is None else max(0, deadline - time.monotonic())
                if not select.select([self.channel], [], [], wait)[0]:
                    return
                data = self.channel.recv(65536)
                self.buffer += data
                self.ended = not data
            (size,) = HEADER.unpack_from(self.buffer)
            message = json.loads(self.buffer[HEADER.size:HEADER.size + size])
            self.buffer = self.buffer[HEADER.size + size:]
            if "exit" in message:
                self.statuses[message["exit"]] = message["status"]
            else:
                self.replies.append(message)
        finally:
            with self.turn:
                self.reading = False
                self.turn.notify_all()

    def reply(self):
        while not self.replies:
            if self.ended:
                raise RuntimeError(f"test PTY leader {self.process.pid} exited")
            self.pump(None)
        return self.replies.popleft()

    def request(self, message, fds=()):
        with self.requests:
            try:
                if fds:
                    socket.send_fds(self.channel, [frame(message)], fds)
                else:
                    self.channel.sendall(frame(message))
                return self.reply()
            except (BrokenPipeError, ConnectionResetError, RuntimeError):
                if self.process.wait() != 0:
                    raise
                raise LeaderGone(self.process.pid) from None

    def status(self, pid, deadline):
        while pid not in self.statuses:
            if self.ended:
                raise RuntimeError(f"test PTY leader {self.process.pid} exited ({self.process.wait()}) before reporting {pid}")
            self.pump(deadline)
            if pid not in self.statuses and deadline is not None and time.monotonic() >= deadline:
                return None
        return self.statuses[pid]

    def close(self):
        while not self.ended:
            self.pump(None)
        self.channel.close()
        os.close(self.terminal)


class TerminalProcess:

    def __init__(self, leader, pid, args, stdin, stdout, stderr):
        self.leader, self.pid, self.args = leader, pid, args
        self.stdin, self.stdout, self.stderr = stdin, stdout, stderr
        self.returncode = None
        self.collected = {}
        self.output = None

    def poll(self):
        return self.settle(time.monotonic())

    def wait(self, timeout=None):
        if self.settle(None if timeout is None else time.monotonic() + timeout) is None:
            raise subprocess.TimeoutExpired(self.args, timeout)
        return self.returncode

    def settle(self, deadline):
        if self.returncode is None:
            status = self.leader.status(self.pid, deadline)
            if status is not None:
                self.returncode = os.waitstatus_to_exitcode(status)
        return self.returncode

    def send_signal(self, number):
        if self.poll() is None:
            self.leader.request({"signal": self.pid, "number": int(number)})

    def kill(self):
        self.send_signal(signal.SIGKILL)

    def communicate(self, timeout=None):
        deadline = None if timeout is None else time.monotonic() + timeout
        ends = [end for end in (self.stdout, self.stderr) if end is not None]
        with selectors.DefaultSelector() as selector:
            for end in ends:
                self.collected.setdefault(end, [])
                if not end.closed:
                    selector.register(end, selectors.EVENT_READ)
            while selector.get_map():
                remaining = None if deadline is None else deadline - time.monotonic()
                if remaining is not None and remaining <= 0:
                    raise subprocess.TimeoutExpired(self.args, timeout)
                for key, _ in selector.select(remaining):
                    data = os.read(key.fd, 65536)
                    if data:
                        self.collected[key.fileobj].append(data)
                    else:
                        selector.unregister(key.fileobj)
                        key.fileobj.close()
        self.wait(None if deadline is None else max(0, deadline - time.monotonic()))
        return tuple(None if end is None else b"".join(self.collected[end]) for end in (self.stdout, self.stderr))


class TerminalOutput:

    def __init__(self, process, master, feed, collected=None, condition=None):
        self.process, self.master, self.feed, self.collected = process, master, feed, collected
        self.condition = condition if condition is not None else threading.Condition()
        self.error, self.complete = None, False
        os.set_blocking(master, False)
        self.thread = threading.Thread(target=self._read, name="terminal-output", daemon=True)
        self.thread.start()

    def _read(self):
        try:
            while self.process.poll() is None:
                if select.select([self.master], [], [], .05)[0]:
                    drain_ready(self.master, self.feed)
            while drain_ready(self.master, self.feed):
                pass
        except BaseException as caught:
            with self.condition:
                self.error = caught
        try:
            if self.collected is not None:
                self.collected(self.error)
        except BaseException as caught:
            with self.condition:
                if self.error is None:
                    self.error = caught
                elif caught is not self.error:
                    self.error.add_note(f"Terminal collection callback also failed: {caught!r}")
        finally:
            with self.condition:
                self.complete = True
                self.condition.notify_all()

    def check(self):
        with self.condition:
            if self.error is not None:
                raise self.error

    def close(self):
        self.thread.join(5)
        if self.thread.is_alive():
            raise TimeoutError(f"terminal output collection did not stop for {self.process.pid}")
        self.check()


@contextmanager
def terminal_process(args, *, env, cwd=None, columns=COLUMNS, rows=ROWS, feed=None, collected=None, condition=None, eof=False,
                     cell_pixels=(0, 0)):
    master, slave = open_pty(columns, rows, cell_pixels)
    process, output = None, None
    try:
        process = spawn(args, env=env, cwd=cwd, stdin=slave, stdout=slave, stderr=slave)
        if eof:
            close_pty(slave)
            slave = None
        if feed is not None:
            output = process.output = TerminalOutput(process, master, feed, collected, condition)
        yield process, master
    finally:
        dispose_all(lambda: stop_process(process, timeout=5) if process is not None else None,
                    lambda: output.close() if output is not None else None,
                    lambda: close_pty(master), lambda: close_pty(slave) if slave is not None else None)
