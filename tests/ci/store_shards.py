#!/usr/bin/env python3
"""Run one compiled Store root concurrently, or refresh its live-MySQL timings.

    store_shards.py run BINARY [--timeout SECONDS] [BINARY_ARGUMENTS...]
    store_shards.py native BINARY [--timeout SECONDS]
    store_shards.py aggregate BINARY [--timeout SECONDS]
    store_shards.py measure BINARY --timeout 1800 --output tests/ci/unit_test_times.json
(measure replaces only the entries of the binary's own root; see write_times)

RUI_UNIT_SHARD is zero-based i/K. Assignment belongs to the binary's partition
owner; this script owns process lifetimes and the Store dialect record join.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import contextmanager, nullcontext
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
import unit_test_metadata as metadata
from select_tests import MYSQL_QUICK, mysql_test_names
from unit_reach import names_file

SHARD_COUNT = 4
MAX_OUTPUT = 64 * 1024 * 1024
END = re.compile(rb"(?:^|\n)(OK|SKIP|FAIL[^\n]*)\r?\n")
RAM_SCRATCH = Path("/dev/shm")
MIN_RAM_SCRATCH = 1024 ** 3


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


def execute(binary, arguments, environ, timeout, label, stop=None, test_timeout=None, parallel_after=None, on_parallel=None, *, cwd=None):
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
    process = subprocess.Popen(command, env=environ, cwd=cwd,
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


def merge_records(paths):
    counts = {}
    for path in paths:
        current = live_engines.parse_record(Path(path).read_text())
        if not current or any(value < 0 for value in current.values()):
            raise ValueError(f"invalid MySQL dialect record: {path}")
        for name, value in current.items():
            counts[name] = counts.get(name, 0) + value
    return counts


def publish_record(destination, counts):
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


def name_quick_tests(binary, timeout, mysql, directory):
    selection = mysql["RUI_UNIT_ONLY"].split()
    if not any(module.startswith(MYSQL_QUICK) for module in selection):
        return
    try:
        complete = {name: value for name, value in mysql.items()
                    if name not in ("RUI_UNIT_ONLY", "RUI_UNIT_SHARD", "RUI_UNIT_EXCLUSIVE")}
        inventory = metadata.query(binary, timeout=min(30, timeout), environ=complete)
        listed = Path(directory) / "mysql.names"
        listed.write_bytes(names_file(mysql_test_names(selection, inventory)))
    except Exception as error:
        mysql["RUI_UNIT_ONLY"] = " ".join(module.removeprefix(MYSQL_QUICK) for module in selection)
        print(f"Store root: cannot narrow the MySQL selection, running whole modules: {error}", flush=True)
    else:
        del mysql["RUI_UNIT_ONLY"]
        mysql["RUI_UNIT_NAMES"] = str(listed)


@dataclass(frozen=True)
class Limits:
    timeout: float
    test_timeout: float | None
    shards: int


def configured_shards(environ, override=None):
    count = int(override if override is not None else environ.get("RUI_UNIT_SHARD_COUNT", SHARD_COUNT))
    if count < 1:
        raise ValueError("RUI_UNIT_SHARD_COUNT must be a positive integer")
    return count


def process_timeout(timeout):
    try:
        timeout = float(timeout)
    except ValueError:
        raise argparse.ArgumentTypeError(f"invalid float value: {timeout!r}") from None
    if not math.isfinite(timeout) or timeout <= 0:
        raise argparse.ArgumentTypeError("timeout must be finite and positive")
    return timeout


def launch_limits(timeout, shard_count, environ):
    test_timeout = environ.get("RUI_UNIT_TEST_TIMEOUT")
    return Limits(timeout, duration(test_timeout) if test_timeout else None, configured_shards(environ, shard_count))


def run_scoped_engines(binary, arguments, limits, sqlite, mysql):
    stop = threading.Event()

    def engine(env):
        try:
            code, counts = run_shards(binary, arguments, limits, "run", env, stop=stop)
        except BaseException:
            stop.set()
            raise
        if code:
            stop.set()
        return code, counts

    print(f"Store root: every test on SQLite alongside MySQL selection {mysql['RUI_UNIT_ONLY']}", flush=True)
    with tempfile.TemporaryDirectory(prefix="rui-store-engines-") as directory:
        name_quick_tests(binary, limits.timeout, mysql, directory)
        with cancellation(stop) as caught, ThreadPoolExecutor(max_workers=2) as pool:
            sqlite_job = pool.submit(engine, sqlite)
            mysql_job = pool.submit(engine, mysql)
            results = {job: job.result() for job in as_completed((sqlite_job, mysql_job))}
    if caught:
        return 128 + caught[0], None
    failures = [status for status, _ in results.values() if status]
    if failures:
        return next((status for status in failures if status != 130), 130), None
    return results[mysql_job]


def run_shards(binary, arguments, limits, mode, environ, output=None, *, stop=None, cwd=None):
    timeout = limits.timeout
    started = time.monotonic()
    record = environ.get(live_engines.MYSQL_RECORD)
    scoped = bool(environ.get("RUI_UNIT_ONLY") or environ.get("RUI_UNIT_NAMES"))
    if mode == "measure" and scoped:
        raise ValueError("measurement requires a complete unit root. Unset RUI_UNIT_ONLY and RUI_UNIT_NAMES.")
    scoped_mysql = scoped and mode == "run" and bool(environ.get(live_engines.MYSQL_SOCKET))
    count = limits.shards if mode in ("run", "native") else 1
    if scoped and mode in ("run", "native"):
        inventory_env = dict(environ, RUI_UNIT_SHARD="0/1")
        inventory_env.pop("RUI_UNIT_EXCLUSIVE", None)
        selected = metadata.query(binary, timeout=min(30, timeout), environ=inventory_env)
        count = min(count, max(1, len(selected) // 32))
    if stop is None:
        stop = threading.Event()
    with tempfile.TemporaryDirectory(prefix="rui-store-shards-") as directory:
        jobs = []
        records = []
        for index in range(count):
            child = dict(environ)
            child["RUI_TEST_EXACT_INACTIVITY"] = "0"
            child.pop("RUI_UNIT_SHARD", None)
            child.pop("RUI_UNIT_EXCLUSIVE", None)
            prefix = "s" if mode == "run" else "n"
            child["RUI_UNIT_MYSQL_NAMESPACE"] = f"{prefix}{os.getpid()}_{index}"
            if mode in ("run", "native"):
                child["RUI_UNIT_SHARD"] = f"{index}/{count}"
            if record:
                if mode == "run":
                    path = str(Path(directory) / f"record-{index}")
                    records.append(path)
                else:
                    path = record + f".native-{index}" if mode == "native" else record
                    Path(path).unlink(missing_ok=True)
                child[live_engines.MYSQL_RECORD] = path
            label = f"{'Store' if mode == 'run' else 'Native'} shard {index + 1}/{count}" if mode in ("run", "native") else mode
            jobs.append((child, label))
        results = []
        with cancellation(stop) as caught, live_engines.mysql_lease(environ, exclusive=mode != "native", timeout=timeout, stop=stop) as lock, ThreadPoolExecutor(max_workers=count) as pool:
            released = threading.Event()
            exclusive_count = None
            if mode == "run" and lock is not None:
                exclusive_count = len(metadata.query(binary, timeout=min(30, timeout),
                                      environ=dict(jobs[0][0], RUI_UNIT_EXCLUSIVE="1")))
            def release():
                if not released.is_set():
                    if lock is not None:
                        fcntl.flock(lock, fcntl.LOCK_SH)
                    released.set()
            if mode in ("run", "native") and not exclusive_count:
                release()
            def first():
                try:
                    result = execute(binary, arguments, jobs[0][0], timeout, jobs[0][1], stop, limits.test_timeout,
                                     exclusive_count, release if exclusive_count is not None else None, cwd=cwd)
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
                return execute(binary, arguments, child, timeout, label, stop, limits.test_timeout, cwd=cwd)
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
            return status, None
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
        if scoped_mysql and len(records) > 1:
            records = [path for path in records if Path(path).is_file()]
            if not records:
                raise ValueError("no scoped shard recorded a live MySQL check")
        counts = merge_records(records) if records else None
        print(f"{'Store root' if mode == 'run' else mode} wall: {time.monotonic() - started:.3f}s; "
              f"{sum(len(result.tests) for result in results)} tests across {count} processes", flush=True)
    return 0, counts


def workspace_eligible(mode, environ, *, hosted, platform, available_bytes):
    return (hosted and platform == "linux" and mode == "run" and available_bytes >= MIN_RAM_SCRATCH
            and not any(environ.get(name) for names in live_engines.ENGINES.values() for name in names)
            and set(environ.get(live_engines.REQUIRE, "").split(",")) <= {"", "sqlite"})


def select_workspace(mode, environ, hosted, scratch=RAM_SCRATCH):
    try:
        space = os.statvfs(scratch)
    except OSError:
        return None
    if workspace_eligible(mode, environ, hosted=hosted, platform=sys.platform,
                          available_bytes=space.f_bavail * space.f_frsize):
        return scratch
    return None


def begin_launch(mode, environ):
    if mode == "run" and (record := environ.get(live_engines.MYSQL_RECORD)):
        proof = Path(live_engines.accepted(record))
        proof.unlink(missing_ok=True)
        return proof
    return None


def run(binary, arguments, timeout, mode, environ, output=None, *, scratch=None, shard_count=None):
    proof = begin_launch(mode, environ)
    return launch(binary, arguments, process_timeout(timeout), mode, environ, output,
                  proof=proof, scratch=scratch, shard_count=shard_count)


def launch(binary, arguments, timeout, mode, environ, output, *, proof, scratch=None, shard_count=None):
    limits = launch_limits(timeout, shard_count, environ)
    if scratch is None:
        scratch = select_workspace(mode, environ, environ.get("RUNNER_ENVIRONMENT") == "github-hosted")
    if mode == "run" and (engine := environ.get("RUI_QUERY_GROWTH")):
        from query_growth import check
        with live_engines.mysql_lease(environ, exclusive=True, timeout=limits.timeout) if engine == "mysql" else nullcontext():
            check(binary, engine, environ, scratch)
    # std.testing: tmpDir uses the child working directory.
    workspace = nullcontext()
    try:
        if scratch is not None:
            workspace = tempfile.TemporaryDirectory(prefix="rui-store-tests-", dir=scratch)
    except OSError:
        pass
    with workspace as cwd:
        if cwd is not None and scratch == RAM_SCRATCH:
            print("Store scratch: hosted Linux tmpfs for the SQLite-only root", flush=True)
        if mode == "run" and (split := split_mysql(environ)):
            status, counts = run_scoped_engines(binary, arguments, limits, *split)
        else:
            status, counts = run_shards(binary, arguments, limits, mode, environ, output, cwd=cwd)
    if not status and proof:
        publish_record(proof, counts)
    return status


class CommandParser(argparse.ArgumentParser):
    def __init__(self, *, recover=False):
        super().__init__(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                         add_help=not recover)
        self.add_argument("mode", choices=("run", "native", "aggregate", "measure"))
        self.add_argument("binary")
        nargs = "?" if recover else None
        self.add_argument("--timeout", nargs=nargs, action="append")
        self.add_argument("--output", nargs=nargs, default="tests/ci/unit_test_times.json")

    def error(self, message):
        raise argparse.ArgumentError(None, message)

    def reject(self, error):
        super().error(str(error))

    def parse_command(self, argv):
        try:
            command, arguments = self.parse_known_args(argv)
        except argparse.ArgumentError as error:
            try:
                command, _ = CommandParser(recover=True).parse_known_args(recovery_tokens(argv))
            except argparse.ArgumentError:
                self.reject(error)
            return command, [], error
        return command, arguments, None


def recovery_tokens(argv):
    tokens = iter(argv)
    for token in tokens:
        if token == "--":
            yield token
            yield from tokens
            return
        name, assignment, _ = token.partition("=")
        if assignment and name and any(flag.startswith(name) for flag in ("-h", "--help")):
            yield "--help"
        else:
            yield token


def main(argv=None, *, mysql_only=None, shard_count=None):
    parser = CommandParser()
    args, arguments, syntax_error = parser.parse_command(sys.argv[1:] if argv is None else list(argv))
    environ = os.environ
    try:
        proof = begin_launch(args.mode, environ)
        if syntax_error:
            parser.reject(syntax_error)
        timeout = 1800
        for value in args.timeout or ():
            timeout = process_timeout(value)
        if args.mode == "measure" and "mysql" not in environ.get(live_engines.REQUIRE, "").split(","):
            parser.reject("measurement requires live MySQL in RUI_TEST_REQUIRE_ENGINES")
        if args.mode == "run" and mysql_only and environ.get(live_engines.MYSQL_SOCKET):
            environ = dict(environ, **{MYSQL_ONLY: mysql_only})
        return launch(args.binary, arguments, timeout, args.mode, environ, args.output,
                      proof=proof, shard_count=shard_count)
    except argparse.ArgumentTypeError as error:
        parser.reject(f"argument --timeout: {error}")
    except (OSError, ValueError) as error:
        print(f"unit root gate failed: {Path(args.binary).name}: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    mysql_only = os.environ.get(MYSQL_ONLY)
    shard_count = os.environ.get("RUI_UNIT_SHARD_COUNT")
    host_process.enter()
    sys.exit(main(mysql_only=mysql_only, shard_count=shard_count))
