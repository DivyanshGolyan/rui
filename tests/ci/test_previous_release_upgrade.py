from contextlib import ExitStack, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
with patch.object(sys, "argv", [__file__, "rui"]):
    import previous_release_upgrade as upgrade


class UpgradeDiagnosticsTest(unittest.TestCase):
    def test_seed_failure_reports_only_safe_evidence_and_keeps_the_primary_error(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            checkout = root / "checkout"
            schema = checkout / "src/store/schema.zig"
            schema.parent.mkdir(parents=True)
            schema.write_text("pub const schema_version: u32 = 56;\n"
                              "pub const migration_baseline: u32 = 51;\n")
            (checkout / "THIRD_PARTY_NOTICES.md").touch()
            actor = root / "rui"
            actor.write_text("#!/usr/bin/env python3\n" + """\
import json
import os
from pathlib import Path
import shutil
import signal
import sys

args = sys.argv[1:]
if args[-1] == "--help":
    help_text = {
        ("request", "inspect"): "Inspect a request",
        ("host", "serve"): "--set SETTING",
        ("session", "send"): "Requires: --session ID",
        ("session", "start"): "Start a session",
        ("host", "pause"): "Pause a Host",
        ("session", "configure"): "--connection NAME",
    }
    print(help_text[tuple(args[:-1])])
    sys.exit(0)
if args[0] == "--publish-install":
    binary = Path(args[1]) / ".local/bin/rui"
    binary.parent.mkdir(parents=True)
    shutil.copy2(Path(args[2]) / "bin/rui", binary)
    sys.exit(0)

store = Path(args[args.index("--store") + 1])
database = store / "rui.sqlite3"
operation = Path.cwd().name
if args[:2] == ["host", "serve"]:
    store.mkdir()
    database.write_bytes(b"before release")
    with (store / "rui.sqlite3-wal").open("wb") as wal:
        wal.truncate(32 * 1024 * 1024 + 1)
    credentials = store / "credentials"
    credentials.write_bytes(b"private credentials")
    (store / "rui.sqlite3-shm").symlink_to(credentials)
    if operation == "local retention":
        os.mkfifo(store / "rui.backup")
    if operation == "summary":
        (store.parent / "upgrade-summary.json").mkdir()
    if operation == "removal":
        store.chmod(0o500)
    signal.alarm(15)
    print("seed readiness refused", flush=True)
    signal.pause()
if args[:2] == ["host", "status"]:
    print(json.dumps({"status": "ready" if database.read_bytes() == b"before release" else "unavailable"}))
    sys.exit(0)
if args[:2] == ["host", "pause"]:
    if operation == "release":
        sys.exit("Host pause refused")
    database.write_bytes(b"after release")
    sys.exit(0)
sys.exit(f"unexpected fixture command {args}")
""")
            actor.chmod(0o700)
            for operation, retains_fixture, uploads_summary in (
                ("none", False, True),
                ("release", True, True),
                ("summary", False, False),
                ("collection", False, False),
                ("removal", True, True),
                ("local retention", True, True),
            ):
                with self.subTest(operation=operation):
                    case = root / operation
                    case.mkdir()
                    destination = case / "artifacts"
                    if operation == "collection":
                        destination.touch()
                    env = {"HOME": str(case), "TMPDIR": str(case), "RUI_FAILURE_ARTIFACTS": str(destination),
                           "PATH": str(Path(sys.executable).parent) + os.pathsep + os.defpath,
                           "PYTHONPATH": os.pathsep.join(path for path in sys.path if os.path.isabs(path))}
                    if operation == "local retention":
                        env["RUI_UPGRADE_FAILURES"] = str(case)
                    result = subprocess.run(
                        [sys.executable, "-B", ROOT / "tests/integration/previous_release_upgrade.py",
                         "--candidate-release", actor, checkout, checkout],
                        cwd=case, env=env, capture_output=True, text=True, timeout=30,
                    )
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn("HostStartError: malformed Host readiness: b'seed readiness refused'", result.stderr)
                    if operation in ("release", "removal"):
                        self.assertIn("Fixture disposal", result.stderr)
                    retained = list(case.glob("rui-upgrade-*"))
                    self.assertEqual(len(retained), int(retains_fixture), result.stderr)
                    if operation == "release":
                        self.assertIn(f"retained previous release upgrade failure state: {retained[0]}", result.stderr)
                        self.assertEqual((retained[0] / "store/rui.sqlite3").read_bytes(), b"before release")
                    uploaded = sorted(path.relative_to(destination).as_posix()
                                      for path in destination.rglob("*") if path.is_file())
                    self.assertEqual(uploaded, ["root-00/upgrade-summary.json"] if uploads_summary else [], result.stderr)
                    if not uploads_summary:
                        continue
                    files = dict.fromkeys(("rui.sqlite3", "rui.sqlite3-wal", "rui.sqlite3-shm", "rui.backup"))
                    if operation != "release":
                        files.update({
                            "rui.sqlite3": {"present": True, "size": len(b"after release"),
                                            "sha256": hashlib.sha256(b"after release").hexdigest()},
                            "rui.sqlite3-wal": {"present": True, "size": 32 * 1024 * 1024 + 1},
                            "rui.backup": None if operation == "local retention" else {"present": False},
                        })
                    self.assertEqual(json.loads((destination / uploaded[0]).read_text()), {
                        "scenario": "current", "phase": "seed", "previous_format": 56, "candidate_format": 56,
                        "preinstall_main_file_format": None, "release_confirmed": operation != "release", "files": files,
                    })


class DialectTest(unittest.TestCase):
    def test_installed_grammars(self):
        legacy = "rui message --store PATH --record FILE --key KEY --session REF --text FILE|-\n"
        for name, send, start, pause, expected in (
            ("previous", None, False, False, (False, False, False, False)),
            ("address", "rui session send [--to ADDRESS] [--text FILE|-]\n",
             False, False, (True, True, False, False)),
            ("short IDs before pause", "rui session send [--to ID]\n",
             True, False, (True, False, True, True)),
            ("settings document only", "rui session send [--to ID]\n",
             True, True, (True, False, True, True)),
            ("candidate", "rui session send [--to ID]\n",
             True, True, (True, False, True, True)),
        ):
            for refused in (1, 2):
                with self.subTest(name=name, refused=refused):
                    binary = Path("/installed/without/checkout/rui")
                    replies = {(): legacy}
                    if send is not None:
                        replies.update({("request", "inspect"): "rui request inspect [HANDLE]\n",
                                        ("session", "send"): send})
                    if name == "settings document only":
                        replies[("host", "serve")] = "rui host serve [--settings FILE|-]\n"
                    if name == "candidate":
                        replies[("host", "serve")] = "rui host serve [--set PATH=VALUE]\n"
                    if start:
                        replies[("session", "start")] = "rui session start [--store PATH]\n"
                    if pause:
                        replies[("host", "pause")] = "rui host pause [--store PATH]\n"

                    def run(argv, **kwargs):
                        self.assertEqual(argv[0], binary)
                        self.assertEqual(argv[-1], "--help")
                        self.assertEqual(kwargs, dict(input="", capture_output=True, text=True, timeout=5))
                        command = tuple(argv[1:-1])
                        return subprocess.CompletedProcess(argv, 0 if command in replies else refused,
                                                           replies.get(command, legacy), "")

                    with patch.object(upgrade.subprocess, "run", side_effect=run):
                        dialect = upgrade.Dialect(binary)
                    self.assertEqual((dialect.resource_first, dialect.address_send,
                                      dialect.short_ids, dialect.stdin_message), expected)
                    self.assertEqual(dialect.host_settings, name == "candidate")
                    self.assertEqual(dialect.pause, ("host", "pause" if pause else "stop"))
                    self.assertEqual(dialect.serve(), ("host", "serve") if send else ("serve",))
                    with patch.object(upgrade.fixture, "command", return_value={
                        "answer": {"status": "accepted", "session": "k7m2qx"},
                    }) as command:
                        session = dialect.configure(Path("/state"), Path("/store"), "key",
                                                    "upgrade/session", "model")
                    self.assertEqual(session, "k7m2qx" if dialect.short_ids else "upgrade/session")
                    self.assertEqual("--session" in command.call_args.args, not dialect.short_ids)

    def test_unexpected_probe_failure_is_not_an_old_dialect(self):
        for status in (-11, 6):
            with self.subTest(status=status), patch.object(upgrade.subprocess, "run", return_value=
                    subprocess.CompletedProcess([], status, "", "environment failure")):
                with self.assertRaises(AssertionError):
                    upgrade.Dialect(Path("/installed/rui"))

    def test_missing_help_is_not_an_old_dialect(self):
        with patch.object(upgrade.subprocess, "run", return_value=subprocess.CompletedProcess([], 2, "", "")):
            with self.assertRaisesRegex(AssertionError, "No command help"):
                upgrade.Dialect(Path("/installed/rui"))

    def test_upgrade_compares_bindings_in_each_installed_reply(self):
        identity = {"turn": "1", "operation": "2", "attempt": "1"}
        dialect = upgrade.Dialect.__new__(upgrade.Dialect)
        self.assertEqual(dialect.binding({"state": "processing", "binding": identity}), identity)
        self.assertEqual(dialect.binding({"state": "completed", "binding": identity}), identity)
        self.assertTrue(dialect.terminal({"state": "completed"}))
        self.assertFalse(dialect.terminal({"state": "processing", "result": {"status": "completed"}}))
        self.assertEqual(dialect.binding({"processing": identity}), identity)
        self.assertTrue(dialect.terminal({"result": {"status": "completed"}}))
        self.assertFalse(dialect.terminal({"processing": identity}))
        self.assertTrue(dialect.terminal({"state": "cancelled", "result": {"status": "cancelled"}}))


class SupportedRangeTest(unittest.TestCase):
    def test_range_comes_from_target_migrations_not_version_punctuation(self):
        with tempfile.TemporaryDirectory() as directory:
            checkout = Path(directory)
            source = checkout / "src/store/schema.zig"
            source.parent.mkdir(parents=True)
            source.write_text("pub const schema_version: u32 = 56;\n"
                              "pub const migration_baseline: u32 = 51;\n")
            self.assertEqual(upgrade.supported_range(checkout), (51, 56))
            (checkout / "src/store/migrations.zig").write_text(
                "pub const baseline: u32 = 52;\npub const steps = [_]Step{\n    .{\n        .sqlite = &.{},\n"
                "        .mysql = &.{},\n    },\n};\n")
            self.assertEqual(upgrade.supported_range(checkout), (52, 53), "migrations.zig owns both once it exists")
            self.assertEqual(upgrade.supported_format(checkout), 53)
            self.assertEqual(upgrade.supported_range(ROOT)[1], upgrade.supported_format(ROOT))

    def test_historical_source_build_uses_current_native_publisher_not_old_installer(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory).resolve()
            library = home / ".local/lib/rui"
            library.mkdir(parents=True)
            command = home / ".local/bin/rui"
            command.parent.mkdir()
            command.write_bytes(b"historical fixture artifact")
            with patch.dict(upgrade.os.environ, {"HOME": str(home)}), \
                 patch.object(upgrade.subprocess, "check_output", return_value="pinned-sha\n"), \
                 patch.object(upgrade.subprocess, "run") as run:
                upgrade.install(Path("/historical-checkout"), Path("/current-native-rui"))
            calls = [call.args[0] for call in run.call_args_list]
            self.assertEqual(calls[0][:4], ["zig", "build", "-Doptimize=ReleaseSafe", "--prefix"])
            self.assertEqual(calls[1], [Path("/current-native-rui"), "--publish-install", str(home),
                                       calls[0][4], "intentional-source"])
            self.assertFalse(any(Path(str(argument)).name == "install.sh" for call in calls for argument in call))


class RunningUpgradeTest(unittest.TestCase):
    def check_activation(self, *, status="ready", instance="candidate-instance", store="/store",
                         pid=12, executable=Path("/candidate/bin/rui"), version="0.88.0",
                         output="/store: restarted on 0.88.0\n", retired=True,
                         capacity="1", paused=False, bash=True, providers=None, connections=None,
                         reused=None, previous_wire=upgrade.host_process.WIRE_VERSION):
        binary = Path("/candidate/bin/rui")
        previous = {"store": "/store", "instance": "previous-instance", "paused": False, "version": previous_wire,
                    "capabilities": {"bash": True, "providers": {"codex": "endpoint", "openai": "unserved"}}}
        if connections is not None:
            previous["capabilities"] = {"bash": True, "connections": [
                {"name": name, "route": route} for name, route in connections.items()]}
        dialect = Mock()
        dialect.host_status.return_value = status, json.dumps({
            "store": store, "instance": instance, "active_capacity": capacity, "paused": paused,
            "version": upgrade.host_process.WIRE_VERSION,
            "capabilities": {"bash": bash, "connections": [
                {"name": name, "route": route} for name, route in (providers if providers is not None else
                {"codex": "endpoint", "openai": "unserved", "chatgpt": "unserved"}).items() if route != "unserved"]},
        })
        seed = SimpleNamespace(pid=11, poll=lambda: 1 if retired else None)

        def wait(predicate, description, **kwargs):
            self.assertTrue(predicate(), description)
            self.assertEqual(kwargs, {"timeout": 10})

        with ExitStack() as stack:
            stack.enter_context(redirect_stdout(io.StringIO()))
            stack.enter_context(patch.object(upgrade.os_semantics, "unix_stream"))
            stack.enter_context(patch.object(upgrade.os_semantics, "socket_peer_pid", return_value=pid))
            stack.enter_context(patch.object(upgrade.os_semantics, "process_executable", return_value=executable))
            stack.enter_context(patch.object(upgrade, "release_version", return_value=version))
            stack.enter_context(patch.object(upgrade, "wait_for", side_effect=wait))
            stack.enter_context(patch.object(upgrade.subprocess, "run", side_effect=AssertionError("no explicit restart")))
            upgrade.assert_running_upgrade(dialect, binary, Path("/store"), seed,
                previous, "0.88.0", output, reused=reused)
        dialect.host_status.assert_called_once_with(binary, Path("/store"), 5)

    def test_candidate_instance_image_version_and_restart_report(self):
        self.check_activation()

    def test_peer_status_requires_the_right_wire_and_the_serving_instance(self):
        host = {"instance": "serving", "version": "aabbccdd"}

        def check(wire, status, code, *, instance="serving", version=None):
            reply = {"status": status, "version": version or wire, "type": "host_status"}
            if status == "ready":
                reply.update(instance=instance, store="/store")
            result = subprocess.CompletedProcess([], code, json.dumps(reply), "")
            upgrade.assert_peer_status(result, wire, Path("/store"), host)

        check(host["version"], "ready", 0)
        check("22", "incompatible", 6)
        for wire, status, code in (("22", "ready", 0), ("22", "incompatible", 0),
                                   ("22", "owned_unavailable", 0), (host["version"], "incompatible", 6)):
            with self.subTest(wire=wire, status=status, code=code), self.assertRaises(AssertionError):
                check(wire, status, code)
        with self.assertRaises(AssertionError):
            check(host["version"], "ready", 0, instance="retired")
        with self.assertRaises(AssertionError):
            check("22", "incompatible", 6, version=host["version"])

    def test_history_and_fresh_operation_have_independent_offers(self):
        saved = ["bash"]

        def check(*, original=saved, fresh=(), loaded=saved, current=()):
            revision = {"command_key": "upgrade-configure", "tools": saved, "loaded_tools": loaded}
            operations = [{"offered_tools": original}, {"offered_tools": list(fresh)}]
            report = {"session": {"tools": list(current), "loaded_tools": []},
                      "full": {"session_revisions": [revision], "model_operations": operations}}
            upgrade.assert_tool_history(report, saved, [])

        check()
        for change in ({"original": []}, {"fresh": saved}, {"loaded": []}, {"current": saved}):
            with self.subTest(change=change), self.assertRaises(AssertionError):
                check(**change)

    def test_previous_connections_keep_every_served_route(self):
        routes = {"codex": "endpoint", "local": "key_file"}
        self.check_activation(connections=routes, providers=routes)
        for changed in ({"codex": "endpoint"}, {**routes, "local": "endpoint"}, {**routes, "extra": "key_file"}):
            with self.subTest(changed=changed), self.assertRaises(AssertionError):
                self.check_activation(connections=routes, providers=changed)

    def test_compatible_plain_start_must_reuse_the_live_previous_host(self):
        previous = Path("/previous/bin/rui")
        reuse = dict(reused=previous, output=None, instance="previous-instance", pid=11,
                     executable=previous, retired=False)
        self.check_activation(**reuse)
        for change in ({"instance": "new"}, {"pid": 12}, {"executable": Path("/candidate/bin/rui")},
                       {"retired": True}, {"previous_wire": "22"}, {"output": "installer restarted"}):
            with self.subTest(change=change), self.assertRaises(AssertionError):
                self.check_activation(**(reuse | change))

    def test_rejects_installer_leaving_previous_instance_running(self):
        with self.assertRaisesRegex(AssertionError, "left the old Host running"):
            self.check_activation(instance="previous-instance")

    def test_rejects_incomplete_or_misdirected_activation(self):
        for changes in (
            {"status": "unavailable"}, {"store": "/another-store"}, {"pid": 11},
            {"executable": Path("/previous/bin/rui")}, {"version": "0.87.0"},
            {"output": "Installed Rui; no restart performed"}, {"retired": False},
        ):
            with self.subTest(changes=changes), self.assertRaises(AssertionError):
                self.check_activation(**changes)

    def test_rejects_changed_serving_facts(self):
        for changes in (
            {"capacity": "0"}, {"paused": True}, {"bash": False},
            {"providers": {"codex": "unserved", "openai": "unserved", "chatgpt": "unserved"}},
            {"providers": {"codex": "endpoint", "openai": "key_file", "chatgpt": "unserved"}},
            {"providers": {"codex": "endpoint", "openai": "unserved", "chatgpt": "endpoint"}},
        ):
            with self.subTest(changes=changes), self.assertRaises(AssertionError):
                self.check_activation(**changes)

    def test_running_host_does_not_use_unrestartable_hidden_test_flags(self):
        dialect = upgrade.Dialect.__new__(upgrade.Dialect)
        dialect.resource_first = True
        dialect.host_settings = False
        dialect.binary = Path("/previous/bin/rui")
        with patch.object(upgrade.fixture, "RUI", Path("/previous/bin/rui")):
            args = dialect.host_arguments(Path("/store"), "http://127.0.0.1/responses", restartable=True)
        self.assertEqual(args, ["/previous/bin/rui", "host", "serve", "--store", "/store",
                               "--active-capacity", "1", "--provider-endpoint", "http://127.0.0.1/responses"])

        dialect.host_settings = True
        args = dialect.host_arguments(Path("/store"), "http://127.0.0.1/responses", restartable=True)
        self.assertEqual(args, ["/previous/bin/rui", "host", "serve", "--store", "/store",
                                "--set", "providers={}", "--set", "providers.codex.endpoint=http://127.0.0.1/responses",
                                "--set", "providers.codex.unauthenticated=true"])

    def test_candidate_host_uses_call_ceiling_flag_and_generic_settings(self):
        dialect = upgrade.Dialect.__new__(upgrade.Dialect)
        dialect.resource_first = True
        dialect.host_settings = True
        dialect.newest = True
        dialect.binary = Path("/candidate/bin/rui")
        with patch.object(upgrade.fixture, "RUI", Path("/candidate/bin/rui")):
            args = dialect.host_arguments(Path("/store"), "http://127.0.0.1/responses", retry_waits=False)
        self.assertEqual(args, ["/candidate/bin/rui", "host", "serve", "--store", "/store",
                               "--test-call-ceiling", "1", "--set", "providers={}",
                               "--set", "providers.codex.endpoint=http://127.0.0.1/responses",
                               "--set", "providers.codex.unauthenticated=true"])

    def test_resource_diagnostics_keep_the_baseline_executable_and_grammar(self):
        for modern in (False, True):
            dialect = upgrade.Dialect.__new__(upgrade.Dialect)
            dialect.binary = Path("/historical/bin/rui")
            dialect.resource_first = modern
            dialect.host_settings = modern
            with patch.object(upgrade.fixture, "RUI", Path("/candidate/bin/rui")):
                args = dialect.host_arguments(Path("/store"))
            self.assertEqual(args[:4] if not modern else args[:5],
                             ["/historical/bin/rui", "serve", "--store", "/store"] if not modern else
                             ["/historical/bin/rui", "host", "serve", "--store", "/store"])
            self.assertEqual(args[-4:] if modern else args[-2:],
                             ["--set", "execution.activeCapacity=1", "--set", "providers={}"] if modern else
                             ["--active-capacity", "1"])
            self.assertNotIn("--test-retry-waits-ms", args)

    def test_release_installer_uses_real_template_and_local_archive_only(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            binary = root / "native-actor"
            binary.write_bytes(b"archive construction fixture, never executed")
            with patch.object(upgrade, "release_version", return_value="0.88.0"), \
                 patch.object(upgrade.subprocess, "run", return_value=subprocess.CompletedProcess(
                     [], 0, "installer transcript", "")) as run:
                _, output = upgrade.install_candidate_release(ROOT, binary, root)
            self.assertEqual(output, "installer transcript")
            script = (root / "install.sh").read_text()
            self.assertNotIn("@PUBLISH@", script)
            self.assertNotIn("@VERSION@", script)
            self.assertIn('"$prefix/bin/rui" host restart --all', script)
            self.assertIn("actual=$(digest", script)
            command = run.call_args
            self.assertEqual(command.args[0], ["sh", root / "install.sh"])
            self.assertEqual(command.kwargs["timeout"], 60)
            env = command.kwargs["env"]
            self.assertTrue(env["RUI_UPGRADE_LOCAL_ARCHIVE"].startswith("file://"))
            self.assertEqual(env["RUI_NO_MODIFY_PATH"], "1")

    def test_release_installer_nonzero_exit_is_not_masked_by_transcript(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            binary = root / "native-actor"
            binary.write_bytes(b"not executed")
            with patch.object(upgrade, "release_version", return_value="0.88.0"), \
                 patch.object(upgrade.subprocess, "run", return_value=subprocess.CompletedProcess(
                     [], 1, "/store: restarted on 0.88.0", "")), \
                 self.assertRaises(AssertionError):
                upgrade.install_candidate_release(ROOT, binary, root)


if __name__ == "__main__":
    unittest.main()
