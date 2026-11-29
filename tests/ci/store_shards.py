#!/usr/bin/env python3
"""Run one compiled Store root concurrently, or refresh its live-MySQL timings.

    store_shards.py run BINARY --timeout 1200 [BINARY_ARGUMENTS...]
    store_shards.py native BINARY --timeout 1200
    store_shards.py aggregate BINARY --timeout 1200
    store_shards.py measure BINARY --timeout 1800 --output tests/ci/unit_test_times.json
(measure replaces only the entries of the binary's own root; see write_times)

RUI_UNIT_SHARD is zero-based i/K. Assignment belongs to the binary's partition
owner; this script owns process lifetimes and the Store dialect record join.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import contextmanager
from dataclasses import dataclass, field
import fcntl
import json
import math
import os
from pathlib import Path
import re
import selectors
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
import host_process
import live_engines
import mysql_server
import unit_test_metadata as metadata

SHARD_COUNT = int(os.environ.get("RUI_UNIT_SHARD_COUNT", "4"))
if SHARD_COUNT < 1:
    raise ValueError("RUI_UNIT_SHARD_COUNT must be a positive integer")
MAX_OUTPUT = 64 * 1024 * 1024
END = re.compile(rb"(?:^|\n)(OK|SKIP|FAIL[^\n]*)\r?\n")


class TerminalTimes:
    def __init__(self, names, on_start=None):
        self.names = names
        self.on_start = on_start
        self.buffer = b""
        self.active = None
        self.results = []

    def feed(self, data, now):
        self.buffer += data
        while True:
            if self.active is None:
                index = len(self.results)
                if index == len(self.names):
                    return
                name = self.names[index]
                marker = f"{index + 1}/{len(self.names)} {name}...".encode()
                position = self.buffer.find(marker)
                if position == -1:
                    return
                self.active = (name, now)
                if self.on_start:
                    self.on_start(index)
                self.buffer = self.buffer[position + len(marker):]
            match = END.search(self.buffer)
            if match is None:
                return
            name, start = self.active
            self.results.append((name, max(0, now - start), match[1].decode()))
            self.active = None
            self.buffer = self.buffer[match.end():]

    def finish(self):
        if self.active is not None or len(self.names) != len(self.results):
            raise ValueError("incomplete terminal test inventory")
        return self.results


@dataclass
class Result:
    label: str
    status: int
    seconds: float
    tests: list
    diagnostic: str
    command: list = field(default_factory=list)
    failures: list = field(default_factory=list)
    interrupted: bool = False


def execute(binary, arguments, environ, timeout, label, stop=None, test_timeout=None, parallel_after=None, on_parallel=None):
    start = time.monotonic()
    def on_start(index):
        if parallel_after is not None and index == parallel_after:
            if any(state not in ("OK", "SKIP") for _, _, state in parser.results):
                if stop is not None:
                    stop.set()
            else:
                on_parallel()
    parser = TerminalTimes(metadata.query(binary, timeout=min(30, timeout), environ=environ), on_start)
    output = bytearray()
    status = None
    diagnostic = ""
    active_failure = "failed"
    interrupted = False
    command = [str(Path(binary).resolve()), *arguments]
    process = subprocess.Popen(command, env=environ,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, start_new_session=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            while selector.get_map() or process.poll() is None:
                now = time.monotonic()
                if stop is not None and stop.is_set():
                    status, diagnostic = 130, "unit root interrupted"
                    interrupted = True
                    break
                if now - start >= timeout:
                    status, diagnostic = 124, f"process deadline exceeded ({timeout:g}s)"
                    active_failure = "failed (ProcessTimeout)"
                    break
                if test_timeout and parser.active and now - parser.active[1] >= test_timeout:
                    status, diagnostic = 124, f"test timeout ({test_timeout:g}s): {parser.active[0]}"
                    active_failure = "failed (TestTimeout)"
                    break
                for key, _ in selector.select(min(0.1, max(0, timeout - (now - start)))):
                    data = os.read(key.fd, 65536)
                    if not data:
                        selector.unregister(key.fileobj)
                        continue
                    output.extend(data)
                    if len(output) > MAX_OUTPUT:
                        status, diagnostic = 1, "unit root output exceeds size limit"
                        break
                    parser.feed(data, time.monotonic())
                if status is not None:
                    break
        if status is None:
            status = process.wait()
        if status == 0:
            try:
                parser.finish()
                if on_parallel:
                    on_parallel()
            except ValueError as error:
                status, diagnostic = 1, str(error)
    finally:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
        process.stdout.close()
    failures = [(name, "failed" + state.removeprefix("FAIL"))
                for name, _, state in parser.results if state.startswith("FAIL")]
    if status and not interrupted and parser.active:
        how = active_failure
        if status < 0:
            try:
                signame = signal.Signals(-status).name
            except ValueError:
                signame = f"SIG{-status}"
            how = f"terminated with signal {signame}"
        failures.append((parser.active[0], how))
    if status:
        diagnostic = output.decode("utf-8", errors="replace") + "\n" + diagnostic
    return Result(label, status, time.monotonic() - start, parser.results, diagnostic, command, failures, interrupted)


def merge_records(paths, destination):
    counts = {}
    for path in paths:
        current = live_engines.parse_record(Path(path).read_text())
        if not current or any(value < 0 for value in current.values()):
            raise ValueError(f"invalid MySQL dialect record: {path}")
        for name, value in current.items():
            counts[name] = counts.get(name, 0) + value
    destination = Path(destination)
    temporary = destination.with_name(destination.name + f".{os.getpid()}.tmp")
    try:
        temporary.write_text(" ".join(f"{name}={value}" for name, value in sorted(counts.items())) + "\n")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def root_of(name):
    return "store" if name.startswith("store.") else "native"


def write_times(path, measured):
    roots = {root_of(name) for name in measured}
    if len(roots) != 1:
        raise ValueError("measurement must name tests of exactly one unit root")
    [root] = roots
    destination = Path(path)
    existing = json.loads(destination.read_text()) if destination.exists() else {}
    merged = {name: seconds for name, seconds in existing.items() if root_of(name) != root}
    merged.update(measured)
    temporary = destination.with_name(destination.name + f".{os.getpid()}.tmp")
    try:
        temporary.write_text(json.dumps(merged, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def report(result):
    passed = sum(state == "OK" for _, _, state in result.tests)
    skipped = sum(state == "SKIP" for _, _, state in result.tests)
    print(f"{result.label}: {passed} passed, {skipped} skipped, {result.seconds:.3f}s; exit {result.status}", flush=True)
    if not result.status:
        observed = sorted(((name, seconds) for name, seconds, state in result.tests if state == "OK"),
                          key=lambda item: (-item[1], item[0]))[:5]
        for name, seconds in observed:
            print(f"{result.label} slow test: {seconds:.3f}s observed; {name}", flush=True)
        return
    for index, (name, how) in enumerate(result.failures):
        print(f"error: '{name}' {how}", file=sys.stderr)
        if index == 0 and result.diagnostic:
            print("\n".join("  " + line for line in result.diagnostic.splitlines()), file=sys.stderr)
        print(f"failed command: {shlex.join(result.command)}", file=sys.stderr, flush=True)
    if not result.failures:
        if result.diagnostic:
            print("\n".join("  " + line for line in result.diagnostic.splitlines()), file=sys.stderr)
        if result.command:
            if not result.interrupted:
                print(f"unit root gate failed: {Path(result.command[0]).name}: exit {result.status}", file=sys.stderr)
            print(f"failed command: {shlex.join(result.command)}", file=sys.stderr, flush=True)


def duration(text):
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)(ns|us|ms|s|m|h)?", text)
    if not match:
        raise ValueError(f"invalid test timeout: {text}")
    return float(match[1]) * {None: 1, "ns": 1e-9, "us": 1e-6, "ms": 1e-3, "s": 1, "m": 60, "h": 3600}[match[2]]


@contextmanager
def cancellation(stop):
    previous = {}
    caught = []
    def cancel(signum, frame):
        caught.append(signum)
        stop.set()
    if threading.current_thread() is threading.main_thread():
        for signum in (signal.SIGINT, signal.SIGTERM):
            previous[signum] = signal.signal(signum, cancel)
    try:
        yield caught
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)


MYSQL_ONLY = "RUI_STORE_MYSQL_ONLY"
MYSQL_ISOLATION = "RUI_STORE_ISOLATE_MYSQL"
EXCLUSIVE = "RUI_UNIT_EXCLUSIVE"
ORDINARY = "RUI_UNIT_ORDINARY"


def split_mysql(environ):
    prefixes = environ.get(MYSQL_ONLY, "").strip()
    if not prefixes or not environ.get(live_engines.MYSQL_SOCKET):
        return None
    sqlite = {name: value for name, value in environ.items()
              if name not in live_engines.ENGINES["mysql"] and name != MYSQL_ONLY}
    engines = [engine for engine in environ.get(live_engines.REQUIRE, "").split(",") if engine and engine != "mysql"]
    if engines:
        sqlite[live_engines.REQUIRE] = ",".join(engines)
    else:
        sqlite.pop(live_engines.REQUIRE, None)
    mysql = {name: value for name, value in environ.items() if name != MYSQL_ONLY}
    mysql["RUI_UNIT_ONLY"] = prefixes
    return sqlite, mysql


def run_scoped_engines(binary, arguments, timeout, sqlite, mysql, output, mysql_isolation):
    record = mysql.get(live_engines.MYSQL_RECORD)
    if record:
        Path(live_engines.accepted(record)).unlink(missing_ok=True)
    stop = threading.Event()

    def engine(env):
        try:
            code = run(binary, arguments, timeout, "run", env, output, stop=stop, mysql_isolation=mysql_isolation)
        except BaseException:
            stop.set()
            raise
        if code:
            stop.set()
        return code

    print(f"Store root: every test on SQLite alongside MySQL selection {mysql['RUI_UNIT_ONLY']}", flush=True)
    with tempfile.TemporaryDirectory(prefix="rui-store-engines-", dir=Path(record).parent if record else None) as directory:
        if record:
            mysql[live_engines.MYSQL_RECORD] = str(Path(directory) / "mysql")
        with cancellation(stop) as caught, ThreadPoolExecutor(max_workers=2) as pool:
            running = [pool.submit(engine, env) for env in (sqlite, mysql)]
            statuses = [worker.result() for worker in as_completed(running)]
        if caught:
            return 128 + caught[0]
        if any(statuses):
            return next((status for status in statuses if status not in (0, 130)), 130)
        if record:
            proof = Path(live_engines.accepted(mysql[live_engines.MYSQL_RECORD]))
            proof.replace(live_engines.accepted(record))
    return 0


def isolated_mysql(binary, arguments, timeout, environ, output, stop, selected, exclusive):
    record = environ.get(live_engines.MYSQL_RECORD)
    password = environ.get(live_engines.MYSQL_ROOT_PASSWORD)
    if not password:
        raise ValueError("isolated MySQL requires the primary fixture password")
    if record:
        Path(live_engines.accepted(record)).unlink(missing_ok=True)
    inventory = dict(environ, RUI_UNIT_SHARD="0/1", **{ORDINARY: "1"})
    ordinary = metadata.query(binary, timeout=min(30, timeout), environ=inventory)
    if Counter(exclusive + ordinary) != Counter(selected):
        raise ValueError("isolated MySQL phases do not cover the selected test inventory")

    with tempfile.TemporaryDirectory(prefix="rui-mysql-phase-") as directory, cancellation(stop) as caught:
        root = Path(directory)
        socket = root / "socket"
        socket.mkdir()
        name = root.name
        try:
            try:
                mysql_server.start(name, str(socket), password, *mysql_server.UNIT_SERVER,
                                   command=mysql_server.UNIT_SERVER_COMMAND)
                mysql_server.wait_ready(name)
            except subprocess.CalledProcessError as error:
                reason = (error.stderr or "docker exited without diagnostics").replace(password, "[redacted]")
                raise ValueError(f"isolated MySQL server failed to start: {reason.strip()[:800]}") from None
            ordinary_env = dict(environ)
            exclusive_env = dict(environ, **{live_engines.MYSQL_SOCKET: mysql_server.socket_path(str(socket))})
            phases = [(ORDINARY, ordinary_env), (EXCLUSIVE, exclusive_env)]
            if record:
                for phase, env in phases:
                    env[live_engines.MYSQL_RECORD] = str(root / phase)
            print(f"Live MySQL: {len(exclusive)} tests on an isolated server alongside {len(ordinary)} ordinary tests", flush=True)

            def execute_phase(phase, env):
                try:
                    code = run(binary, arguments, timeout, "run", env, output, stop=stop, phase=phase)
                except BaseException:
                    stop.set()
                    raise
                if code:
                    stop.set()
                return code

            with ThreadPoolExecutor(max_workers=2) as pool:
                running = [pool.submit(execute_phase, phase, env) for phase, env in phases]
                statuses = [worker.result() for worker in as_completed(running)]
            if caught:
                return 128 + caught[0]
            if any(statuses):
                return next((status for status in statuses if status not in (0, 130)), 130)
            if record:
                proofs = [live_engines.accepted(env[live_engines.MYSQL_RECORD]) for _, env in phases]
                proofs = [path for path in proofs if Path(path).is_file()]
                if not proofs:
                    raise ValueError("no isolated phase recorded a live MySQL check")
                merge_records(proofs, live_engines.accepted(record))
        finally:
            subprocess.run(["docker", "rm", "-f", name], check=False, capture_output=True, timeout=30)
    return 0


def run(binary, arguments, timeout, mode, environ, output=None, *, stop=None, mysql_isolation=False, phase=None):
    if mode == "run" and (split := split_mysql(environ)):
        return run_scoped_engines(binary, arguments, timeout, *split, output, mysql_isolation)
    started = time.monotonic()
    record = environ.get(live_engines.MYSQL_RECORD)
    scoped = bool(environ.get("RUI_UNIT_ONLY"))
    scoped_mysql = scoped and mode == "run" and bool(environ.get(live_engines.MYSQL_SOCKET))
    count = 1 if scoped else SHARD_COUNT if mode in ("run", "native") else 1
    selected = None
    inventory_env = dict(environ, RUI_UNIT_SHARD="0/1")
    inventory_env.pop(EXCLUSIVE, None)
    inventory_env.pop(ORDINARY, None)
    if scoped_mysql:
        selected = metadata.query(binary, timeout=min(30, timeout), environ=inventory_env)
        # Avoid starting several database fixtures for a narrow witness. A
        # broad selection can use the same balanced workers as the full root.
        count = min(SHARD_COUNT, max(1, len(selected) // 32))
    if phase == EXCLUSIVE:
        count = 1
    if stop is None:
        stop = threading.Event()
    if mysql_isolation and mode == "run" and count > 1 and environ.get(live_engines.MYSQL_SOCKET):
        exclusive = metadata.query(binary, timeout=min(30, timeout), environ=dict(inventory_env, **{EXCLUSIVE: "1"}))
        if exclusive:
            if selected is None:
                selected = metadata.query(binary, timeout=min(30, timeout), environ=inventory_env)
            return isolated_mysql(binary, arguments, timeout, environ, output, stop, selected, exclusive)
    test_timeout = duration(environ["RUI_UNIT_TEST_TIMEOUT"]) if environ.get("RUI_UNIT_TEST_TIMEOUT") else None
    with tempfile.TemporaryDirectory(prefix="rui-store-shards-") as directory:
        jobs = []
        records = []
        for index in range(count):
            child = dict(environ)
            child["RUI_TEST_EXACT_INACTIVITY"] = "0"
            child.pop("RUI_UNIT_SHARD", None)
            child.pop(EXCLUSIVE, None)
            child.pop(ORDINARY, None)
            if phase:
                child[phase] = "1"
            prefix = "e" if phase == EXCLUSIVE else "s" if mode == "run" else "n"
            child["RUI_UNIT_MYSQL_NAMESPACE"] = f"{prefix}{os.getpid()}_{index}"
            if mode in ("run", "native"):
                child["RUI_UNIT_SHARD"] = f"{index}/{count}"
            if record:
                if mode == "run":
                    path = str(Path(directory) / f"record-{index}")
                elif mode == "native":
                    path = record + f".native-{index}"
                else:
                    path = record
                Path(path).unlink(missing_ok=True)
                child[live_engines.MYSQL_RECORD] = path
                records.append(path)
            label = f"{'Store' if mode == 'run' else 'Native'} shard {index + 1}/{count}" if mode in ("run", "native") else mode
            if phase == EXCLUSIVE:
                label = "Store isolated MySQL phase"
            jobs.append((child, label))
        if record and mode != "native":
            Path(live_engines.accepted(record) if mode == "run" else record).unlink(missing_ok=True)
        results = []
        with cancellation(stop) as caught, live_engines.mysql_lease(environ, exclusive=mode != "native", timeout=timeout, stop=stop) as lock, ThreadPoolExecutor(max_workers=count) as pool:
            released = threading.Event()
            # Without the live MySQL server, these tests have no shared state.
            exclusive_count = None
            if mode == "run" and lock is not None and phase is None:
                exclusive_count = len(metadata.query(binary, timeout=min(30, timeout),
                                      environ=dict(jobs[0][0], RUI_UNIT_EXCLUSIVE="1")))
            def release():
                if not released.is_set():
                    if lock is not None and phase != EXCLUSIVE:
                        fcntl.flock(lock, fcntl.LOCK_SH)
                    released.set()
            if mode in ("run", "native") and not exclusive_count:
                release()
            def first():
                try:
                    result = execute(binary, arguments, jobs[0][0], timeout, jobs[0][1], stop, test_timeout,
                                     exclusive_count, release if exclusive_count is not None else None)
                    if result.status:
                        stop.set()
                    return result
                except BaseException:
                    stop.set()
                    raise
                finally:
                    released.set()
            def peer(child, label):
                released.wait()
                if stop.is_set():
                    return Result(label, 130, 0, [], "cancelled before exclusive phase completed")
                return execute(binary, arguments, child, timeout, label, stop, test_timeout)
            futures = [pool.submit(first), *[pool.submit(peer, child, label) for child, label in jobs[1:]]]
            try:
                for future in as_completed(futures):
                    result = future.result()
                    results.append(result)
                    report(result)
            except BaseException:
                stop.set()
                raise
        status = (128 + caught[0]) if caught else next((result.status for result in results if result.status), 0)
        if status:
            return status
        if mode == "measure":
            results_by_name = {name: seconds for name, seconds, state in results[0].tests if state in ("OK", "SKIP")}
            if len(results_by_name) != len(results[0].tests):
                raise ValueError("measurement requires a complete successful inventory with unique names")
            write_times(output, results_by_name)
            total = sum(results_by_name.values())
            top = sorted(results_by_name.items(), key=lambda item: (-item[1], item[0]))[:20]
            print(f"Measured {len(results_by_name)} tests: total {total:.3f}s; top 20 {(sum(seconds for _, seconds in top) / total if total else 0):.1%}")
            for name, seconds in top:
                print(f"{seconds:.3f}s {name}")
        if record and mode == "run":
            if phase or scoped_mysql and count > 1:
                # Some scoped shards may contain only SQLite-only checks.
                # Their runnable inventory still passed, and at least one
                # shard must have produced the live-engine proof.
                records = [path for path in records if Path(path).is_file()]
                if not records and not phase:
                    raise ValueError("no scoped shard recorded a live MySQL check")
            if records:
                merge_records(records, live_engines.accepted(record))
        print(f"{'Store root' if mode == 'run' else mode} wall: {time.monotonic() - started:.3f}s; "
              f"{sum(len(result.tests) for result in results)} tests across {count} processes", flush=True)
    return 0


def main(argv=None, *, mysql_only=None, mysql_isolation=False):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=("run", "native", "aggregate", "measure"))
    parser.add_argument("binary")
    parser.add_argument("--timeout", type=float, default=1200)
    parser.add_argument("--output", default="tests/ci/unit_test_times.json")
    args, arguments = parser.parse_known_args(argv)
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("timeout must be finite and positive")
    if args.mode == "measure" and "mysql" not in os.environ.get(live_engines.REQUIRE, "").split(","):
        parser.error("measurement requires live MySQL in RUI_TEST_REQUIRE_ENGINES")
    environ = os.environ
    if args.mode == "run" and mysql_only and environ.get(live_engines.MYSQL_SOCKET):
        environ = dict(environ, **{MYSQL_ONLY: mysql_only})
    try:
        return run(args.binary, arguments, args.timeout, args.mode, environ, args.output, mysql_isolation=mysql_isolation)
    except (OSError, ValueError) as error:
        print(f"unit root gate failed: {Path(args.binary).name}: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    # Only this launcher needs the selection. Keep fixture sanitization at
    # the process boundary and pass the selection directly to its owner.
    mysql_only = os.environ.get(MYSQL_ONLY)
    mysql_isolation = os.environ.get(MYSQL_ISOLATION) == "true"
    host_process.enter()
    sys.exit(main(mysql_only=mysql_only, mysql_isolation=mysql_isolation))
