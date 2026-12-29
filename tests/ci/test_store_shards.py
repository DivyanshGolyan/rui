from contextlib import contextmanager, nullcontext, redirect_stderr, redirect_stdout
import errno
import io
import json
import os
import re
import signal
from pathlib import Path
import subprocess
import shutil
import sys
import tempfile
import threading
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import store_shards as shards
from unit_reach import names_file
import unit_test_names as inventories
import unit_test_runner

ROOT = Path(__file__).resolve().parents[2]


class TerminalTimesTest(unittest.TestCase):
    def test_split_markers_and_diagnostics(self):
        parser = shards.TerminalTimes(["store.test.first", "store.test.second"])
        parser.feed(b"1/2 store.test.first..", 1)
        parser.feed(b".warning: diagnostic\n", 2)
        parser.feed(b"OK\n2/2 store.test.second...", 5)
        parser.feed(b"OK\nAll 2 tests passed.\n", 8)
        self.assertEqual(parser.finish(), [("store.test.first", 3, "OK"), ("store.test.second", 3, "OK")])

    def test_ellipsis_in_name_is_not_the_progress_delimiter(self):
        name = "store.rsql.test.row_number() OVER (ORDER BY ...) is the one window"
        data = f"1/1 {name}...OK\n".encode()
        for split in range(len(data) + 1):
            parser = shards.TerminalTimes([name])
            parser.feed(data[:split], 1)
            parser.feed(data[split:], 2)
            self.assertEqual(parser.finish()[0][0], name)

    def test_incomplete_and_nonsequential_output_fails_closed(self):
        for data in (b"", b"1/1 t...", b"2/2 t...OK\n"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                parser = shards.TerminalTimes(["t"])
                parser.feed(data, 1)
                parser.finish()


class ExclusiveOwnerTest(unittest.TestCase):
    def test_every_server_global_mutator_is_in_the_exclusive_owner(self):
        import flake_sources
        sources = {
            "store.mysql_testing.test.": (ROOT / "src/store/mysql_testing.zig").read_text(),
            "store.engine_contract.test.": (ROOT / "src/store/engine_contract.zig").read_text(),
        }
        bodies = {}
        test_blocks = []
        for prefix, source in sources.items():
            _, tests, declarations = flake_sources.zig_blocks(source)
            for start, end, name in declarations:
                bodies.setdefault(name, source[start:end])
            test_blocks.extend((prefix, source[start:end], name) for start, end, name in tests)
        global_functions = {name for name, body in bodies.items() if "SET GLOBAL" in body}
        while True:
            callers = {name for name, body in bodies.items()
                       if any(re.search(r"\b" + re.escape(callee) + r"\s*\(", body) for callee in global_functions)}
            if callers <= global_functions:
                break
            global_functions |= callers
        expected = {prefix + name for prefix, body, name in test_blocks if "SET GLOBAL" in body or
                    any(re.search(r"\b" + re.escape(callee) + r"\s*\(", body) for callee in global_functions)}
        owner = (ROOT / "src/unit_test_partition.zig").read_text().split("pub fn exclusive(", 1)[1].split("fn fixedOwner", 1)[0]
        registered = set(re.findall(r'^\s*"(store\.mysql [^"\n]+)",', owner, re.MULTILINE))
        registered = {"store.mysql_testing.test." + name for name in registered}
        registered |= set(re.findall(r'^\s*"(store\.engine_contract\.test\.[^"\n]+)",', owner, re.MULTILINE))
        self.assertTrue(expected)
        self.assertEqual(registered, expected)


class LauncherTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="store shard tests ")
        self.addCleanup(self.tmp.cleanup)
        self.directory = Path(self.tmp.name)
        self.binary = self.directory / "fake runner"

    def script(self, text, names=None):
        if names is None:
            names = list(dict.fromkeys(re.findall(r"(?:store\.test\.|test\.)[a-z]+", text)))
        if names == "exclusive":
            inventory = "    i = int(os.environ.get('RUI_UNIT_SHARD', '0/1').split('/')[0])\n    names = (['store.test.exclusive'] if i == 0 else []) + ['store.test.normal' + str(i)]\n"
        elif names == "wide":
            inventory = ("    index,count = map(int, os.environ['RUI_UNIT_SHARD'].split('/'))\n"
                         "    names = ['store.test.case' + str(i) for i in range(160) if i % count == index]\n")
        else:
            inventory = "    names = ['store.test.' + os.environ['RUI_UNIT_SHARD'].split('/')[0]]\n" if names == "shard" else f"    names = {names!r}\n"
        preamble = (
            "import sys, os, struct\n"
            "if '--listen=-' in sys.argv:\n"
            + inventory +
            ("    if 'RUI_UNIT_EXCLUSIVE' in os.environ: names = ['store.test.exclusive']\n" if names == "exclusive" else "    if 'RUI_UNIT_EXCLUSIVE' in os.environ: names = []\n") +
            "    strings = b'\\0'; offsets = []\n"
            "    for name in names:\n"
            "        offsets.append(len(strings)); strings += name.encode() + b'\\0'\n"
            "    body = struct.pack('<II',len(strings),len(names)) + b''.join(struct.pack('<I',i) for i in offsets) + bytes(4*len(names)) + strings\n"
            "    sys.stdin.buffer.read()\n"
            "    sys.stdout.buffer.write(struct.pack('<II',3,len(body)) + body)\n"
            "    raise SystemExit(0)\n"
        )
        self.binary.write_text(f"#!{sys.executable}\n" + preamble + text)
        self.binary.chmod(0o755)
        return str(self.binary)

    def test_workspace_checks_runner_mode_engines_and_available_space(self):
        enough = shards.MIN_RAM_SCRATCH
        sqlite = {shards.live_engines.REQUIRE: "sqlite"}
        cases = (
            (True, "linux", "run", sqlite, enough, True),
            (True, "linux", "run", {}, enough, True),
            (False, "linux", "run", sqlite, enough, False),
            (True, "darwin", "run", sqlite, enough, False),
            (True, "linux", "run", sqlite, enough - 1, False),
            (True, "linux", "run", {shards.live_engines.REQUIRE: "sqlite,mysql"}, enough, False),
            (True, "linux", "run", dict(sqlite, RUI_TEST_MYSQL_SOCKET="fixture"), enough, False),
            *((True, "linux", mode, sqlite, enough, False) for mode in ("native", "aggregate", "measure")),
        )
        for hosted, platform, mode, environ, space, expected in cases:
            with self.subTest(hosted=hosted, platform=platform, mode=mode, environ=environ, space=space):
                self.assertEqual(shards.workspace_eligible(mode, environ, hosted=hosted, platform=platform,
                                                           available_bytes=space), expected)
        self.assertIsNone(shards.select_workspace("run", sqlite, True, self.directory / "absent"))

    def test_workspace_cleanup_after_success_failure_and_cancellation(self):
        if sys.platform != "linux":
            self.skipTest("hosted Linux Store scratch is Linux-only")
        scratch = self.directory / "workspace"
        scratch.mkdir()
        wrapper = ROOT / "tests/integration/host_process.py"
        isolated = (*shards.live_engines.VARIABLES, shards.MYSQL_ONLY)
        environment = {name: value for name, value in os.environ.items() if name not in isolated}
        environment.update(RUNNER_ENVIRONMENT="github-hosted", RUI_TEST_REQUIRE_ENGINES="sqlite")
        for status in (0, 1, 143):
            with self.subTest(status=status):
                marker = self.directory / f"cwd-{status}"
                body = ("import signal\nsignal.pause()\n" if status == 143 else
                        f"print('1/1 store.test.cwd...{'OK' if status == 0 else 'FAIL'}', flush=True)\nraise SystemExit({status})\n")
                self.script(
                    "from pathlib import Path\n"
                    f"marker = Path({str(marker)!r})\n"
                    "marker.with_suffix('.building').write_text(str(Path.cwd()))\n"
                    "marker.with_suffix('.building').replace(marker)\n" + body,
                    names=["store.test.cwd"],
                )
                code = (
                    "import os, sys\nfrom pathlib import Path\n"
                    "assert os.environ['RUNNER_ENVIRONMENT'] == 'github-hosted'\n"
                    f"sys.path.insert(0, {str(Path(shards.__file__).parent)!r})\n"
                    "import store_shards as shards\n"
                    "environ = dict(os.environ, RUI_UNIT_ONLY='store.test.cwd')\n"
                    f"raise SystemExit(shards.run({str(self.binary)!r}, [], 15, 'run', environ, scratch=Path({str(scratch)!r})))\n"
                )
                with subprocess.Popen([sys.executable, "-B", str(wrapper), "exec", sys.executable, "-B", "-c", code],
                                      env=environment,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                    try:
                        if status == 143:
                            shards.host_process.wait_for(marker.is_file, "child working directory")
                            child.terminate()
                        output, errors = child.communicate(timeout=15)
                        self.assertEqual(child.returncode, status, (output, errors))
                    finally:
                        if child.poll() is None:
                            child.kill()
                cwd = Path(marker.read_text())
                self.assertEqual(cwd.parent, scratch)
                self.assertFalse(cwd.exists())

    def test_run_launches_every_shard_concurrently_and_merges_all_records(self):
        workers = shards.configured_shards(os.environ)
        events = self.directory / "events"
        record = self.directory / "record"
        self.script(
            "import os\nfrom pathlib import Path\n"
            "i,k = map(int, os.environ['RUI_UNIT_SHARD'].split('/'))\n"
            f"directory = Path({str(self.directory)!r})\n"
            "(directory / ('ready-' + str(i))).touch()\n"
            "with open(directory / ('gate-' + str(i))) as gate: gate.read()\n"
            f"with open({str(events)!r}, 'a') as event: event.write(str(i) + ':' + os.environ['RUI_UNIT_MYSQL_NAMESPACE'] + '\\n')\n"
            "Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=1 migrations=' + str(int(i == 0)) + ' conformance=1\\n')\n"
            "print('1/1 store.test.' + str(i) + '...OK', flush=True)\n", names="shard")
        for index in range(workers):
            os.mkfifo(self.directory / f"gate-{index}")
        with self.release_gates(
            lambda: all((self.directory / f"ready-{i}").exists() for i in range(workers)),
            [self.directory / f"gate-{i}" for i in range(workers)],
        ):
            with redirect_stdout(io.StringIO()):
                self.assertEqual(shards.run(self.binary, [], 60, "run", dict(os.environ, RUI_TEST_MYSQL_RECORD=str(record))), 0)
        entries = events.read_text().splitlines()
        self.assertEqual({line.split(':')[0] for line in entries}, {str(i) for i in range(workers)})
        self.assertEqual(len({line.split(':')[1] for line in entries}), workers)
        self.assertEqual(shards.live_engines.parse_record(Path(shards.live_engines.accepted(str(record))).read_text()),
                         {"prepares": workers, "migrations": 1, "conformance": workers})

    def test_cli_runs_all_sqlite_shards_and_only_selected_live_mysql_tests(self):
        events = self.directory / "events"
        record = self.directory / "record"
        gates = [self.directory / f"gate-{name}" for name in ("0", "1", "2", "3", "mysql")]
        for gate in gates:
            os.mkfifo(gate)
        self.script(
            "from pathlib import Path\n"
            "assert 'RUI_STORE_MYSQL_ONLY' not in os.environ\n"
            "assert 'RUI_TEST_UNRELATED_ENV' not in os.environ\n"
            "shard = os.environ['RUI_UNIT_SHARD']\n"
            f"directory = Path({str(self.directory)!r})\n"
            "name = 'mysql' if os.environ.get('RUI_TEST_MYSQL_SOCKET') else shard.split('/')[0]\n"
            "(directory / ('ready-' + name)).touch()\n"
            "with open(directory / ('gate-' + name)) as gate: gate.read()\n"
            "if name == 'mysql':\n"
            "    selected = os.environ['RUI_UNIT_ONLY']\n"
            "    event = 'mysql ' + selected + ' ' + shard\n"
            "    Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=1 migrations=1 conformance=1\\n')\n"
            "else:\n"
            "    assert 'RUI_UNIT_ONLY' not in os.environ\n"
            "    assert 'RUI_TEST_MYSQL_RECORD' not in os.environ\n"
            "    event = 'sqlite ' + shard\n"
            f"with open({str(events)!r}, 'a') as stream: stream.write(event + '\\n')\n"
            "print('1/1 store.test.' + shard.split('/')[0] + '...OK', flush=True)\n", names="shard")
        with self.release_gates(lambda: all((self.directory / gate.name.replace("gate-", "ready-")).exists()
                                            for gate in gates), gates):
            result = subprocess.run(
                [sys.executable, "-B", str(ROOT / "tests/ci/store_shards.py"), "run", str(self.binary), "--timeout", "30"],
                env=dict(os.environ, RUI_UNIT_SHARD_COUNT="4", RUI_TEST_UNRELATED_ENV="unset in fixture",
                         RUI_TEST_REQUIRE_ENGINES="sqlite,mysql", RUI_TEST_MYSQL_SOCKET=str(self.directory / "mysql.sock"),
                         RUI_TEST_MYSQL_RECORD=str(record), RUI_STORE_MYSQL_ONLY="store.test.0"),
                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        launches = events.read_text().splitlines()
        self.assertCountEqual(launches, [*(f"sqlite {index}/4" for index in range(4)), "mysql store.test.0 0/1"])
        self.assertEqual(shards.live_engines.parse_record(Path(shards.live_engines.accepted(str(record))).read_text()),
                         {"prepares": 1, "migrations": 1, "conformance": 1})

    def test_hub_reached_modules_run_their_quick_and_unrecorded_tests_on_mysql_or_whole_when_unresolved(self):
        times = json.loads((ROOT / "tests/ci/unit_store_mysql_times.json").read_text(encoding="utf-8"))
        hub = {name: seconds for name, seconds in times.items() if name.startswith("store.tests.tool_set.")}
        quick = next(name for name, seconds in hub.items() if seconds < 1)
        slow = next(name for name, seconds in hub.items() if seconds >= 1)
        full = next(name for name, seconds in times.items() if name.startswith("store.archive_tests.") and seconds >= 1)
        unrecorded = "store.tests.tool_set.test.not measured yet"
        ran = self.directory / "ran"
        text = (
            "if os.environ.get('RUI_TEST_MYSQL_SOCKET'):\n"
            "    listed = os.environ.get('RUI_UNIT_NAMES')\n"
            "    data = open(listed, 'rb').read() if listed else b''\n"
            "    chosen = []\n"
            "    while data:\n"
            "        size = struct.unpack_from('<I', data)[0]\n"
            "        chosen.append(data[4:4 + size].decode())\n"
            "        data = data[4 + size:]\n"
            "    import json\n"
            f"    open({str(ran)!r}, 'w').write(json.dumps([os.environ.get('RUI_UNIT_ONLY'), chosen]))\n"
            "    open(os.environ['RUI_TEST_MYSQL_RECORD'], 'w').write('prepares=1 migrations=1 conformance=1\\n')\n"
            f"names = {[quick, slow, full, unrecorded]!r}\n"
            "for index, name in enumerate(names, 1): print(f'{index}/{len(names)} {name}...OK', flush=True)\n")
        selection = "store.archive_tests. ~store.tests.tool_set."
        cases = (("resolved", "", [None, [quick, full, unrecorded]]),
                 ("no inventory", "    if 'RUI_UNIT_SHARD' not in os.environ: raise SystemExit(3)\n",
                  ["store.archive_tests. store.tests.tool_set.", []]))
        for name, failure, expected in cases:
            with self.subTest(case=name):
                self.script(text, names=[quick, slow, full, unrecorded])
                listing = "if '--listen=-' in sys.argv:\n"
                self.binary.write_text(self.binary.read_text().replace(listing, listing + failure, 1))
                env = dict(os.environ, RUI_TEST_MYSQL_SOCKET=str(self.directory / "mysql.sock"),
                           RUI_TEST_MYSQL_RECORD=str(self.directory / "record"), RUI_STORE_MYSQL_ONLY=selection)
                with redirect_stdout(io.StringIO()):
                    self.assertEqual(shards.run(self.binary, [], 60, "run", env), 0)
                self.assertEqual(json.loads(ran.read_text()), expected)

    def test_scoped_sqlite_failure_clears_the_previous_mysql_proof(self):
        record = self.directory / "record"
        proof = self.previous_acceptance(record)
        self.script(
            "from pathlib import Path\n"
            "index = os.environ['RUI_UNIT_SHARD'].split('/')[0]\n"
            "if os.environ.get('RUI_TEST_MYSQL_SOCKET'):\n"
            "    Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=1 migrations=1 conformance=1\\n')\n"
            "    print('1/1 store.test.' + index + '...OK', flush=True)\n"
            "else:\n"
            "    print('1/1 store.test.' + index + '...FAIL (Expected)', flush=True)\n"
            "    raise SystemExit(1)\n", names="shard")
        result = subprocess.run(
            [sys.executable, "-B", str(ROOT / "tests/ci/store_shards.py"), "run", str(self.binary), "--timeout", "30"],
            env=dict(os.environ, RUI_TEST_REQUIRE_ENGINES="sqlite,mysql",
                     RUI_TEST_MYSQL_SOCKET=str(self.directory / "mysql.sock"),
                     RUI_TEST_MYSQL_RECORD=str(record), RUI_STORE_MYSQL_ONLY="store.test.0"),
            capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse(proof.exists())

    def test_large_scoped_selection_uses_all_balanced_workers_and_joins_their_evidence(self):
        record = self.directory / "record"
        workers = self.directory / "workers"
        self.script(
            "from pathlib import Path\n"
            "index,count = map(int, os.environ['RUI_UNIT_SHARD'].split('/'))\n"
            f"with open({str(workers)!r}, 'a') as log: log.write(f'{{index}}/{{count}}\\n')\n"
            "if index == 0:\n"
            "    Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=1 migrations=1 conformance=1\\n')\n"
            "cases = [i for i in range(160) if i % count == index]\n"
            "for j, case in enumerate(cases, 1): print(f'{j}/{len(cases)} store.test.case{case}...OK', flush=True)\n",
            names="wide")
        env = dict(os.environ, RUI_UNIT_ONLY="store.test.", RUI_TEST_MYSQL_SOCKET=str(self.directory / "mysql.sock"),
                   RUI_TEST_MYSQL_RECORD=str(record))
        with redirect_stdout(io.StringIO()):
            self.assertEqual(shards.run(self.binary, [], 60, "run", env), 0)
        self.assertCountEqual(workers.read_text().splitlines(), [f"{index}/4" for index in range(4)])
        self.assertEqual(shards.live_engines.parse_record(Path(shards.live_engines.accepted(str(record))).read_text()),
                         {"prepares": 1, "migrations": 1, "conformance": 1})

    def test_shard_zero_finishes_global_mutations_before_peers_start(self):
        gate = self.directory / "global gate"
        ready = self.directory / "global ready"
        done = self.directory / "global done"
        os.mkfifo(gate)
        self.script(
            "import os\nfrom pathlib import Path\n"
            "i = int(os.environ['RUI_UNIT_SHARD'].split('/')[0])\n"
            "if i == 0:\n"
            "    print('1/2 store.test.exclusive...', end='', flush=True)\n"
            f"    Path({str(ready)!r}).touch()\n"
            f"    with open({str(gate)!r}) as gate: gate.read()\n"
            f"    Path({str(done)!r}).touch()\n"
            "    print('OK\\n2/2 store.test.normal0...OK', flush=True)\n"
            "else:\n"
            f"    assert Path({str(done)!r}).exists(), 'peer overlapped SET GLOBAL'\n"
            "    print('1/1 store.test.normal' + str(i) + '...OK', flush=True)\n", names="exclusive")
        environ = dict(os.environ, RUI_TEST_MYSQL_SOCKET=str(self.directory / "mysql.sock"))
        environ.pop(shards.live_engines.MYSQL_RECORD, None)
        with self.release_gates(ready.exists, [gate]):
            with redirect_stdout(io.StringIO()):
                self.assertEqual(shards.run(self.binary, [], 60, 'run', environ), 0)

    @contextmanager
    def release_gates(self, ready, gates):
        from host_process import wait_for
        stop = threading.Event()
        errors = []
        def release():
            try:
                wait_for(lambda: stop.is_set() or ready(), "shard processes ready", timeout=30, interval=.01)
                for gate in gates:
                    fd = None
                    def open_gate():
                        nonlocal fd
                        if stop.is_set():
                            return True
                        try:
                            fd = os.open(gate, os.O_WRONLY | os.O_NONBLOCK)
                        except OSError as error:
                            if error.errno != errno.ENXIO:
                                raise
                            return False
                        return True
                    wait_for(open_gate, "shard gate reader", timeout=30, interval=.01)
                    if fd is None:
                        return
                    try:
                        os.write(fd, b"run")
                    finally:
                        os.close(fd)
            except Exception as error:
                errors.append(error)
        thread = threading.Thread(target=release)
        thread.start()
        try:
            yield
        finally:
            stop.set()
            thread.join(timeout=30)
            self.assertFalse(thread.is_alive())
            if errors:
                raise errors[0]

    @contextmanager
    def process_deadline_after_marker(self, timeout):
        clock = SimpleNamespace(now=0)
        started = time.monotonic()
        def monotonic():
            return timeout + 1 if time.monotonic() - started >= 60 else clock.now
        original = shards.TerminalTimes.feed
        def feed(parser, data, now):
            original(parser, data, now)
            if parser.active:
                clock.now = timeout + 1
        with patch.object(shards, "time", SimpleNamespace(monotonic=monotonic)), \
                patch.object(shards.TerminalTimes, "feed", feed):
            yield

    def failure_log(self, result):
        output = io.StringIO()
        with redirect_stdout(output), redirect_stderr(output):
            shards.report(result)
        return output.getvalue()

    def test_failure_outcomes_reach_focused_rechecks_for_standalone_and_composed_launches(self):
        import prepush
        import report_issue
        test = "store.tests.activity.test.queued input"
        self.binary = self.directory / "unit-store-tests"
        header = f"print({('1/1 ' + test + '...')!r}, end='', flush=True)\n"
        cases = {
            "assertion": ("print('expected ready, found held')\nprint('FAIL (TestUnexpectedResult)')\nraise SystemExit(1)\n",
                          30, None, "failed (TestUnexpectedResult)", "expected ready, found held"),
            "panic": ("import os, resource, signal\nresource.setrlimit(resource.RLIMIT_CORE, (0, 0))\n"
                      "print('thread 1 panic: reached unreachable code', flush=True)\nos.kill(os.getpid(), signal.SIGABRT)\n",
                      30, None, "terminated with signal SIGABRT", "panic: reached unreachable code"),
            "panic exit": ("print('thread 1 panic: reached unreachable code', flush=True)\nraise SystemExit(2)\n",
                           30, None, "failed", "panic: reached unreachable code"),
            "signal": ("import os, signal\nos.kill(os.getpid(), signal.SIGTERM)\n",
                       30, None, "terminated with signal SIGTERM", test),
            "process timeout": ("import signal\nsignal.pause()\n", 30, None, "failed (ProcessTimeout)", "process deadline exceeded"),
            "test timeout": ("import signal\nsignal.pause()\n", 30, .1, "failed (TestTimeout)", "test timeout"),
        }
        for kind, (body, timeout, test_timeout, how, detail) in cases.items():
            with self.subTest(kind=kind):
                self.script(header + body, names=[test])
                clock = self.process_deadline_after_marker(timeout) if kind == "process timeout" else nullcontext()
                with clock:
                    result = shards.execute(self.binary, ["--seed=0"], os.environ, timeout, "Store shard 1/4",
                                            test_timeout=test_timeout)
                self.assertNotEqual(result.status, 0)
                output = self.failure_log(result)
                for target in ("test-store", "check"):
                    with self.subTest(target=target):
                        log = output
                        if target == "check":
                            log = "store failed: exit=1 elapsed=0.2s\n" + log + "native passed: exit=0 elapsed=0.1s\n"
                            command = "sh tests/integration/check.sh safe debug parallel native store"
                        else:
                            command = f"python3 -B tests/ci/store_shards.py run '{self.binary}'"
                        log += f"error: process exited with code 1\nfailed command: {command}\n"
                        # GitHub: hosted logs prefix every line with a timestamp.
                        log = "\n".join("2026-11-16T20:00:00Z " + line for line in log.splitlines()) + "\n"
                        [cause] = report_issue.failure_causes(log, report_issue.fixtures())
                        self.assertEqual(cause.signature, f"zig test '{test}' {how}")
                        self.assertEqual(cause.zig_test, test)
                        self.assertEqual(cause.zig_binary, "unit-store-tests")
                        self.assertIn(detail, cause.detail)
                        rerun = prepush.red_command({"name": f"linux suites ({target})"}, cause, {target, "test-store"})
                        self.assertNotIsInstance(rerun, prepush.Skipped)
                        self.assertIn("test-store", rerun.command)
                        self.assertIn(f"-Dtest-filter={test}", rerun.command)

    def test_every_recorded_store_name_survives_each_failure_envelope(self):
        import report_issue
        names = [name for name in json.loads((ROOT / "tests/ci/unit_test_times.json").read_text()) if name.startswith("store.")]
        for name in names:
            for how in ("failed (TestUnexpectedResult)", "terminated with signal SIGABRT",
                        "failed (ProcessTimeout)", "failed (TestTimeout)"):
                with self.subTest(name=name, how=how):
                    result = shards.Result("Store shard 1/4", 1, 0, [], "diagnostic",
                                           ["/tmp/unit-store-tests"], [(name, how)])
                    [cause] = report_issue.failure_causes(self.failure_log(result), {})
                    self.assertEqual(cause.zig_test, name)
                    self.assertEqual(cause.zig_binary, "unit-store-tests")
                    self.assertEqual(cause.signature, f"zig test '{name}' {how}")

    def test_completed_failures_and_active_crash_keep_separate_binary_envelopes(self):
        import report_issue
        first = "store.tests.activity.test.first failure"
        second = "store.tests.activity.test.second failure"
        third = "store.tests.activity.test.active crash"
        self.binary = self.directory / "unit-store-tests"
        self.script(f"print({('1/3 ' + first + '...FAIL (TestUnexpectedResult)')!r}, flush=True)\n"
                    f"print({('2/3 ' + second + '...FAIL (TestExpectedEqual)')!r}, flush=True)\n"
                    f"print({('3/3 ' + third + '...')!r}, end='', flush=True)\n"
                    "import os, signal\nos.kill(os.getpid(), signal.SIGTERM)\n", names=[first, second, third])
        result = shards.execute(self.binary, [], os.environ, 30, "Store shard 1/4")
        output = self.failure_log(result)
        native = shards.Result("native", 1, 0, [], "native diagnostic", ["/tmp/unit-native-tests"],
                               [("codex_auth.test.refresh", "failed (TestUnexpectedResult)")])
        output += self.failure_log(native)
        output += "error: 'h2.test.settings ack' failed\nfailed command: /tmp/test-h2 --listen=-\n"
        causes = report_issue.failure_causes(output, report_issue.fixtures())
        self.assertEqual([(cause.zig_test, cause.zig_binary) for cause in causes],
                         [(first, "unit-store-tests"), (second, "unit-store-tests"), (third, "unit-store-tests"),
                          ("codex_auth.test.refresh", "unit-native-tests"), ("h2.test.settings ack", "test-h2")])
        for line in result.diagnostic.splitlines():
            self.assertIn("  " + line + "\n", output)

    def test_cancelled_peer_does_not_blame_its_active_test(self):
        import report_issue
        import threading
        stop = threading.Event()
        original = shards.TerminalTimes.feed
        def feed(parser, data, now):
            original(parser, data, now)
            if parser.active:
                stop.set()
        self.script("import signal\nprint('1/1 store.test.innocent...', end='', flush=True)\nsignal.pause()\n")
        with patch.object(shards.TerminalTimes, "feed", feed):
            result = shards.execute(self.binary, [], os.environ, 30, "cancelled peer", stop)
        self.assertEqual(result.status, 130)
        self.assertEqual(report_issue.failure_causes(self.failure_log(result), {}), [])
        self.assertIn("unit root interrupted", result.diagnostic)

    @unittest.skipUnless(hasattr(signal, "SIGRTMIN"), "realtime signal boundary is Linux-specific")
    def test_signal_without_an_enum_name_retains_the_active_test(self):
        import report_issue
        signum = int(signal.SIGRTMIN) + 1
        self.script("import os\nprint('1/1 store.test.failed...', end='', flush=True)\n"
                    f"os.kill(os.getpid(), {signum})\n")
        result = shards.execute(self.binary, [], os.environ, 30, "Store shard 1/4")
        [cause] = report_issue.failure_causes(self.failure_log(result), {})
        self.assertEqual(cause.zig_test, "store.test.failed")
        self.assertEqual(cause.zig_binary, self.binary.name)
        self.assertEqual(cause.signature, f"zig test 'store.test.failed' terminated with signal SIG{signum}")

    def test_child_exit_codes_do_not_impersonate_launcher_cancellation_or_deadlines(self):
        import report_issue
        for status in (124, 130):
            with self.subTest(status=status):
                self.script(f"print('1/1 store.test.failed...', end='', flush=True)\nraise SystemExit({status})\n")
                result = shards.execute(self.binary, [], os.environ, 30, "Store shard 1/4")
                [cause] = report_issue.failure_causes(self.failure_log(result), {})
                self.assertEqual(cause.signature, "zig test 'store.test.failed' failed")
                self.assertFalse(result.interrupted)

    def test_metadata_failure_reaches_the_root_gate_attribution_owner(self):
        import report_issue
        output = io.StringIO()
        missing = self.directory / "missing-unit-store-tests"
        with redirect_stdout(output), redirect_stderr(output):
            self.assertEqual(shards.main(["run", str(missing)]), 1)
        [cause] = report_issue.failure_causes(output.getvalue(), {})
        self.assertEqual(cause.zig_test, "")
        self.assertIn("unit root gate failed: missing-unit-store-tests", cause.signature)

    def test_failure_before_first_test_is_a_root_failure_without_an_invented_test(self):
        import report_issue
        self.script("print('panic before main')\nraise SystemExit(1)\n", names=["store.test.never"])
        result = shards.execute(self.binary, [], os.environ, 30, "Store shard 1/4")
        [cause] = report_issue.failure_causes(self.failure_log(result), {})
        self.assertEqual(cause.zig_test, "")
        self.assertIn(self.binary.name, cause.signature)
        self.assertIn("unit root gate failed", cause.signature)

    def test_failure_keeps_early_diagnostic_after_long_remaining_output(self):
        self.script("print('1/1 store.test.failed...FAIL (error.Witness)')\n"
                    "print('first assertion witness')\n"
                    "print('later runner output' * 5000)\n"
                    "raise SystemExit(1)\n")
        result = shards.execute(self.binary, [], os.environ, 30, "failed")
        self.assertEqual(result.status, 1)
        self.assertGreater(len(result.diagnostic), 65536)
        self.assertIn("first assertion witness", result.diagnostic)
        self.assertIn("FAIL (error.Witness)", result.diagnostic)

    def test_timeout_kills_and_reaps_active_process(self):
        pid_file = self.directory / "pid"
        self.script(f"import os, signal\nfrom pathlib import Path\nPath({str(pid_file)!r}).write_text(str(os.getpid()))\nprint('1/1 store.test.stalled...', end='', flush=True)\nsignal.pause()\n")
        with self.process_deadline_after_marker(30):
            result = shards.execute(self.binary, [], os.environ, 30, "stalled")
        self.assertEqual(result.status, 124)
        self.assertIn("deadline exceeded", result.diagnostic)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(pid_file.read_text()), 0)

    def test_per_test_timeout_is_independent_of_process_deadline(self):
        process_deadline = 30
        self.script("import signal\nprint('1/1 store.test.stalled...', end='', flush=True)\nsignal.pause()\n")
        result = shards.execute(self.binary, [], os.environ, process_deadline, "stalled", test_timeout=.1)
        self.assertEqual(result.status, 124)
        self.assertIn("test timeout", result.diagnostic)
        self.assertLess(result.seconds, process_deadline / 3)

    def test_per_test_deadline_survives_closed_output(self):
        process_deadline = 30
        self.script("import os, signal\nprint('1/1 store.test.closed...', end='', flush=True)\nos.close(1); os.close(2)\nsignal.pause()\n")
        result = shards.execute(self.binary, [], os.environ, process_deadline, "closed", test_timeout=.1)
        self.assertEqual(result.status, 124)
        self.assertIn("test timeout", result.diagnostic)
        self.assertLess(result.seconds, process_deadline / 3)

    def test_sigterm_retires_every_detached_test_process_group(self):
        pid_file = self.directory / "active"
        self.script("import os, signal, subprocess\nfrom pathlib import Path\n"
                    "descendant = subprocess.Popen([__import__('sys').executable, '-c', 'import signal; signal.pause()'])\n"
                    f"pid_file = Path({str(pid_file)!r})\n"
                    "temporary = pid_file.with_suffix('.tmp')\n"
                    "temporary.write_text(str(os.getpid()) + ':' + str(descendant.pid))\n"
                    "temporary.replace(pid_file)\n"
                    "print('1/1 store.test.active...', end='', flush=True)\nsignal.pause()\n")
        command = [sys.executable, "-c",
                   "import os, sys, store_shards as s; sys.exit(s.run(sys.argv[1], [], 60, 'aggregate', os.environ))",
                   str(self.binary)]
        process = subprocess.Popen(command, env=dict(os.environ, PYTHONPATH=str(ROOT / "tests/ci")),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        child = None
        try:
            from host_process import wait_for
            wait_for(pid_file.exists, "active test and descendant", timeout=30, interval=.01)
            child, descendant = map(int, pid_file.read_text().split(':'))
            process.terminate()
            stdout, stderr = process.communicate(timeout=30)
            self.assertEqual(process.returncode, 128 + signal.SIGTERM, (stdout, stderr))
            with self.assertRaises(ProcessLookupError):
                os.kill(child, 0)
            def descendant_retired():
                census = subprocess.run(['ps', '-o', 'stat=', '-p', str(descendant)], capture_output=True, text=True)
                return not census.stdout.strip() or census.stdout.strip().startswith('Z')
            wait_for(descendant_retired, "descendant to exit or become a zombie", timeout=30, interval=.01)
            self.assertTrue(descendant_retired())
        finally:
            if child is not None:
                try:
                    os.killpg(child, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if process.poll() is None:
                process.kill()
            process.communicate(timeout=30)

    def previous_acceptance(self, record):
        proof = Path(shards.live_engines.accepted(str(record)))
        proof.write_text("prepares=89 migrations=89 conformance=89\n")
        with redirect_stdout(io.StringIO()):
            self.assertIsNone(shards.live_engines.verify_mysql({shards.live_engines.MYSQL_RECORD: str(record)}))
        return proof

    def test_scoped_store_acceptance_belongs_to_the_current_launch(self):
        record = self.directory / "record"
        names = self.directory / "names"
        names.write_bytes(names_file(["store.test.ok"]))
        env = dict(RUI_TEST_MYSQL_RECORD=str(record), RUI_UNIT_NAMES=str(names))
        with self.subTest("inventory"):
            proof = self.previous_acceptance(record)
            with self.assertRaises(FileNotFoundError):
                shards.run(self.binary, [], 30, "run", env)
            self.assertFalse(proof.exists())
        self.script("from pathlib import Path\n"
                    "Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=2 migrations=2 conformance=2\\n')\n"
                    "print('1/1 store.test.ok...OK')\n")
        with self.subTest("timeout"):
            proof = self.previous_acceptance(record)
            with self.assertRaises(ValueError):
                shards.run(self.binary, [], 30, "run", dict(env, RUI_UNIT_TEST_TIMEOUT="invalid"))
            self.assertFalse(proof.exists())
        proof = self.previous_acceptance(record)
        with redirect_stdout(io.StringIO()):
            self.assertEqual(shards.run(self.binary, [], 30, "run", env), 0)
            self.assertIsNone(shards.live_engines.verify_mysql(env))
        self.assertEqual(shards.live_engines.parse_record(proof.read_text()),
                         {"prepares": 2, "migrations": 2, "conformance": 2})

    def cli(self, record, *arguments, **overrides):
        return subprocess.run(
            [sys.executable, "-B", str(ROOT / "tests/ci/store_shards.py"), *arguments],
            env=dict(os.environ, RUI_TEST_MYSQL_RECORD=str(record), RUI_TEST_REQUIRE_ENGINES="mysql", **overrides),
            cwd=self.directory, capture_output=True, text=True, timeout=30)

    def test_store_cli_rejects_invalid_limits_without_leaving_accepted_proof(self):
        record = self.directory / "record"
        self.script("raise SystemExit(7)\n")
        launch = ["run", self.binary]
        for arguments, overrides, code in (
            ([*launch, "--timeout"], {}, 2),
            ([*launch, "--timeout", "-inf"], {}, 2),
            (["--timeout", "-inf", *launch], {}, 2),
            (["run", "--timeout", "-inf", self.binary], {}, 2),
            (["run", "--timeout", "--help", self.binary], {}, 2),
            (["--output", "--help", *launch], {}, 2),
            (["run", "--timeout", "invalid", self.binary], {}, 2),
            ([*launch, "--timeout", "0"], {}, 2),
            ([*launch, "--timeout", "invalid"], {}, 2),
            ([*launch, "--timeout", "invalid", "--timeout", "5"], {}, 2),
            ([*launch, "--timeout=NaN", "--timeout=5"], {}, 2),
            ([*launch, "--timeout", "0", "--timeout", "5"], {}, 2),
            ([*launch, "--output"], {}, 2),
            ([*launch, "--timeout", "--help"], {}, 2),
            ([*launch, "--help=x"], {}, 2),
            (["--help=bad value", *launch], {}, 2),
            ([*launch, "--=bad"], {}, 2),
            (launch, {"RUI_UNIT_SHARD_COUNT": "0"}, 1),
            (launch, {"RUI_UNIT_TEST_TIMEOUT": "invalid"}, 1),
        ):
            with self.subTest(arguments=arguments, overrides=overrides):
                proof = self.previous_acceptance(record)
                result = self.cli(record, *arguments, **overrides)
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                self.assertFalse(proof.exists())

    def test_cli_preserves_store_acceptance_without_a_store_launch(self):
        record = self.directory / "record"
        for arguments, code in (
            (["--help"], 0),
            (["run", "--help", self.binary], 0),
            (["run", self.binary, "--help"], 0),
            (["run", self.binary, "--help", "--timeout"], 0),
            (["run", self.binary, "--timeout", "bad", "--help"], 0),
            (["run"], 2),
            (["run", "--timeout", "-inf"], 2),
            (["--output", "run", "native", self.binary, "--timeout"], 2),
            (["--out", "run", "native", self.binary, "--=bad"], 2),
            (["native", self.binary, "--timeout"], 2),
            (["aggregate", self.binary, "--timeout", "-inf"], 2),
            (["measure", self.binary, "--timeout", "bad", "--timeout", "5"], 2),
        ):
            with self.subTest(arguments=arguments):
                proof = self.previous_acceptance(record)
                accepted = proof.read_bytes()
                result = self.cli(record, *arguments)
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                self.assertEqual(proof.read_bytes(), accepted)

    def test_store_cli_forwards_worker_arguments_after_valid_repeated_timeouts(self):
        record = self.directory / "record"
        self.script("from pathlib import Path\n"
                    "assert sys.argv[1:] == ['--seed=0']\n"
                    "Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=2 migrations=2 conformance=2\\n')\n"
                    "print('1/1 store.test.ok...OK')\n")
        for arguments in (
            ["--timeout", "5", "run", self.binary, "--seed=0", "--timeout=30"],
            ["run", "--timeout", "5", self.binary, "--seed=0", "--timeout=30"],
            ["run", "--seed=0", self.binary, "--timeout", "5", "--timeout=30"],
        ):
            with self.subTest(arguments=arguments):
                proof = self.previous_acceptance(record)
                result = self.cli(record, *arguments, RUI_UNIT_SHARD_COUNT="1")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(shards.live_engines.parse_record(proof.read_text()),
                                 {"prepares": 2, "migrations": 2, "conformance": 2})

    def test_store_replay_starts_without_previous_acceptance(self):
        record = self.directory / "record"
        proof = self.previous_acceptance(record)
        seen = self.directory / "seen"
        socket = str(self.directory / "mysql.sock")
        self.script("from pathlib import Path\n"
                    "assert os.environ['RUI_NEIGHBOURS'] == 'mysql'\n"
                    f"assert os.environ['RUI_TEST_MYSQL_SOCKET'] == {socket!r}\n"
                    "assert 'RUI_TEST_MYSQL_RECORD' not in os.environ\n"
                    f"Path({str(seen)!r}).write_text(str(Path({str(proof)!r}).exists()))\n"
                    "raise SystemExit(17)\n")
        env = dict(RUI_TEST_MYSQL_RECORD=str(record), RUI_QUERY_GROWTH="mysql",
                   RUI_TEST_MYSQL_SOCKET=socket, RUI_TEST_MYSQL_ROOT_PASSWORD="fixture")
        with self.subTest("main"):
            result = subprocess.run(
                [sys.executable, "-B", "-c", "import store_shards; raise SystemExit(store_shards.main())",
                 "run", str(self.binary)], cwd=ROOT / "tests/ci", env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertEqual(seen.read_text(), "False")
            self.assertFalse(proof.exists())
        with self.subTest("shared launcher"):
            proof = self.previous_acceptance(record)
            seen.unlink(missing_ok=True)
            with self.assertRaises(ValueError):
                shards.run(self.binary, [], 30, "run", env)
            self.assertEqual(seen.read_text(), "False")
            self.assertFalse(proof.exists())

    def test_nonzero_child_and_missing_record_cannot_publish_acceptance(self):
        record = self.directory / "record"
        proof = self.previous_acceptance(record)
        self.script("raise SystemExit(7)\n")
        with patch("builtins.print"):
            self.assertEqual(shards.run(self.binary, [], 30, "run", dict(os.environ, RUI_TEST_MYSQL_RECORD=str(record))), 7)
        self.assertFalse(proof.exists())
        self.script("print('1/1 store.test.ok...OK')\n")
        with patch("builtins.print"), self.assertRaises(FileNotFoundError):
            shards.run(self.binary, [], 30, "run", dict(os.environ, RUI_TEST_MYSQL_RECORD=str(record)))
        self.assertFalse(proof.exists())

    def test_native_record_cannot_overwrite_store_and_aggregate_retains_original(self):
        workers = shards.configured_shards(os.environ)
        record = self.directory / "record"
        proof = self.previous_acceptance(record)
        accepted = proof.read_bytes()
        self.script("import os\nfrom pathlib import Path\nPath(os.environ['RUI_TEST_MYSQL_RECORD']).write_text('prepares=1\\n')\nprint('1/1 test.ok...OK')\n")
        record.write_text("prepares=999\n")
        with patch("builtins.print"):
            self.assertEqual(shards.run(self.binary, [], 30, "native", dict(os.environ, RUI_TEST_MYSQL_RECORD=str(record))), 0)
        self.assertEqual(proof.read_bytes(), accepted)
        self.assertEqual(record.read_text(), "prepares=999\n")
        for index in range(workers):
            self.assertEqual(Path(f"{record}.native-{index}").read_text(), "prepares=1\n")
        with patch("builtins.print"):
            self.assertEqual(shards.run(self.binary, [], 30, "aggregate", dict(os.environ, RUI_TEST_MYSQL_RECORD=str(record))), 0)
        self.assertEqual(proof.read_bytes(), accepted)
        self.assertEqual(record.read_text(), "prepares=1\n")

    def test_native_launch_shards_every_index_with_its_own_namespace_and_no_exclusive_gate(self):
        workers = shards.configured_shards(os.environ)
        gate_dir = self.directory
        events = self.directory / "native events"
        self.script(
            "import os\nfrom pathlib import Path\n"
            "i,k = map(int, os.environ['RUI_UNIT_SHARD'].split('/'))\n"
            f"directory = Path({str(gate_dir)!r})\n"
            "assert 'RUI_UNIT_EXCLUSIVE' not in os.environ\n"
            "(directory / ('native-ready-' + str(i))).touch()\n"
            "with open(directory / ('native-gate-' + str(i))) as gate: gate.read()\n"
            f"with open({str(events)!r}, 'a') as event: event.write(str(i) + ':' + os.environ['RUI_UNIT_MYSQL_NAMESPACE'] + ':' + str(k) + '\\n')\n"
            "print('1/1 store.test.' + str(i) + '...OK', flush=True)\n", names="shard")
        for index in range(workers):
            os.mkfifo(self.directory / f"native-gate-{index}")
        output = io.StringIO()
        with self.release_gates(
            lambda: all((self.directory / f"native-ready-{i}").exists() for i in range(workers)),
            [self.directory / f"native-gate-{i}" for i in range(workers)],
        ):
            with redirect_stdout(output):
                self.assertEqual(shards.run(self.binary, [], 60, "native", os.environ), 0)
        entries = [line.split(":") for line in events.read_text().splitlines()]
        self.assertEqual(sorted(int(i) for i, _, _ in entries), list(range(workers)))
        self.assertTrue(all(count == str(workers) for _, _, count in entries))
        namespaces = {namespace for _, namespace, _ in entries}
        self.assertEqual(len(namespaces), workers)
        self.assertTrue(all(name.startswith(f"n{os.getpid()}_") for name in namespaces))
        for index in range(workers):
            self.assertIn(f"Native shard {index + 1}/{workers}: 1 passed, 0 skipped", output.getvalue())
        self.assertRegex(output.getvalue(), rf"native wall: [0-9.]+s; \d+ tests across {workers} processes")

    def test_scoped_measurement_leaves_the_timing_file_untouched(self):
        output = self.directory / "times.json"
        previous = b'{"store.test.one": 1, "store.test.two": 2, "native.test.other": 3}\n'
        names = self.directory / "names"
        names.write_bytes(names_file(["store.test.one"]))
        self.script("print('1/1 store.test.one...OK')\n")
        with self.subTest("names file"):
            output.write_bytes(previous)
            record = self.directory / "record"
            proof = self.previous_acceptance(record)
            accepted = proof.read_bytes()
            result = self.cli(record, "measure", self.binary, "--output", output, RUI_UNIT_NAMES=str(names))
            self.assertEqual(output.read_bytes(), previous)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("RUI_UNIT_NAMES", result.stderr)
            self.assertEqual(proof.read_bytes(), accepted)
        with self.subTest("prefix"):
            output.write_bytes(previous)
            with self.assertRaisesRegex(ValueError, "RUI_UNIT_ONLY"):
                shards.run(self.binary, [], 30, "measure", {"RUI_UNIT_ONLY": "store.test.one"}, output)
            self.assertEqual(output.read_bytes(), previous)

    def test_measurement_writes_only_complete_passing_inventory(self):
        output = self.directory / "times.json"
        output.write_text(json.dumps({"store.test.old": 1, "native.test.other": 3}))
        self.script("print('1/2 store.test.one...OK\\n2/2 store.test.two...OK')\n")
        with patch("builtins.print"):
            self.assertEqual(shards.run(self.binary, [], 30, "measure", os.environ, output), 0)
        measured = json.loads(output.read_text())
        self.assertEqual(set(measured), {"store.test.one", "store.test.two", "native.test.other"})
        self.assertEqual(measured["native.test.other"], 3)
        self.script("print('1/1 store.test.skip...SKIP')\n")
        with patch("builtins.print"):
            self.assertEqual(shards.run(self.binary, [], 30, "measure", os.environ, output), 0)
        measured = json.loads(output.read_text())
        self.assertEqual(set(measured), {"store.test.skip", "native.test.other"})
        self.assertEqual(measured["native.test.other"], 3)

    def test_write_times_replaces_only_the_measured_root(self):
        output = self.directory / "times.json"
        output.write_text(json.dumps({"store.test.old": 1, "codex.kept": 2, "codex.removed": 9}))
        shards.write_times(output, {"codex.kept": 3, "codex.added": 4})
        self.assertEqual(json.loads(output.read_text()), {"codex.added": 4, "codex.kept": 3, "store.test.old": 1})
        with self.assertRaises(ValueError):
            shards.write_times(output, {"store.test.x": 1, "codex.kept": 1})
        with self.assertRaises(ValueError):
            shards.write_times(output, {})
        self.assertEqual(json.loads(output.read_text()), {"codex.added": 4, "codex.kept": 3, "store.test.old": 1})

    def test_missing_or_negative_mysql_record_stops_the_sqlite_group(self):
        record = self.directory / "record"
        env = dict(RUI_TEST_MYSQL_RECORD=str(record), RUI_STORE_MYSQL_ONLY="store.test.ok",
                   RUI_TEST_MYSQL_SOCKET=str(self.directory / "mysql.sock"))
        for counts, error in ((None, FileNotFoundError), ("prepares=-1", ValueError)):
            with self.subTest(counts=counts):
                proof = self.previous_acceptance(record)
                self.script("import signal\nfrom pathlib import Path\n"
                            "if 'RUI_TEST_MYSQL_SOCKET' not in os.environ: signal.pause()\n"
                            f"counts = {counts!r}\n"
                            "if counts: Path(os.environ['RUI_TEST_MYSQL_RECORD']).write_text(counts)\n"
                            "print('1/1 store.test.ok...OK')\n")
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()), self.assertRaises(error):
                    shards.run(self.binary, [], 15, "run", env)
                self.assertFalse(proof.exists())

    def test_timeout_units_match_selected_gate_budget(self):
        self.assertEqual(shards.duration("5m"), 300)
        self.assertEqual(shards.duration("1200"), 1200)
        with self.assertRaises(ValueError):
            shards.duration("forever")


@unittest.skipUnless(shutil.which("zig") and os.environ.get("RUI_TEST_ZIG_METADATA_PROBE") == "1",
                     "set RUI_TEST_ZIG_METADATA_PROBE=1 for compiled assignment domain and mutation")
class CompilerShardTest(unittest.TestCase):
    def test_complete_recorded_inventory_with_additions_removals_and_drop_mutation(self):
        recorded = json.loads((ROOT / "tests/ci/unit_test_times.json").read_text())
        self.assertGreater(len([name for name in recorded if name.startswith("store.")]), 100)
        for index, prefix in ((1, "store.test."), (0, "native.test.")):
            with self.subTest(index=index):
                measured = {name: seconds for name, seconds in recorded.items()
                            if name.startswith("store.") == (index == 1)}
                self.check_recorded_inventory(index, prefix, measured)

    def check_recorded_inventory(self, root_index, prefix, measured):
        workers = shards.configured_shards(os.environ)
        stem = prefix.split(".")[0]
        old_names = sorted(measured)
        current = old_names[1:] + [prefix + "new test missing from measurements"]
        transformed = {prefix + name: seconds for name, seconds in measured.items()}
        zig = shutil.which("zig")
        environment = subprocess.check_output([zig, "env"], text=True)
        lib = json.loads(re.search(r'\.lib_dir = ("(?:[^"\\]|\\.)*")', environment)[1])
        stock = (Path(lib) / "compiler/test_runner.zig").read_text()
        with tempfile.TemporaryDirectory(prefix="store shard domain ") as directory:
            root = Path(directory)
            source = root / f"{stem}.zig"
            source.write_text("\n".join("test " + json.dumps(name, ensure_ascii=False) + " {}" for name in current))
            (root / "partition.zig").write_text((ROOT / "src/unit_test_partition.zig").read_text())
            (root / "options.zig").write_text(f"pub const root: usize = {root_index}; pub const reach_prefix = \"\";")
            generated = unit_test_runner.generate(stock, transformed)
            runner = root / "runner.zig"
            binary = root / "tests"
            command = [zig, "test", "--test-no-exec", "-fno-llvm", "--test-runner", str(runner),
                       "--dep", "unit_test_partition", "--dep", "unit_test_options",
                       f"-Mroot={source}", f"-Munit_test_partition={root / 'partition.zig'}",
                       f"-Munit_test_options={root / 'options.zig'}", f"-femit-bin={binary}"]
            runner.write_text(generated)
            subprocess.run(command, check=True, capture_output=True, timeout=60)
            with patch.dict(os.environ):
                os.environ.pop("RUI_UNIT_SHARD", None)
                complete = inventories.query(binary)
            self.assertEqual(len(complete), len(current))
            for count in range(1, 9):
                selected = []
                for index in range(count):
                    with patch.dict(os.environ, RUI_UNIT_SHARD=f"{index}/{count}"):
                        selected.extend(inventories.query(binary))
                inventories.compare(complete, selected)
            target = complete[0]
            runner.write_text(generated.replace("if (owner != shard.index) continue;",
                "if (owner != shard.index or std.mem.eql(u8, test_fn.name, " + json.dumps(target) + ")) continue;"))
            subprocess.run(command, check=True, capture_output=True, timeout=60)
            selected = []
            for index in range(workers):
                with patch.dict(os.environ, RUI_UNIT_SHARD=f"{index}/{workers}"):
                    selected.extend(inventories.query(binary))
            with self.assertRaisesRegex(ValueError, "inventory mismatch.*dropped"):
                inventories.compare(complete, selected)


@unittest.skipUnless(os.environ.get("RUI_TEST_STORE_BINARY"), "set RUI_TEST_STORE_BINARY for the complete compiled Store inventory")
class StoreInventoryTest(unittest.TestCase):
    def test_exclusive_prelude_contains_server_globals_and_isolated_load_cases_for_k_1_through_8(self):
        binary = os.environ["RUI_TEST_STORE_BINARY"]
        with patch.dict(os.environ, RUI_UNIT_EXCLUSIVE="1"):
            exclusive = inventories.query(binary)
        histories = {
            "store.tests.model_admission.test.model admission work excludes accepted compaction base history, in rounds",
            "store.tests.model_admission.test.model admission work excludes usage-covered accepted tool and instruction history, in rounds",
        }
        isolated = {
            "store.mysql_testing.test.store.mysql obligation reconciliation reads stay flat in completed Turn history",
            "store.tests.session_list.test.SL-1: Session list rolls up eligible descendants beyond the page",
            "store.tests.activity.test.a compaction-only Activity page skips ordinary assistant messages",
            "store.tests.activity.test.a forward one-row page of a person's Messages costs the same steps past 10 or 10,000 tool groups, in rounds",
            "store.tests.activity.test.an Activity page keeps its rounds and bounds its work as history grows",
            "store.tests.activity.test.grouped Activity batch work stays bounded when one publication has many ordinals",
            "store.tests.activity.test.grouped Activity charges only the requested details of a settled batch",
            "store.tests.mail.test.Session mail discovery and head lookup stay flat behind ten thousand delivered addresses",
            "store.tests.model_admission.test.model admission work for pressure and effort stays within the history budget",
            "store.tests.model_admission.test.model admission work stays bounded for one and sixteen Sessions with covered history",
            "store.tests.scoped_lookups.test.scoped lookups for continuation and head selection stay bounded with and without stops",
            "store.tests.scoped_lookups.test.scoped lookups count cancellable actions only in the stopped Session",
            "store.tests.scoped_lookups.test.scoped lookups poll one app lane behind ordinary actions and other waiting lanes",
            "store.tests.scoped_lookups.test.scoped lookups replay a Stop with and without an interruption among other Sessions' calls",
            "store.tests.scoped_lookups.test.scoped lookups resume after a mail pair and acknowledge only its matching receipt",
            "store.tests.tool_set.test.scoped lookups claim the supported offer on the requested lane",
        }
        self.assertTrue(isolated.issubset(exclusive))
        self.assertTrue(histories.isdisjoint(exclusive))
        self.assertEqual(len(exclusive), 7 + len(isolated))
        self.assertEqual(len(exclusive), len(set(exclusive)))
        for count in range(1, 9):
            for index in range(count):
                with self.subTest(count=count, index=index), patch.dict(os.environ, RUI_UNIT_SHARD=f"{index}/{count}"):
                    selected = inventories.query(binary)
                    if index == 0:
                        self.assertEqual(selected[:len(exclusive)], exclusive)
                    else:
                        self.assertFalse(set(exclusive).intersection(selected))

    def test_runtime_invalid_selector_fails_closed(self):
        binary = os.environ["RUI_TEST_STORE_BINARY"]
        for text in ("0/0", "4/4", "wrong"):
            with patch.dict(os.environ, RUI_UNIT_SHARD=text), self.assertRaisesRegex(ValueError, "failed"):
                inventories.query(binary)

    def test_every_compiled_test_belongs_to_exactly_one_shard_for_k_1_through_8(self):
        binary = os.environ["RUI_TEST_STORE_BINARY"]
        with patch.dict(os.environ):
            os.environ.pop("RUI_UNIT_SHARD", None)
            complete = inventories.query(binary)
        self.assertGreater(len(complete), 100)
        for count in range(1, 9):
            with self.subTest(count=count):
                selected = []
                for index in range(count):
                    with patch.dict(os.environ, RUI_UNIT_SHARD=f"{index}/{count}"):
                        selected.extend(inventories.query(binary))
                inventories.compare(complete, selected)


if __name__ == "__main__":
    unittest.main()


class MysqlSplitTest(unittest.TestCase):
    MYSQL = {"RUI_TEST_REQUIRE_ENGINES": "sqlite,mysql", "RUI_TEST_MYSQL_SOCKET": "/s",
             "RUI_TEST_MYSQL_ROOT_PASSWORD": "p", "RUI_TEST_MYSQL_RECORD": "/r", "PATH": "/bin"}

    def test_pr_runs_every_test_on_sqlite_and_only_listed_tests_on_mysql(self):
        from store_shards import split_mysql
        sqlite, mysql = split_mysql(dict(self.MYSQL, RUI_STORE_MYSQL_ONLY="store.a. store.b."))
        self.assertEqual(sqlite, {"RUI_TEST_REQUIRE_ENGINES": "sqlite", "PATH": "/bin"})
        self.assertEqual(mysql, dict(self.MYSQL, RUI_UNIT_ONLY="store.a. store.b."))

    def test_promotion_and_runs_without_mysql_do_not_split(self):
        from store_shards import split_mysql
        self.assertIsNone(split_mysql(self.MYSQL))
        self.assertIsNone(split_mysql({"RUI_STORE_MYSQL_ONLY": "store.a.", "PATH": "/bin"}))
