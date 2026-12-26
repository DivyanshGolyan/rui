import contextlib
import copy
import io
import json
import os
from pathlib import Path
import re
import runpy
import site
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request
import types
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).parents[2] / ".claude/skills/verify-rui/scripts/verify-rui"


sys.path.insert(0, str(SCRIPT.parents[4] / "tests/integration"))
from terminal_screen import Cell, Cursor, DIVIDER_GLYPHS, Frame, KittyGraphics, composer_drawing


COMPOSER = "\n".join(composer_drawing(30, ["What shall we work on?"], "gpt-6.1-sol · low"))
LEGACY_COMPOSER = "  ──────────────\n  › What shall we work on?\n  ──────────────\n gpt-6.1-sol · low"


def drawn_composer(rows, footer="model · low", width=30, rule="─"):
    if rule == "┄":
        return [rule * width, *(("› " if index == 0 else "  ") + row for index, row in enumerate(rows)),
                rule * width, footer]
    lines = composer_drawing(width, rows, footer)
    return [line.translate(str.maketrans("─╮│╯", "-+|+")) for line in lines] if rule == "-" else lines


def host_cli(state):
    def rui_cmd(*args, **_kwargs):
        if args[:2] == ("host", "status"):
            if not state["serving"]:
                return types.SimpleNamespace(returncode=1, stdout="", stderr="rui: host unavailable")
            connections = [{"name": "codex", "label": "ChatGPT (device code)", "route": "chatgpt_device"}]
            return types.SimpleNamespace(returncode=0, stdout=json.dumps({"instance": "i", "capabilities": {"connections": connections}}), stderr="")
        if args[:2] == ("host", "pause"):
            state["serving"] = False
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")
        raise AssertionError(args)
    return rui_cmd


def hidden_serve_options():
    grammar = (SCRIPT.parents[4] / "src/serve_grammar.zig").read_text()
    names = re.findall(r'hidden(?:Number|Value|Flag)\("([a-z-]+)"', grammar)
    names += re.findall(r'\.name = "([a-z-]+)"[^}]*\.hidden = true', grammar)
    assert "test-call-ceiling" in names and "fault" in names, names
    return {f"--{name}" for name in names}


def real_spawn(argv, **kwargs):
    return subprocess.Popen(argv, **kwargs)


def host_processes(spawn):
    return types.SimpleNamespace(spawn=spawn, holds_store=lambda _run, _pid: True,
                                 clock=lambda: 0.0, sleep=lambda _seconds: None)


DEVICE_URL = "https://auth.openai.com/codex/device"
WRAPPED_URL = "  Open URL        https://auth.openai.com/cod\n                  ex/device\n"


def committed(text, columns=100, lines=20):
    rows = tuple(tuple(Cell(char, None, False) for char in row) for row in text.rstrip("\n").split("\n"))
    return Frame(columns, lines, Cursor(2, 3), False, rows, "121933", "d4cebf", "d4cebf")


def sidebar_card(label, layout):
    ascii = layout.startswith("ascii")
    corner, edge, side = ("+", "-", "|") if ascii else ("╰", "─", "│")
    body = side + " " * 38 + side
    bottom = (corner + edge * 4 + " Settings " + edge * (22 - len(label)) + " " + label + " " + ("+" if ascii else "╯"))
    if layout.endswith("chat"):
        top = "+" + "-" * 20 + "+" if ascii else "╭" + "─" * 20 + "╮"
        body, bottom = body + "         " + top, bottom + "         " + corner + edge * 20
    return body + "\n" + bottom


WITHOUT_SLEEPING = patch("time.sleep")


class VerifyRuiTest(unittest.TestCase):
    def test_resize_ignores_inflight_spinner_until_reset_frame_commits(self):
        import io
        import threading

        terminal_type = runpy.run_path(str(SCRIPT))["FrameTerminal"]
        terminal = terminal_type.__new__(terminal_type)
        capture = types.SimpleNamespace(generation=7, reset_generation=0, frame_reset_generation=0)
        capture.resize = lambda *_: None
        terminal.capture = capture
        terminal.condition = threading.Condition()
        terminal.master = 41
        terminal.output_events = io.StringIO()
        terminal.process = types.SimpleNamespace(output=types.SimpleNamespace(complete=False))
        accepted = []

        def wait(predicate, _description, **_kwargs):
            capture.generation += 1
            accepted.append(predicate(capture))
            capture.reset_generation += 1
            accepted.append(predicate(capture))
            capture.frame_reset_generation = capture.reset_generation
            capture.generation += 1
            accepted.append(predicate(capture))

        terminal.wait = wait
        with patch("fcntl.ioctl"):
            terminal.resize((46, 30))
        self.assertEqual(accepted, [False, False, True])

    def test_image_consent_fixture_emits_one_typed_image_call_then_summary(self):
        from host_process import wait_for

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scratch = root / "scratch"
            scratch.mkdir()
            untrusted = root / "candidate/tests/integration"
            untrusted.mkdir(parents=True)
            (untrusted / "model_fixture.py").write_text('raise RuntimeError("candidate fixture loaded")\n')
            (root / "run.json").write_text(json.dumps({
                "id": "image-consent-test", "scratch": str(scratch),
                "home": str(scratch / "home"), "store": str(scratch / "store"),
                "project": str(scratch), "binary": "/unused/rui",
                "source": str(root / "candidate"),
            }))
            with subprocess.Popen([sys.executable, str(SCRIPT), "_fixture", str(root)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as provider:
                try:
                    port = scratch / "fixture.port"
                    wait_for(lambda: port.exists() or provider.poll() is not None,
                             "image fixture port or child exit", timeout=60)
                    self.assertTrue(port.exists(), "image fixture did not start")
                    url = "http://127.0.0.1:" + port.read_text() + "/responses"
                    user = {"role": "user", "content": "Review with an image consent check."}

                    def request(items):
                        body = json.dumps({"input": items}).encode()
                        with urllib.request.urlopen(urllib.request.Request(url, body,
                                {"Content-Type": "application/json"}), timeout=60) as reply:
                            return [json.loads(line[6:]) for line in reply.read().decode().splitlines()
                                    if line.startswith("data: {")]

                    events = request([user])
                    calls = [event["item"] for event in events
                             if event.get("type") == "response.output_item.done"
                             and event.get("item", {}).get("type") == "function_call"]
                    self.assertEqual(len(calls), 1, events)
                    self.assertEqual(calls[0]["name"], "read_image")
                    self.assertEqual(json.loads(calls[0]["arguments"]), {"path": "design/checkout.png"})
                    request([user, {"type": "function_call_output", "call_id": calls[0]["call_id"],
                                    "output": "Image read denied."}])
                    records = [json.loads(line) for line in (root / "evidence/provider.jsonl").read_text().splitlines()]
                    self.assertEqual([row["kind"] for row in records if "kind" in row],
                                     ["image-consent-call", "tool-summary"])
                finally:
                    provider.terminate()
                    provider.communicate(timeout=60)

    def test_child_imports_user_site_with_synthetic_home(self):
        run_type = runpy.run_path(str(SCRIPT))["Run"]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            base = root / "user-base"
            home = root / "synthetic-home"
            home.mkdir()
            python = sys._base_executable
            user_site = subprocess.check_output(
                [python, "-m", "site", "--user-site"], text=True,
                env={**os.environ, "PYTHONUSERBASE": str(base)},
            ).strip()
            Path(user_site).mkdir(parents=True)
            (Path(user_site) / "verify_rui_fixture_dependency.py").write_text("VALUE = 42\n")
            (root / "run.json").write_text(json.dumps({
                "scratch": str(root), "home": str(home), "store": str(root / "store"),
                "project": str(root), "binary": "/unused/rui",
            }))
            with patch.object(site, "getuserbase", return_value=str(base)):
                env = run_type(root).env()
            command = [python, "-c", "import verify_rui_fixture_dependency; print(verify_rui_fixture_dependency.VALUE)"]
            without = subprocess.run(command, env={k: v for k, v in env.items() if k != "PYTHONUSERBASE"},
                                     capture_output=True, text=True)
            self.assertNotEqual(without.returncode, 0)
            with_base = subprocess.run(command, env=env, capture_output=True, text=True)
            self.assertEqual(with_base.returncode, 0, with_base.stderr)
            self.assertEqual(with_base.stdout.strip(), "42")
            self.assertEqual(env["HOME"], str(home))

    def test_new_sends_seed_to_session_id_from_start_response(self):
        module = runpy.run_path(str(SCRIPT))
        new = module["cmd_new"]
        run_type = module["Run"]
        sent_to = []
        started = []

        def rui_cmd(_run, *args, **_kwargs):
            if args[:2] == ("session", "start"):
                started.append(args)
                return types.SimpleNamespace(returncode=0, stdout=json.dumps({
                    "context": {"store": "/tmp/store", "session": "fybw8c", "kind": "message"},
                    "configuration": {"provider": "codex", "model": "gpt-5.5"},
                    "answer": {"status": "accepted", "replayed": False, "session": "fybw8c", "admission": "1"},
                    "input": {"type": "text", "bytes": "22"}, "queue": {"status": "queued", "admission": "1"},
                }), stderr="request: fixture-request\n")
            sent_to.append(args[args.index("--session") + 1])
            return types.SimpleNamespace(returncode=0, stderr="request: fixture-request\n")

        def fixture(_args, **kwargs):
            kwargs["stdout"].close()
            saved = json.loads(Path(_args[-1], "run.json").read_text())
            self.assertIs(saved.get("no_sessions"), args.no_sessions)
            (Path(kwargs["env"]["TMPDIR"]).parent / "fixture.port").write_text("1234")
            return types.SimpleNamespace(pid=123)

        for no_sessions in (False, True):
            sent_to.clear()
            started.clear()
            with self.subTest(no_sessions=no_sessions), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                build = {"tree": "tree", "binary": "/unused/rui", "files_sha256": {"rui": "hash"}, "source": temp}
                args = types.SimpleNamespace(sha="a" * 40, label="test", active_capacity=2, host_setenv=[], no_sessions=no_sessions, seed=0 if no_sessions else 1)
                replacements = {"CACHE": root / "cache", "SCRATCH_PARENT": root, "load_build": lambda _sha: build,
                                "launch_host": lambda _run: types.SimpleNamespace(stdout='{"instance":"host"}'),
                                "wait_request": lambda *_args: None}
                with patch.dict(new.__globals__, replacements), patch.object(run_type, "rui_cmd", rui_cmd), \
                        patch.object(run_type, "own"), patch("subprocess.Popen", fixture), \
                        patch.dict(sys.modules, {"codex_integration": types.SimpleNamespace(credentials=lambda _path, id_token=None: None, EMAIL_ID="email-id-token")}), \
                        patch.object(sys, "argv", sys.argv[:]), patch.object(sys, "path", sys.path[:]), \
                        contextlib.redirect_stdout(io.StringIO()):
                    new(args)
                    self.assertEqual(sys.path[0], str(SCRIPT.parents[4] / "tests/integration"))
                self.assertEqual(sent_to, [] if no_sessions else ["fybw8c"])
                self.assertEqual(len(started), 0 if no_sessions else 2)
                saved = json.loads(next((root / "cache/runs").glob("*/run.json")).read_text())
                self.assertIs(saved["no_sessions"], no_sessions)
                if no_sessions:
                    self.assertEqual(saved["sessions"], {})

    def test_tap_resolves_recorded_build_in_run_cache(self):
        tap = runpy.run_path(str(SCRIPT))["tap_main"]
        with tempfile.TemporaryDirectory() as temp:
            cache, default = Path(temp) / "run", Path(temp) / "default"
            for identifier in ("a" * 40, "tree-" + "b" * 64):
                with self.subTest(identifier=identifier):
                    for parent, library in ((cache, identifier), (default, "wrong cache")):
                        build = parent / "builds" / identifier
                        build.mkdir(parents=True)
                        (build / "manifest.json").write_text(json.dumps({"screen_library": library}))
                    run = types.SimpleNamespace(root=cache / "runs" / "run",
                                                meta={"sha": identifier, "source": "/source"})
                    def require_screen(record):
                        self.assertEqual(record["screen_library"], identifier)
                        raise RuntimeError("build resolved")
                    with patch.dict(tap.__globals__, {"Run": lambda _path: run, "CACHE": default, "require_screen": require_screen}), \
                            self.assertRaisesRegex(RuntimeError, "build resolved"):
                        tap(types.SimpleNamespace(run="run"))

    def test_scratch_root_follows_host_platform(self):
        for platform, expected in (("darwin", "/private/tmp"), ("linux", "/tmp")):
            with self.subTest(platform=platform), patch.object(sys, "platform", platform):
                self.assertEqual(runpy.run_path(str(SCRIPT))["SCRATCH_PARENT"], Path(expected))

    def test_cleanup_removes_only_run_scratch_under_its_root(self):
        module = runpy.run_path(str(SCRIPT))
        cleanup = module["cmd_cleanup"]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            scratch_parent = root / "scratch"
            scratch_parent.mkdir()
            linked_parent = root / "scratch-link"
            linked_parent.symlink_to(scratch_parent, target_is_directory=True)
            for scratch, parent, removed in (
                (scratch_parent / "vr.owned", scratch_parent, True),
                (scratch_parent / "vr.linked", linked_parent, True),
                (root / "vr.outside", linked_parent, False),
            ):
                scratch.mkdir()
                evidence_root = root / ("run-" + scratch.name)
                (evidence_root / "evidence").mkdir(parents=True)
                (evidence_root / "run.json").write_text(json.dumps({
                    "scratch": str(scratch), "home": str(scratch / "home"),
                    "store": str(scratch / "store"), "project": str(scratch / "project"),
                    "binary": "/unused/rui",
                }))
                with patch.dict(cleanup.__globals__, {"SCRATCH_PARENT": parent}), \
                        contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as result:
                    cleanup(types.SimpleNamespace(run=evidence_root, no_export=True))
                self.assertEqual(result.exception.code, 0)
                self.assertEqual(scratch.exists(), not removed)

    def test_host_starts_without_credentials_and_a_restartable_one_without_hidden_options(self):
        launch = runpy.run_path(str(SCRIPT))["launch_host"]
        for restartable, without_preload in ((False, False), (True, False), (True, True)):
            with self.subTest(restartable=restartable, without_preload=without_preload), \
                    tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                env = {"HOME": str(root), "LD_PRELOAD": "/fixture.so", "FAKETIME_TIMESTAMP_FILE": "/clock"}
                state = {"serving": False}
                run = types.SimpleNamespace(
                    rui=root / "rui", store=root / "store", project=root, evidence=root,
                    meta={"host_options": {"active_capacity": 8, "host_setenv": ["HOST_ONLY=secret"]},
                          "fixture_url": "http://127.0.0.1:1234/responses"},
                    env=lambda: env.copy(), own=lambda *_a, **_k: None, owned=lambda: [], rui_cmd=host_cli(state))
                captured = {}

                def start(argv, **kwargs):
                    captured.update(argv=argv, env=kwargs["env"])
                    kwargs["stdout"].close()
                    kwargs["stderr"].close()
                    state["serving"] = True
                    return types.SimpleNamespace(pid=123, poll=lambda: None)

                with patch("subprocess.Popen", start):
                    launch(run, restartable=restartable, without_preload=without_preload,
                           processes=host_processes(real_spawn))
                argv = captured["argv"]
                settings = [value for flag, value in zip(argv, argv[1:]) if flag == "--set"]
                providers = {"left over from the saved settings"}
                for setting in settings:
                    if setting == "providers={}":
                        providers = set()
                    elif setting.startswith("providers."):
                        providers.add(setting)
                self.assertEqual(providers, {"providers.codex.unauthenticated=true",
                                             "providers.codex.endpoint=http://127.0.0.1:1234/responses"})
                in_force = dict(setting.split("=", 1) for setting in settings)
                self.assertRegex(in_force["models.catalogUrl"], r"^http://127\.0\.0\.1:\d+/")
                self.assertEqual(bool(set(argv) & hidden_serve_options()), not restartable,
                                 "Upgrade refuses to restart a Host launched with a hidden serve option")
                if not restartable:
                    self.assertEqual(argv[argv.index("--test-call-ceiling") + 1], "8")
                self.assertEqual(argv[:3], [str(run.rui), "host", "serve"])
                self.assertEqual(argv[argv.index("--store") + 1], str(run.store))
                self.assertEqual(captured["env"], {
                    "HOME": str(root), "FAKETIME_TIMESTAMP_FILE": "/clock", "HOST_ONLY": "secret",
                    **({} if without_preload else {"LD_PRELOAD": "/fixture.so"})})

    def test_doctor_passes_only_when_every_configured_session_is_listed(self):
        module = runpy.run_path(str(SCRIPT))
        doctor = module["cmd_doctor"]
        normal = {"demo": "demo-id", "approve": "approve-id"}
        listed = {"sessions": [{"reference": sid} for sid in normal.values()]}
        cases = [
            ("normal", {"sessions": normal, "no_sessions": False}, listed, 0, True),
            ("tree build", {"sha": "tree-" + "a" * 64, "sessions": normal}, listed, 0, True),
            ("legacy normal", {"sessions": normal}, listed, 0, True),
            ("intentional empty", {"sessions": {}, "no_sessions": True}, {"sessions": []}, 0, True),
            ("unmarked empty", {"sessions": {}}, {"sessions": []}, 0, False),
            ("unexpected row", {"sessions": {}, "no_sessions": True}, listed, 0, False),
            ("scenario", {"sessions": {"Agent": "agent-id"}, "no_sessions": True},
             {"sessions": [{"reference": "agent-id"}]}, 0, True),
            ("extra row", {"sessions": normal},
             {"sessions": listed["sessions"] + [{"reference": "extra-id"}]}, 0, True),
            ("ID only in label", {"sessions": normal},
             {"sessions": [{"reference": "other-id", "label": "demo-id"},
                           {"reference": "approve-id"}]}, 0, False),
            ("missing scenario ID", {"sessions": {**normal, "Agent": "agent-id"}}, listed, 0, False),
        ]
        for name in normal:
            cases.append(("missing mapping " + name,
                          {"sessions": {key: sid for key, sid in normal.items() if key != name}}, listed, 0, False))
            cases.append(("missing row " + name, {"sessions": normal},
                          {"sessions": [{"reference": sid} for key, sid in normal.items() if key != name]}, 0, False))
        for registry in (None, [], "bad", {"": "id"}, {" ": "id"}, {1: "id"}, {"Agent": ""},
                         {"Agent": " "}, {"Agent": None}, {"Agent": 1}, {"Agent": []}, {"Agent": {}},
                         {"demo": "same", "approve": "same"}):
            cases.append(("invalid registry", {"sessions": registry, "no_sessions": True}, listed, 0, False))
        cases.append(("missing registry", {"no_sessions": True}, {"sessions": []}, 0, False))
        for flag in (None, 0, 1, "true", [], {}):
            cases.append(("invalid flag", {"sessions": normal, "no_sessions": flag}, listed, 0, False))
        for payload in (None, [], {}, {"sessions": None}, {"sessions": {}}, {"sessions": "bad"},
                        {"sessions": [None]}, {"sessions": [{}]}, {"sessions": [{"reference": ""}]},
                        {"sessions": [{"reference": 1}]}, {"sessions": [{"reference": None}]},
                        {"sessions": listed["sessions"] * 2}):
            cases.append(("invalid listing", {"sessions": normal}, payload, 0, False))
        for row in (None, [], {}, {"reference": ""}, {"reference": " "},
                    {"reference": 1}, {"reference": []}, {"reference": {}}):
            cases.append(("invalid extra row", {"sessions": normal},
                          {"sessions": listed["sessions"] + [row]}, 0, False))
        cases.extend([
            ("failed listing", {"sessions": normal}, listed, 1, False),
            ("failed empty listing", {"sessions": {}, "no_sessions": True}, {"sessions": []}, 1, False),
            ("malformed JSON", {"sessions": normal}, "not JSON", 0, False),
        ])
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "rui").touch()
            for name, metadata, payload, rc, passes in cases:
                with self.subTest(name=name, metadata=metadata, payload=payload):
                    reports = []
                    run = types.SimpleNamespace(
                        root=root, scratch=root, home=root / "home", store=root / "store", evidence=root,
                        rui=root / "rui", sock=root / "absent-socket",
                        meta={"sha": "sha", "binary_sha256": "hash", "source": temp,
                              "fixture_url": "http://fixture/responses", "id": "run", "host_instance": "host", **metadata},
                        owned=lambda: [{"kind": "host", "pid": 123, "lstart": "start"}])
                    run.sid = types.MethodType(module["Run"].sid, run)

                    def command(*args, **_kwargs):
                        if args[:2] == ("session", "list"):
                            return types.SimpleNamespace(returncode=rc, stderr="", stdout=payload
                                                         if isinstance(payload, str) else json.dumps(payload))
                        return types.SimpleNamespace(returncode=0, stdout='{"instance":"host"}', stderr="")
                    run.rui_cmd = command
                    replacements = {"Run": lambda _path: run, "sha256": lambda _path: "hash",
                        "load_build": lambda sha: {"sha": sha, "head": "sha", "files_sha256": {"rui": "hash"}},
                        "process_start": lambda _pid: ("start",), "accessibility": lambda: "unused",
                        "append_jsonl": lambda _path, report: reports.append(report)}
                    with patch.dict(doctor.__globals__, replacements), \
                            patch("subprocess.run", side_effect=lambda argv, **_kwargs: types.SimpleNamespace(
                                stdout="sha" if argv[0] == "git" else "n" + str(run.store))), \
                            patch("urllib.request.urlopen", return_value=io.BytesIO(b'{"verify_rui_fixture":"run"}')), \
                            contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as result:
                        doctor(types.SimpleNamespace(run=root, expect_sha=None))
                    self.assertEqual(result.exception.code, 0 if passes else 1)
                    self.assertEqual(reports[0]["verdict"], "PASS" if passes else "ISSUES")


class FramesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.helper = runpy.run_path(str(SCRIPT))

    def scenario(self):
        return {"sizes": ["140x40", "46x30"], "states": [
            {"name": "empty", "open": "overview", "steps": []},
            {"name": "chat", "open": "Fix it", "cast": [
                {"label": "Fix it", "workspace": "code/rui", "mode": "bypass", "messages": ["rich answer"]}
            ], "steps": [{"text": "/help"}, {"keys": ["Enter"]}, {"wait": "Keys", "timeout": 2}]},
        ]}

    def test_deleted_content_sql_prepares_against_the_current_store_schema(self):
        import codecs
        import sqlite3
        table = (SCRIPT.parents[4] / "src/store/rsql_table.zig").read_text()
        literal = re.search(r'pub const sqlite_ddl = "((?:[^"\\]|\\.)*)";', table).group(1)
        with contextlib.closing(sqlite3.connect(":memory:")) as database:
            database.executescript(codecs.decode(literal, "unicode_escape"))
            for name, sql in vars(self.helper["DELETED_CONTENT_SQL"]).items():
                with self.subTest(name):
                    database.execute("EXPLAIN " + sql, (None,) * sql.count("?"))

    def test_deleting_content_restarts_the_host_when_the_delete_fails(self):
        helper = runpy.run_path(str(SCRIPT))
        calls = []
        def fail(*_):
            raise helper["FrameFailure"]("no such Message")
        run = types.SimpleNamespace(frame_served="served")
        delete = helper["delete_message_content"]
        delete.__globals__.update(stop_host=lambda _: calls.append("stop"), launch_host=lambda _: calls.append("launch"),
                                  delete_stopped_content=fail)
        with self.assertRaisesRegex(helper["FrameFailure"], "no such Message"):
            delete(run, "abcdef", [9])
        self.assertEqual(calls, ["stop", "launch"])
        self.assertIsNone(run.frame_served)

    def test_host_suspension_signals_only_the_verified_owned_process_and_logs_it(self):
        control = self.helper["frame_host_suspension"]
        host = {"kind": "host", "pid": 123, "lstart": "owned start"}
        run = types.SimpleNamespace(owned=lambda: [host], evidence=Path("/evidence"))
        with patch.dict(control.__globals__, {"process_start": lambda _pid: ("owned start", "rui host serve"),
                "append_jsonl": unittest.mock.Mock()}), patch.object(os, "kill") as kill:
            log = control.__globals__["append_jsonl"]
            control(run, True)
            with self.assertRaisesRegex(self.helper["FrameFailure"], "already suspended"):
                control(run, True)
            control(run, False)
            control(run, False)
            self.assertEqual(kill.call_args_list, [unittest.mock.call(123, self.helper["signal"].SIGSTOP),
                                                  unittest.mock.call(123, self.helper["signal"].SIGCONT)])
            self.assertEqual([call.args[1]["signal"] for call in log.call_args_list], ["STOP", "CONT"])
            self.assertIsNone(run.frame_suspended_host)
        for owned, current in (([], None), ([host], None), ([host], ("reused PID", "other")),
                               ([host, {**host, "pid": 124}], ("owned start", "rui host serve"))):
            with self.subTest(owned=owned, current=current):
                run = types.SimpleNamespace(owned=lambda: owned, evidence=Path("/evidence"))
                with patch.dict(control.__globals__, {"process_start": lambda _pid: current}), \
                        patch.object(os, "kill") as kill, self.assertRaises(self.helper["FrameFailure"]):
                    control(run, True)
                kill.assert_not_called()
        run = types.SimpleNamespace(frame_suspended_host=host, evidence=Path("/evidence"))
        with patch.dict(control.__globals__, {"process_start": lambda _pid: ("reused PID", "other")}), \
                patch.object(os, "kill") as kill, self.assertRaises(self.helper["FrameFailure"]):
            control(run, False)
        kill.assert_not_called()

    def test_host_suspension_retains_cleanup_authority_when_logging_or_resume_fails(self):
        control = self.helper["frame_host_suspension"]
        host = {"kind": "host", "pid": 123, "lstart": "owned start"}
        run = types.SimpleNamespace(owned=lambda: [host], evidence=Path("/evidence"))
        with patch.dict(control.__globals__, {"process_start": lambda _pid: ("owned start", "rui host serve"),
                "append_jsonl": unittest.mock.Mock(side_effect=OSError("log unavailable"))}), \
                patch.object(os, "kill") as kill:
            with self.assertRaisesRegex(OSError, "log unavailable"):
                control(run, True)
            self.assertEqual(run.frame_suspended_host, host)
            with self.assertRaisesRegex(OSError, "log unavailable"):
                control(run, False)
            self.assertIsNone(run.frame_suspended_host)
            self.assertEqual(kill.call_count, 2)
        run.frame_suspended_host = host
        with patch.dict(control.__globals__, {"process_start": lambda _pid: ("owned start", "rui host serve")}), \
                patch.object(os, "kill", side_effect=PermissionError("no resume")):
            with self.assertRaisesRegex(PermissionError, "no resume"):
                control(run, False)
            self.assertEqual(run.frame_suspended_host, host)

    def test_frame_state_resumes_owned_host_on_success_and_capture_or_step_failure(self):
        command = self.helper["cmd_frames"]
        scenario = {"sizes": ["140x40"], "states": [{"name": name, "open": "overview", "steps": []} for name in ("empty", "chat")]}
        for capture_ok, failing in ((True, None), (False, None), (True, "chat")):
            with self.subTest(capture_ok=capture_ok, failing=failing):
                resume = unittest.mock.Mock()
                with patch.dict(command.__globals__, {"frame_host_suspension": resume}), \
                        contextlib.redirect_stderr(io.StringIO()):
                    if capture_ok and failing is None:
                        calls, _records = self.run_frames_scenario(scenario)
                        self.assertIn(("close",), calls)
                    else:
                        with self.assertRaises(SystemExit):
                            self.run_frames_scenario(scenario, capture_ok=capture_ok, failing_state=failing)
                self.assertEqual(resume.call_count, 2)
                self.assertTrue(all(call.args[1] is False for call in resume.call_args_list))

    def test_peer_cast_configures_empty_and_relays_every_message_from_a_live_sender(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            run = types.SimpleNamespace(home=root, root=root, store=root / "store",
                                        meta={"sessions": {"Person": "person"}}, sid=lambda _name: "person")
            calls = []
            def command(*args, **kwargs):
                calls.append((args, kwargs))
                payload = {"work": {"state": {"kind": "finished"}}} if args[1] == "inspect" else {
                    "context": {"session": "agent1"}}
                return types.SimpleNamespace(returncode=0, stdout=json.dumps(payload), stderr="request: key\n")
            run.rui_cmd = command
            seed = self.helper["seed_cast"]
            with patch.dict(seed.__globals__, frame_request=unittest.mock.Mock()):
                seed(run, [{"label": "Agent", "sender": "Person", "workspace": "code/quiet",
                            "mode": "bypass", "messages": ["First", "Second"]}])
            self.assertEqual(calls[0][0][:2], ("session", "configure"))
            self.assertIsNone(calls[0][1]["input"])
            sends = [(args, kwargs) for args, kwargs in calls if args[1] == "send"]
            self.assertEqual([kwargs["input"] for _, kwargs in sends],
                             ["relay to agent1: First", "relay to agent1: Second"])
            self.assertTrue(all(args[-1] == "person" for args, _ in sends))
            self.assertEqual(run.meta["sessions"]["Agent"], "agent1")
        data = self.scenario()
        data["states"][1]["cast"][0]["sender"] = "missing"
        with self.assertRaisesRegex(ValueError, "sender"):
            self.helper["validate_scenario"](data)

        for sender in ([], {}, None):
            data["states"][1]["cast"][0]["sender"] = sender
            with self.subTest(sender=sender), self.assertRaisesRegex(ValueError, "sender"):
                self.helper["validate_scenario"](data)
        data = self.scenario()
        data["states"][1]["cast"][0].update(sender="Person", settle="stop")
        data["states"][0]["cast"] = [{"label": "Person", "workspace": "code/quiet",
                                      "mode": "bypass", "messages": ["Ready"]}]
        data["states"][1]["needs"] = ["empty"]
        with self.assertRaisesRegex(ValueError, "sender cast supports"):
            self.helper["validate_scenario"](data)

    def test_mouse_targets_first_drawn_cell_and_records_no_reporting_mode(self):
        import threading
        owner = self.helper["FrameTerminal"]
        frame = committed("中Settings Settings")
        row = (Cell("中", None, False), Cell("", None, False)) + frame.cells[0][1:]
        frame = frame._replace(cells=(row,))
        for payload in (b"", b"encoded"):
            with self.subTest(payload=payload), tempfile.TemporaryDirectory() as temp:
                terminal = owner.__new__(owner)
                terminal.condition = threading.Condition()
                terminal.process = types.SimpleNamespace(output=types.SimpleNamespace(check=lambda: None))
                terminal.pressed = None
                terminal.log = Path(temp)
                events, writes = [], []
                terminal.capture = types.SimpleNamespace(frame=frame, generation=1, mouse=lambda *args, **kw:
                    (events.append((args, kw)) or payload))
                terminal.write = lambda data, _kind: writes.append(data)
                terminal.mouse({"at": "Settings", "do": "click"}, repaint=False)
                self.assertEqual([event[0] for event in events], [("press", 2, 0, "left"), ("release", 2, 0, "left")])
                self.assertEqual([event[1]["pressed"] for event in events], [False, True])
                self.assertEqual(b"".join(writes), payload * 2)
                self.assertEqual([r["emitted"] for r in self.helper["read_jsonl"](terminal.log / "mouse.jsonl")], [bool(payload)] * 2)
                with self.assertRaisesRegex(self.helper["FrameFailure"], "absent from committed frame"):
                    terminal.mouse({"at": "absent", "do": "move"})
                with self.assertRaisesRegex(self.helper["FrameFailure"], "outside"):
                    terminal.mouse({"at": [100, 0], "do": "click"})

    def mouse_terminal(self, root, payload=b"encoded"):
        import threading
        terminal = self.helper["FrameTerminal"].__new__(self.helper["FrameTerminal"])
        terminal.condition = threading.Condition()
        terminal.process = types.SimpleNamespace(output=types.SimpleNamespace(check=lambda: None, complete=False))
        terminal.pressed = None
        terminal.log = root
        frame = committed("Settings")
        terminal.capture = types.SimpleNamespace(frame=frame, generation=1, completed=frame.text,
                                                 mouse=unittest.mock.Mock(return_value=payload))
        terminal.write = unittest.mock.Mock()
        return terminal

    def test_mouse_waits_for_delayed_committed_style_change_before_capture(self):
        for action in ("move", "click", "press", "release", "wheel-up", "wheel-down"):
            with self.subTest(action=action), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                terminal = self.mouse_terminal(root)
                before = terminal.frame
                hovered = before._replace(cells=((before.cells[0][0]._replace(bg="345678"),)
                                                 + before.cells[0][1:],))
                pending = iter(((1, hovered), (2, before), (3, hovered)))

                def repaint(_timeout):
                    terminal.write.assert_called()
                    terminal.capture.generation, terminal.capture.frame = next(pending)

                with patch.object(terminal.condition, "wait", side_effect=repaint) as waited:
                    self.helper["frame_steps"](None, terminal, [{"mouse": {"at": "Settings", "do": action}}])
                self.assertEqual(waited.call_count, 3)
                record = self.helper["frame_capture"](types.SimpleNamespace(meta={"sha": "a" * 40}),
                    terminal, root, {"name": "hover", "steps": [], "expect": "Settings"}, (100, 20), None)
                self.assertTrue(record["ok"])
                self.assertIn("background:#345678", (root / record["files"]["html"]).read_text())
                self.assertEqual((root / record["files"]["txt"]).read_text(), "Settings\n")
                self.assertEqual((root / record["files"]["ansi"]).read_bytes().decode(),
                                 self.helper["cells_render"](hovered)[1])

    def test_mouse_withheld_repaint_fails_even_after_an_identical_commit(self):
        for target in ("Settings", [0, 0]):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as temp:
                terminal = self.mouse_terminal(Path(temp))

                def identical_commit(_timeout):
                    terminal.capture.generation += 1

                with patch.object(terminal.condition, "wait", side_effect=identical_commit) as waited, \
                        patch("time.monotonic", side_effect=[0, 0, 21]), \
                        self.assertRaises(self.helper["FrameFailure"]) as failure:
                    self.helper["frame_steps"](None, terminal, [{"mouse": {"at": target, "do": "move"}}])
                self.assertIn(f"mouse move at {target} did not repaint", str(failure.exception))
                self.assertEqual(waited.call_count, 1)
                terminal.write.assert_called_once_with(b"encoded", "mouse")

    def test_mouse_explicit_no_repaint_does_not_wait(self):
        with tempfile.TemporaryDirectory() as temp:
            terminal = self.mouse_terminal(Path(temp))
            with patch.object(terminal, "wait") as waited:
                self.helper["frame_steps"](None, terminal, [
                    {"mouse": {"at": "Settings", "do": "move"}, "repaint": False}])
            waited.assert_not_called()
            terminal.write.assert_called_once_with(b"encoded", "mouse")

    def test_mouse_no_emitted_bytes_does_not_wait_and_keeps_logging(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            terminal = self.mouse_terminal(root, payload=b"")
            with patch.object(terminal, "wait") as waited:
                self.helper["frame_steps"](None, terminal, [{"mouse": {"at": "Settings", "do": "click"}}])
            waited.assert_not_called()
            terminal.write.assert_not_called()
            events = self.helper["read_jsonl"](root / "mouse.jsonl")
            self.assertEqual([event["action"] for event in events], ["press", "release"])
            self.assertEqual([event["emitted"] for event in events], [False, False])

    def test_playback_domain(self):
        playback = self.helper["playback"]
        cases = [
            ([(0, "one")], [("one", 2)]),
            ([(0, "one"), (1_000_000_000, "one"), (20_000_000_000, "two"),
              (20_000_000_001, "three"), (20_500_000_001, "last")],
             [("one", 1.5), ("three", .5), ("last", 2)]),
            ([(t, str(t)) for t in (0, 1, 79_999_999, 80_000_000, 90_000_000, 160_000_000)],
             [("79999999", .06), ("90000000", .07), ("160000000", 2)]),
            ([(0, "a"), (10_000_000, "b"), (20_000_000, "a"), (80_000_000, "a")], [("a", 2)]),
        ]
        for entries, expected in cases:
            with self.subTest(entries=entries):
                actual = playback((t, committed(text)) for t, text in entries)
                self.assertEqual([(frame.text, delay) for frame, delay in actual], expected)
        frame = committed("same")
        changed_cursor = frame._replace(cursor=Cursor(0, 0), visible=True)
        self.assertEqual(list(playback(iter([(0, frame), (100_000_000, changed_cursor)]))), [(frame, 2)])
        with self.assertRaisesRegex(self.helper["FrameFailure"], "no committed recording frames"):
            list(playback(iter([])))

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_replay_timed_bytes_resize_stop_and_silent_queries(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            chunks = [b"\x1b]11;?\x1b\\\x1b[?2026hfirst\x1b[?2026l\x1b[?2026h\rsecond\x1b[?2026",
                      b"l\x1b[?2026h\rthird \x1b[?2026l", b"\x1b[?2026h\rignored\x1b[?2026l"]
            with open(root / "output.bin", "wb") as raw, open(root / "output.jsonl", "w") as events:
                for i, chunk in enumerate(chunks):
                    if i == 2:
                        events.write(json.dumps({"t_ns": 30, "resize": [20, 4]}) + "\n")
                    with patch("time.monotonic_ns", return_value=10 + i):
                        self.helper["timed_output"](raw, events, chunk)
            before = {path.name: path.read_bytes() for path in root.iterdir()}
            frames = list(self.helper["replay"](root, (12, 3), "day"))
            self.assertEqual([(t, frame.text.strip()) for t, frame in frames[:3]],
                             [(10, "first"), (11, "second"), (11, "third")])
            self.assertEqual(frames[0][1].background, self.helper["THEMES"]["day"][0].lstrip("#"))
            self.assertTrue(all("ignored" not in frame.text for _, frame in frames))
            self.assertEqual(before, {path.name: path.read_bytes() for path in root.iterdir()})
            self.assertEqual(frames, list(self.helper["replay"](root, (12, 3), "day")))
            (root / "output.bin").write_bytes(b"")
            with self.assertRaisesRegex(self.helper["FrameFailure"], "truncated"):
                list(self.helper["replay"](root, (12, 3), "day"))

    def test_renderer_jobs_for_stills_and_movie_and_concat_durations(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            jobs = io.StringIO()
            self.helper["render_job"](jobs, root / "still.html")
            function = self.helper["recording_jobs"]
            timed = [(0, committed("one")), (100_000_000, committed("two"))]
            with patch.dict(function.__globals__, {"replay": lambda *_args: iter(timed)}):
                concat = function(root, (100, 20), "night", root / "movie", jobs)
            entries = [json.loads(line) for line in jobs.getvalue().splitlines()]
            self.assertEqual(entries, [
                {"html": str(root / "still.html"), "png": str(root / "still.png"), "scale": 2, "opaque": False},
                *[{"html": str(root / f"movie/{i:06d}.html"), "png": str(root / f"movie/{i:06d}.png"),
                   "scale": 1, "opaque": True} for i in range(2)],
            ])
            self.assertIn("one", (root / "movie/000000.html").read_text())
            self.assertEqual(concat.read_text().splitlines(), [
                f"file '{root}/movie/000000.png'", "duration 0.100",
                f"file '{root}/movie/000001.png'", "duration 2.000", f"file '{root}/movie/000001.png'",
            ])

    def test_renderer_job_canonicalizes_absolute_and_relative_aliases(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            actual = root / "actual"
            actual.mkdir()
            alias = root / "alias"
            alias.symlink_to(actual, target_is_directory=True)
            with contextlib.chdir(root):
                for path in (alias / "still.html", Path("alias/still.html")):
                    for movie in (False, True):
                        with self.subTest(path=path, movie=movie):
                            jobs = io.StringIO()
                            self.helper["render_job"](jobs, path, movie=movie)
                            self.assertEqual(json.loads(jobs.getvalue()), {
                                "html": str(actual / "still.html"), "png": str(actual / "still.png"),
                                "scale": 1 if movie else 2, "opaque": movie,
                            })

    def test_ffmpeg_retains_canvas_and_update_only_changed_rectangles(self):
        try:
            from PIL import Image, ImageDraw
        except ImportError:
            self.skipTest("Pillow is optional")
        import shutil
        if not shutil.which("ffmpeg"):
            self.skipTest("ffmpeg is required for recordings")
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            for i in range(2):
                image = Image.new("RGB", (64, 32), (18, 25, 51))
                ImageDraw.Draw(image).rectangle((10 + i * 4, 10, 12 + i * 4, 12), fill="white")
                image.save(out / f"{i}.png")
            concat = out / "frames.concat"
            concat.write_text(f"file '{out}/0.png'\nduration 0.200\nfile '{out}/1.png'\nduration 2.000\nfile '{out}/1.png'\n")
            self.helper["encode_recording"](concat, out / "movie.gif")
            with Image.open(out / "movie.gif") as movie:
                movie.seek(1)
                extent = movie.tile[0].extents
                self.assertLess((extent[2] - extent[0]) * (extent[3] - extent[1]), 64 * 32 // 2)
                self.assertEqual(movie.disposal_method, 1)
                self.assertGreaterEqual(movie.info["duration"], 2000)
                self.assertEqual(movie.convert("RGB").getpixel((15, 11)), (255, 255, 255))
            record = {"name": "state", "size": "100x20", "files": {"png": "still.png", "gif": "movie.gif"},
                      "status": "ok", "ok": True, "note": "", "reason": None}
            self.helper["frames_index"](out, [record], True)
            self.assertIn('src="movie.gif"', (out / "index.html").read_text())

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_plain_pty_sets_size_before_exec_answers_queries_and_commits_exit(self):
        program = r"""
import os, signal, tty
tty.setraw(0)
os.write(1, b'\x1b]11;?\x1b\\')
reply = os.read(0, 128)
def draw(text):
    width, height = os.get_terminal_size()
    os.write(1, ('\x1b[?2026h\x1b[2J\x1b[H' + str(width) + 'x' + str(height) + ':' + text + '\x1b[?2026l').encode())
signal.signal(signal.SIGWINCH, lambda *_args: draw('resized'))
draw(reply.hex() + (":foreground" if os.getsid(0) != os.getpid() and os.tcgetpgrp(0) == os.getpgrp() else ":leader"))
while True:
    data = os.read(0, 1)
    if data == b'q':
        os.write(1, b'\x1b[2J\x1b[Hexited')
        break
    draw(data.decode())
"""
        terminal_type = self.helper["FrameTerminal"]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            run = types.SimpleNamespace(evidence=root, project=root, env=lambda **_extra: dict(os.environ))
            with patch.dict(terminal_type.__init__.__globals__, {"session_argv": lambda *_args: [sys.executable, "-c", program]}):
                terminal = terminal_type(run, {"name": "native", "open": "overview", "theme": "day"}, (80, 8))
            try:
                terminal.wait(lambda c: "80x8:1b5d31313b7267623a663366332f656565652f653265321b5c" in c.completed,
                              "initial size and OSC answer")
                self.assertIn(":foreground", terminal.frame.text)
                terminal.write(b"x")
                terminal.wait(lambda c: "80x8:x" in c.completed, "typed x")
                terminal.resize((50, 10))
                self.assertIn("50x10:resized", terminal.frame.text)
                terminal.write(b"q")
                terminal.wait(lambda c: terminal.collected and "exited" in c.completed, "quiescent exit", allow_exit=True)
                self.assertEqual(terminal.status, 0)
                with self.assertRaisesRegex(self.helper["FrameFailure"], "Rui exited"):
                    terminal.wait(lambda _c: False, "unreachable")
            finally:
                terminal.close()
            events = self.helper["read_jsonl"](terminal.log / "output.jsonl")
            self.assertEqual([event["resize"] for event in events if "resize" in event], [[50, 10]])
            offset = 0
            for event in events:
                self.assertIn("t_ns", event)
                if "resize" not in event:
                    self.assertEqual(event["offset"], offset)
                    self.assertEqual(set(event), {"t_ns", "offset", "n"})
                    offset += event["n"]
            self.assertEqual(offset, (terminal.log / "output.bin").stat().st_size)
            with self.assertRaises(OSError):
                os.fstat(terminal.master)

    def assert_collector_failure_marks_state(self, phase):
        from host_process import wait_for
        command = self.helper["cmd_frames"]
        terminal_type = self.helper["FrameTerminal"]
        capture = self.helper["frame_capture"]
        feed, collected = terminal_type._feed, terminal_type._collected
        failure = RuntimeError("final commit failed" if phase == "final-commit" else "collection failed")
        seen = []
        program = r"""
import os, signal, tty
tty.setraw(0)
def draw():
    os.write(1, 'ESC[?2026hESC[2JESC[H─────────╮\r\nReady    │\r\n── x ────╯ESC[?2026l'.replace('ESC', chr(27)).encode())
signal.signal(signal.SIGWINCH, lambda *_args: draw())
draw()
while True:
    data = os.read(0, 1)
    if data == b'f':
        os.write(1, b'x')
    elif data == b'q':
        break
"""

        def failing_feed(terminal, data):
            if getattr(terminal, "fail_feed", False):
                raise failure
            return feed(terminal, data)

        def failing_commit(terminal, error):
            if terminal.state["name"] == "failing" and phase == "final-commit":
                with patch.object(terminal.capture, "commit", side_effect=failure):
                    return collected(terminal, error)
            return collected(terminal, error)

        def fail_collection(terminal):
            terminal.fail_feed = phase != "final-commit"
            terminal.write(b"q" if phase == "final-commit" else b"f")
            wait_for(lambda: terminal.collected, "injected collector outcome", drain=False)
            self.assertNotIn("error", vars(terminal))
            for read in (lambda: terminal.frame,
                         lambda: terminal.wait(lambda _capture: True, "already visible", timeout=0, allow_exit=True)):
                with self.assertRaises(RuntimeError) as raised:
                    read()
                self.assertIs(raised.exception, failure)

        def capture_with_failure(run, terminal, out, state, size, reason):
            last = state["name"] == "failing" and size == state["sizes"][-1]
            if last and phase == "before-capture":
                fail_collection(terminal)
            record = capture(run, terminal, out, state, size, reason)
            seen.append((state["name"], size))
            if last and phase != "before-capture":
                fail_collection(terminal)
            return record

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / "scenario.json"
            source.write_text(json.dumps({"sizes": ["80x8", "60x6"], "states": [
                {"name": name, "open": "overview", "steps": [], "expect": "Ready"}
                for name in ("failing", "healthy")]}))
            run = types.SimpleNamespace(root=root, home=root / "home", store=root / "store",
                                        project=root, evidence=root / "evidence", meta={"sha": "a" * 40},
                                        env=lambda **_extra: dict(os.environ))
            args = types.SimpleNamespace(sha="a" * 40, scenario=source, sizes=None, only=None,
                                         no_png=True, record=False, keep=False, out=str(root / "out"))
            replacements = {"Run": lambda _path: run, "cmd_new": lambda _args: print(root),
                            "cmd_cleanup": lambda _args: None,
                            "load_build": lambda _sha: {"screen_library": os.environ["RUI_TEST_GHOSTTY_VT"]},
                            "session_argv": lambda *_args: [sys.executable, "-c", program],
                            "frame_capture": capture_with_failure}
            with patch.dict(command.__globals__, replacements), patch.dict(os.environ), \
                    patch.object(terminal_type, "_feed", failing_feed), \
                    patch.object(terminal_type, "_collected", failing_commit), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit) as result:
                command(args)
            self.assertEqual(result.exception.code, 1)
            records = json.loads((root / "out/frames.json").read_text())
            self.assertIn("failed: " + str(failure), (root / "out/index.html").read_text())
            failed = [record for record in records if record["name"] == "failing"]
            healthy = [record for record in records if record["name"] == "healthy"]
            self.assertEqual(len(failed), 2)
            self.assertTrue(all(not record["ok"] and record["status"] == "failed"
                                and record["reason"] == str(failure) for record in failed))
            self.assertEqual(len(healthy), 2)
            self.assertTrue(all(record["ok"] for record in healthy))
            if phase == "before-capture":
                self.assertNotIn(("failing", (60, 6)), seen)
            else:
                self.assertIn(("failing", (60, 6)), seen)
                self.assertTrue(all("html" in record["files"] for record in failed))

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_mouse_steps_send_first_matching_cell_and_exact_sgr_bytes(self):
        import threading
        from terminal_screen import ScreenCapture
        steps, owner = self.helper["frame_steps"], self.helper["FrameTerminal"]
        for action, expected in (("move", b"\x1b[<35;7;2M"),
                                 ("click", b"\x1b[<0;7;2M\x1b[<0;7;2m")):
            with self.subTest(action=action), tempfile.TemporaryDirectory() as temp:
                terminal = owner.__new__(owner)
                terminal.condition = threading.Condition()
                terminal.process = types.SimpleNamespace(output=types.SimpleNamespace(check=lambda: None, complete=False))
                terminal.pressed = None
                terminal.log = Path(temp)
                terminal.capture = ScreenCapture(40, 8)
                self.addCleanup(terminal.capture.free)
                terminal.capture.feed("\x1b[?1003h\x1b[?1006hHeader\r\n界e\u0301   Target Target\r\nTarget".encode())
                terminal.capture.commit()
                writes = []
                terminal.write = lambda data, _kind: writes.append(data)
                steps(None, terminal, [{"mouse": {"at": "Target", "do": action}, "repaint": False}])
                self.assertEqual(b"".join(writes), expected)
                self.assertTrue(all(row["at"] == [6, 1]
                                    for row in self.helper["read_jsonl"](terminal.log / "mouse.jsonl")))

    def test_mouse_absent_target_fails_without_injection(self):
        import threading
        owner = self.helper["FrameTerminal"]
        terminal = owner.__new__(owner)
        terminal.condition = threading.Condition()
        terminal.process = types.SimpleNamespace(output=types.SimpleNamespace(check=lambda: None))
        terminal.capture = types.SimpleNamespace(frame=committed("Other"), mouse=unittest.mock.Mock())
        terminal.write = unittest.mock.Mock()
        with self.assertRaisesRegex(self.helper["FrameFailure"], "mouse target absent from committed frame: 'Missing'"):
            self.helper["frame_steps"](None, terminal, [{"mouse": {"at": "Missing", "do": "move"}}])
        terminal.capture.mouse.assert_not_called()
        terminal.write.assert_not_called()

    def test_sizes(self):
        parse = self.helper["parse_sizes"]
        self.assertEqual(parse("140x40,46x30"), [(140, 40), (46, 30)])
        self.assertEqual(parse(["1x1"]), [(1, 1)])
        for value in (None, [], "", "0x30", "46x0", "-1x3", "12X3", "12x", "2x3,", "2x3,2x3", [42], " 2x3"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                parse(value)

    def test_committed_cells_render_one_style_to_ansi_and_html(self):
        frame = committed("<script>&")
        cell = Cell("<script>&", 1, True, True, "0000ff", True, True, 3, True,
                    False, False, True, "ff0000", "00ff00")
        frame = frame._replace(cells=((cell,),), visible=True)
        plain, ansi, page = self.helper["cells_render"](frame)
        self.assertEqual(plain, "<script>&\n")
        for code in ("38;2;255;0;0", "48;2;0;0;255", "7", "4:3", "58;2;0;255;0"):
            self.assertIn(code, ansi)
        for snippet in ("&lt;script&gt;&amp;", "font-weight:700", "font-style:italic", "color-mix",
                        "text-decoration-style:wavy", "underline line-through overline", "left:2ch",
                        "width:100ch", ".r>span{display:inline-block;height:100%;vertical-align:top}"):
            self.assertIn(snippet, page)
        self.assertNotIn("<script>", page)
        hidden = self.helper["cells_render"](frame._replace(visible=False))[2]
        self.assertNotIn('<i id=c', hidden)

    def test_kitty_placements_draw_over_their_cells_in_html(self):
        graphics = KittyGraphics()
        graphics.command("f=100,s=3,v=2,i=1,m=1", "QUJD", Cursor(0, 0))
        graphics.command("m=0", "REVG", Cursor(0, 0))
        graphics.command("f=24,s=1,v=1,i=2", "AAAA", Cursor(0, 0))
        graphics.command("a=p,i=1,r=3,c=6,C=1", "", Cursor(2, 1))
        graphics.command("a=p,i=1,r=3,c=6,C=1", "", Cursor(12, 1))
        graphics.command("a=p,i=2,r=1,c=1", "", Cursor(0, 0))
        self.assertEqual([(p.x, p.y, p.columns, p.rows, p.png) for p in graphics.shown()],
                         [(2, 1, 6, 3, "QUJDREVG"), (12, 1, 6, 3, "QUJDREVG")])
        frame = committed("x")._replace(images=graphics.shown()[:1])
        page = self.helper["cells_render"](frame)[2]
        self.assertIn('src="data:image/png;base64,QUJDREVG" style="left:2ch;top:1.35em;width:6ch;height:4.05em', page)
        self.assertIn("pre>img{position:absolute}", page)
        graphics.command("a=d", "", Cursor(0, 0))
        self.assertEqual(graphics.shown(), ())
        graphics.command("a=p,i=1,r=3,c=6", "", Cursor(2, 1))
        graphics.command("a=d,d=I,i=1", "", Cursor(0, 0))
        self.assertEqual((graphics.shown(), graphics.images), ((), {}))
        self.assertNotIn("<img", self.helper["cells_render"](committed("x"))[2])

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_kitty_command_split_across_reads_places_its_image(self):
        from terminal_screen import ScreenCapture
        capture = ScreenCapture(20, 4)
        self.addCleanup(capture.free)
        for byte in b"ab\x1b_Gf=100,i=7;QUJD\x1b\\\r\ncd\x1b_Ga=p,i=7,r=2,c=3\x1b\\":
            capture.cells(bytes([byte]))
        self.assertEqual([(p.x, p.y, p.columns, p.rows, p.png) for p in capture.graphics.shown()],
                         [(2, 1, 3, 2, "QUJD")])

    def test_process_start_treats_zombie_as_exited(self):
        ps = self.helper["process_start"]
        with patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0,
                   stdout="Z    Wed Nov 11 07:56:31 2026 [tmux: server] <defunct>\n")):
            self.assertIsNone(ps(42))
        with patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0,
                   stdout="S    Wed Nov 11 07:56:31 2026 tmux -S /private/socket\n")):
            self.assertEqual(ps(42), ("Wed Nov 11 07:56:31 2026", "tmux -S /private/socket"))


    def test_invalid_build_jobs_fails_before_build(self):
        build = self.helper["cmd_build"]
        for value in ("", "0", "-1", "1.5", "abc"):
            with self.subTest(value=value), patch.dict(os.environ, {"RUI_BUILD_JOBS": value}), \
                    contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                build(types.SimpleNamespace())
            self.assertIn("RUI_BUILD_JOBS must be a positive integer", err.getvalue())

    def test_pinned_build_without_screen_records_null_and_drops_checkout_caches(self):
        build = self.helper["cmd_build"]
        calls = []
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / "source"
            source.mkdir()
            git = ["git", "-C", str(source), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
            subprocess.check_call(["git", "init", "-q", str(source)])
            subprocess.check_call(git + ["commit", "-q", "--allow-empty", "-m", "pinned"])
            sha = subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True).strip()

            def scratch(*outputs):
                (source / ".zig-cache/o").mkdir(parents=True, exist_ok=True)
                for name in outputs:
                    (source / "zig-out/bin").mkdir(parents=True, exist_ok=True)
                    (source / "zig-out/bin" / name).write_bytes(name.encode())

            def command(argv, **_kwargs):
                calls.append(argv)
                if argv[0] == "git":
                    text = "" if "status" in argv else "tree\n" if "HEAD^{tree}" in argv else sha + "\n"
                else:
                    if argv[:3] == ["zig", "build", "-Doptimize=ReleaseSafe"]:
                        scratch("rui")
                    if argv[:3] == ["zig", "build", "upgrade-fixture"]:
                        scratch("rui-upgrade-release-fixture")
                    text = "0.17.1\n" if argv[-1] == "version" else ""
                return types.SimpleNamespace(returncode=0, stdout=text)

            def leftovers():
                return [name for name in (".zig-cache", "zig-out") if (source / name).exists()]

            args = types.SimpleNamespace(sha=sha, source=str(source), repo=None, force=False, pkg_dir=None, no_screen=True)
            manifest_path = root / "cache/builds" / sha / "manifest.json"
            with patch.dict(os.environ, {"RUI_BUILD_JOBS": "2"}), patch.dict(build.__globals__, {"CACHE": root / "cache"}), patch("subprocess.run", command), \
                    contextlib.redirect_stdout(io.StringIO()):
                build(args)
                manifest = json.loads(manifest_path.read_text())
                self.assertIsNone(manifest["screen_library"])
                self.assertIsNone(manifest["screen_library_sha256"])
                self.assertEqual([c for c in calls if c[:2] == ["zig", "build"]],
                                 [["zig", "build", "-Doptimize=ReleaseSafe", "-j2", "--summary", "all"]])
                self.assertTrue(Path(manifest["binary"]).exists())
                self.assertEqual(leftovers(), [], "a fresh pinned build drops its scratch")
                self.assertTrue(source.exists())

                other = root / "other"
                subprocess.check_call(["git", "clone", "-q", str(source), str(other)])
                args.upgrade = True
                args.source = str(other)
                build(args)
                manifest = json.loads(manifest_path.read_text())
                self.assertEqual(manifest["source"], str(source))
                self.assertTrue(Path(manifest["upgrade_actor"]["binary"]).exists())
                self.assertEqual(leftovers(), [], "a cached --upgrade build drops the scratch its actor compile made")

                args.upgrade = False
                with contextlib.redirect_stderr(io.StringIO()) as quiet:
                    build(args)
                self.assertEqual(quiet.getvalue(), "")
                (source / ".zig-cache").write_bytes(b"not a directory")
                with contextlib.redirect_stderr(io.StringIO()) as noisy:
                    build(args)
                self.assertIn(f"could not remove build scratch {source / '.zig-cache'}", noisy.getvalue())
                self.assertTrue(manifest_path.exists())
                self.assertTrue(Path(manifest["binary"]).exists())

    def test_each_state_gets_a_fresh_run_and_an_upgrade_pauses_only_its_own_host(self):
        events = []
        @contextlib.contextmanager
        def context(run, state, _build):
            if state.get("upgrade"):
                self.assertEqual(events[-1], "parent paused", "the child never overlaps its parent Host")
                events.append("child entered")
            yield run, state, None
            if state.get("upgrade"):
                events.append("child retired")
        scenario = {"sizes": ["140x40"], "states": [
            {"name": "ordinary-first", "open": "overview", "steps": []},
            {"name": "upgrade-first", "upgrade": "current", "open": "overview", "steps": []},
            {"name": "upgrade-second", "upgrade": "available", "open": "overview", "steps": []},
            {"name": "ordinary-last", "open": "overview", "steps": []}]}
        calls, _records = self.run_frames_scenario(scenario, hooks={
            "frame_upgrade_run": context, "frame_pause_owned_host": lambda _run: events.append("parent paused"),
            "launch_host": lambda _run: events.append("parent restored"), "upgrade_actor": lambda _build: None,
            "require_upgrade_fixture_user": lambda: None})
        self.assertEqual(events, ["parent paused", "child entered", "child retired"] * 2)
        self.assertEqual([call[0] for call in calls if call[0] in ("new run", "open")], ["new run", "open"] * 4)

    def test_single_build_frames_read_the_pinned_commits_recipe(self):
        source = self.helper["recipe_source"]
        local = self.helper["HERE"].with_name("frames.json")
        sha = "b" * 40
        cases = (
            ("pinned sha, no scenario", sha, None, ("revision", sha)),
            ("pinned sha, explicit scenario", sha, "/explicit.json", ("file", Path("/explicit.json"))),
            ("tree build, no scenario", "tree-" + "c" * 64, None, ("file", local)),
            ("tree build, explicit scenario", "tree-" + "c" * 64, "/explicit.json", ("file", Path("/explicit.json"))),
            ("short sha", "b" * 7, None, ("file", local)),
        )
        for label, build, scenario, expected in cases:
            with self.subTest(label):
                self.assertEqual(source(build, scenario), expected)

    def run_frames_scenario(self, scenario, sizes=None, capture_ok=True, only=None, failing_state=None,
                            initial_frames=(COMPOSER,), real_steps=False, hooks=None):
        command = self.helper["cmd_frames"]
        calls = []
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / "scenario.json"
            source.write_text(json.dumps(scenario))
            run = types.SimpleNamespace(root=root, home=root / "home", store=root / "store",
                                        evidence=root / "evidence", project=root, rui=Path("/pinned/rui"),
                                        sock=root / "tmux.sock", meta={"sha": "a" * 40},
                                        env=lambda **extra: extra, own=lambda *_args, **_kw: None)
            args = types.SimpleNamespace(sha="a" * 40, scenario=str(source), only=only, sizes=sizes,
                                         out=str(root / "out"), no_png=True, keep=False, record=False)

            class Terminal:
                def __init__(self, _run, state, size):
                    self.state = state
                    self.status = None
                    self.frame = types.SimpleNamespace(columns=size[0], visible=False)
                    calls.append(("open", state["name"], size, state.get("theme", "night")))

                def wait(self, predicate, _description, *, allow_exit=False):
                    for screen in initial_frames:
                        calls.append(("initial-frame", screen, allow_exit))
                        if predicate(types.SimpleNamespace(completed=screen)):
                            return
                    raise AssertionError("initial readiness did not accept any committed frame")

                def write(self, data):
                    calls.append(("write", self.state["name"], data))

                def resize(self, size):
                    calls.append(("resize", size))

                def close(self):
                    calls.append(("close",))

            def capture(_run, _target, _out, state, size, reason):
                calls.append(("capture", size))
                return {"name": state["name"], "size": self.helper["size_name"](size), "files": {},
                        "ok": capture_ok, "status": "ok" if capture_ok else "failed", "note": "",
                        "reason": reason if capture_ok else "state left before capture: Working"}

            def steps(_run, target, _steps, **_kwargs):
                calls.append(("step-values", target.state["name"], _steps))
                calls.append(("steps",))
                if target.state["name"] == failing_state:
                    raise self.helper["FrameFailure"]("fixture state failed")
                return False

            replacements = {"Run": lambda _path: run, "cmd_new": lambda _args: (calls.append(("new run",)), print(root)),
                            "cmd_cleanup": lambda _args: None,
                            "seed_cast": lambda _run, cast, **_kw: cast and calls.append(
                                ("seed", [entry["label"] for entry in cast])),
                            "frame_wait": lambda _run, target, text, *a: calls.append(("wait", target.state["name"], text)),
                            "frame_ready": lambda target, state, **kw: calls.append(("ready", state["name"])), "FrameTerminal": Terminal,
                            "load_build": lambda _sha: {"screen_library": "/test/library"},
                            "frame_steps": self.helper["frame_steps"] if real_steps else steps, "frame_capture": capture}
            replacements.update(hooks or {})
            with patch.dict(command.__globals__, replacements), patch.dict(os.environ), \
                    patch("time.sleep", side_effect=AssertionError("frames must not sleep to settle")), \
                    contextlib.redirect_stdout(io.StringIO()):
                command(args)
            records = json.loads((root / "out/frames.json").read_text())
        return calls, records

    def test_shot_settle_tracks_commits_and_caps_continuous_repaints(self):
        terminal_type = self.helper["FrameTerminal"]
        settle = terminal_type.settle_shot
        commit = terminal_type._committed
        for offsets, expected in (([], 300_000_000),
                                  ([100_000_000, 250_000_000], 550_000_000),
                                  (list(range(100_000_000, 5_100_000_000, 100_000_000)), 5_000_000_000)):
            with self.subTest(offsets=len(offsets)), tempfile.TemporaryDirectory() as temp:
                clock = [0]
                pending = list(offsets)
                frame = types.SimpleNamespace(cursor=(0, 0), visible=True, columns=80, lines=24)
                capture = types.SimpleNamespace(frame=frame, generation=1)
                terminal = types.SimpleNamespace(capture=capture, last_commit_ns=0, status=None,
                    process=types.SimpleNamespace(output=types.SimpleNamespace(check=lambda: None)), log=Path(temp))
                class Condition:
                    def __enter__(self): return self
                    def __exit__(self, *_args): pass
                    def notify_all(self): pass
                    def wait(self, seconds):
                        end = clock[0] + round(seconds * 1_000_000_000)
                        if pending and pending[0] <= end:
                            clock[0] = pending.pop(0)
                            capture.generation += 1
                            commit(terminal, None, 0, 0)
                        else:
                            clock[0] = end
                terminal.condition = Condition()
                with patch.dict(settle.__globals__, {"now_ns": lambda: clock[0]}):
                    selected = settle(terminal)
                self.assertIs(selected, capture.frame)
                self.assertEqual(clock[0], expected)
                self.assertEqual(terminal.last_commit_ns, offsets[-1] if offsets else 0)
                if offsets:
                    events = [json.loads(line) for line in (terminal.log / "frames.jsonl").read_text().splitlines()]
                    self.assertEqual([event["generation"] for event in events], list(range(2, len(offsets) + 2)))

    def test_shot_settle_respects_exit_and_requires_a_committed_frame(self):
        settle = self.helper["FrameTerminal"].settle_shot
        condition = contextlib.nullcontext()
        terminal = types.SimpleNamespace(condition=condition, status=0, last_commit_ns=None,
            capture=types.SimpleNamespace(frame=None),
            process=types.SimpleNamespace(output=types.SimpleNamespace(check=lambda: None)))
        with self.assertRaisesRegex(self.helper["FrameFailure"], "exited"):
            settle(terminal)
        with self.assertRaisesRegex(self.helper["FrameFailure"], "no committed frame"):
            settle(terminal, allow_exit=True)

    def test_comma_sizes_at_both_levels_execute_two_sizes_and_cli_sizes_pick_among_a_states_own(self):
        scenario = {"sizes": "100x30,46x30", "states": [
            {"name": "default", "open": "overview", "steps": []},
            {"name": "pinned", "open": "overview", "steps": [], "sizes": "46x30,100x30", "theme": "day"},
        ]}
        cases = ((None, [(100, 30), (46, 30)], [(46, 30), (100, 30)]),
                 ("90x20,50x15", [(90, 20), (50, 15)], [(46, 30), (100, 30)]),
                 ("100x30,46x30", [(100, 30), (46, 30)], [(46, 30), (100, 30)]),
                 ("100x30,90x20", [(100, 30), (90, 20)], [(100, 30)]))
        for override, default, pinned in cases:
            with self.subTest(override=override):
                calls, records = self.run_frames_scenario(scenario, override)
                self.assertEqual([c[1] for c in calls if c[0] == "capture"], default + pinned)
                self.assertEqual([r["size"] for r in records], [self.helper["size_name"](size) for size in default + pinned])
                self.assertEqual([call for call in calls if call[0] == "open"],
                                 [("open", "default", default[0], "night"), ("open", "pinned", pinned[0], "day")])
                first = next(i for i, call in enumerate(calls) if call[0] == "capture")
                self.assertEqual(calls[first - 1], ("ready", "default"))
                second = next(i for i, call in enumerate(calls) if i > first and call[0] == "capture")
                self.assertEqual(calls[second - 2:second + 1], [("resize", default[1]), ("ready", "default"), ("capture", default[1])])

    def test_only_drives_the_states_a_selected_state_needs_without_capturing_them(self):
        scenario = {"sizes": ["100x30"], "states": [
            {"name": "archives", "open": "overview", "steps": []},
            {"name": "unrelated", "open": "overview", "steps": []},
            {"name": "chosen", "open": "overview", "needs": ["archives"], "steps": []},
        ]}
        calls, records = self.run_frames_scenario(scenario, only="chosen")
        self.assertEqual([call[1] for call in calls if call[0] == "open"], ["archives", "chosen"])
        self.assertEqual([r["name"] for r in records], ["chosen"])
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as result:
            self.run_frames_scenario(scenario, only="chosen", failing_state="archives")
        self.assertEqual(result.exception.code, 1, "a needed state that fails fails the run")

    def test_parallel_frames_keep_upgrades_together_and_merge_in_scenario_order(self):
        scenario = {"sizes": ["100x30"], "states": [
            {"name": "one", "open": "overview", "steps": []},
            {"name": "up-a", "upgrade": "current", "open": "overview", "steps": []},
            {"name": "two", "open": "overview", "steps": []},
            {"name": "up-b", "upgrade": "available", "open": "overview", "steps": []},
            {"name": "three", "open": "overview", "steps": []},
        ]}
        groups = []

        class Child:
            def __init__(self, argv, **_kwargs):
                group = argv[argv.index("--only") + 1].split(",")
                groups.append(group)
                shard = Path(argv[argv.index("--out") + 1])
                shard.mkdir(parents=True)
                (shard / "scenario.json").write_text("{}")
                records = [{"name": name, "size": "100x30", "files": {"txt": f"{name}@100x30.txt"}, "status": "ok",
                            "ok": True, "reason": None, "note": ""} for name in group]
                for record in records:
                    (shard / record["files"]["txt"]).write_text(record["name"])
                (shard / "frames.json").write_text(json.dumps(records))

            def wait(self):
                return 0

        scenario = self.helper["validate_scenario"](scenario)
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "out"
            args = types.SimpleNamespace(sha="a" * 40, scenario=None, sizes=None, no_png=True, record=False,
                                         keep=False, out=str(out))
            with contextlib.redirect_stdout(io.StringIO()):
                self.helper["frames_in_parallel"](args, scenario, {s["name"] for s in scenario["states"]}, 2, Child)
            self.assertEqual(groups, [["up-a", "up-b", "three"], ["one", "two"]])
            records = json.loads((out / "frames.json").read_text())
            self.assertEqual([r["name"] for r in records], ["one", "up-a", "two", "up-b", "three"])
            self.assertEqual((out / "two@100x30.txt").read_text(), "two")
            self.assertFalse(list(out.glob(".shard-*")))

        class Crashed:
            def __init__(self, argv, **_kwargs):
                Path(argv[argv.index("--out") + 1]).mkdir(parents=True)

            def wait(self):
                return 2

        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "out"
            args.out = str(out)
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit):
                self.helper["frames_in_parallel"](args, scenario, {"one", "two"}, 2, Crashed)
            records = json.loads((out / "frames.json").read_text())
            self.assertEqual([(r["name"], r["ok"]) for r in records], [("one", False), ("two", False)])
            self.assertIn("exited 2 without output", records[0]["reason"])
            self.assertFalse(list(out.glob(".shard-*")))

    def test_a_recipe_from_before_needs_runs_each_state_after_every_earlier_ordinary_state(self):
        legacy = {"sizes": ["100x30"], "states": [
            {"name": "first", "open": "Fix it", "cast": [
                {"label": "Fix it", "workspace": "code/rui", "mode": "bypass", "messages": ["hello"]}], "steps": []},
            {"name": "upgrade", "upgrade": "current", "open": "overview", "steps": []},
            {"name": "later", "open": "Fix it", "steps": [{"wait": "Fix it"}]},
        ]}
        data = self.helper["validate_scenario"](self.helper["ordered_needs"](legacy))
        self.assertEqual([state["needs"] for state in data["states"]], [[], ["first"], ["first"]])
        current = {**legacy, "states": [*legacy["states"][:2], {**legacy["states"][2], "needs": ["first"]}]}
        self.assertIs(self.helper["ordered_needs"](current), current)

    def test_a_failing_state_fails_the_run_only_when_selected(self):
        scenario = {"sizes": ["100x30"], "states": [
            {"name": "earlier", "open": "overview", "steps": []},
            {"name": "selected", "open": "overview", "steps": []},
        ]}
        calls, records = self.run_frames_scenario(scenario, only="selected", failing_state="earlier")
        self.assertEqual([r["name"] for r in records], ["selected"])
        self.assertTrue(records[0]["ok"])
        self.assertEqual(calls.count(("steps",)), 1)
        for only in (None, "earlier,selected", "earlier"):
            with self.subTest(only=only), contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit) as result:
                self.run_frames_scenario(scenario, only=only, failing_state="earlier")
            self.assertEqual(result.exception.code, 1)

    def test_frame_exit_key_allows_dead_pane_but_text_does_not(self):
        steps = self.helper["frame_steps"]
        terminal = types.SimpleNamespace(status=0, write=lambda _data: None)
        self.assertTrue(steps(None, terminal, [{"keys": [steps.__globals__["EXIT_KEY"]]}]))
        with self.assertRaises(self.helper["FrameFailure"]):
            steps(None, terminal, [{"text": "/exit"}])

    def test_a_wait_step_keeps_its_deadline_and_whether_rui_may_exit(self):
        for step, seconds, absent in (({"wait": "x"}, 20, False), ({"gone": "x", "timeout": 0.5}, 0.5, True)):
            for exiting in (False, True):
                with self.subTest(step=step, exiting=exiting):
                    waits = []
                    def wait(predicate, _description, timeout, allow_exit):
                        waits.append((predicate(types.SimpleNamespace(completed="x")), timeout, allow_exit))
                    self.helper["frame_steps"](None, types.SimpleNamespace(wait=wait, status=None), [step], exiting=exiting)
                    self.assertEqual(waits, [(not absent, seconds, exiting)])

    def test_frames_index_preserves_order_and_escapes_failure_text(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            records = [{"name": name, "size": "46x30", "files": {"txt": name + ".txt", "html": name + ".html"},
                        "status": "failed", "ok": False, "reason": "<not markup>", "note": "shot & note"}
                       for name in ("z-first", "a-second")]
            self.helper["frames_index"](out, records, False)
            page = (out / "index.html").read_text()
            self.assertLess(page.index("z-first · 46x30"), page.index("a-second · 46x30"))
            self.assertIn("&lt;not markup&gt;", page)
            self.assertIn("shot &amp; note", page)
            self.assertEqual(json.loads((out / "frames.json").read_text()), records)

    def refused(self, changes, names, state=1, **top):
        data = self.scenario()
        data.update(top)
        data["states"][state].update(changes)
        self.refused_scenario(data, names)

    def refused_scenario(self, data, names):
        with self.assertRaises(ValueError) as refusal:
            self.helper["validate_scenario"](data)
        for name in (names,) if isinstance(names, str) else names:
            self.assertIn(name, str(refusal.exception))

    def capture(self, screen, size=(100, 30), meta=(), **state):
        state = {"name": "specimen", "steps": [], **state}
        frame = screen if isinstance(screen, Frame) else committed(screen, *size)
        run = types.SimpleNamespace(meta={"sha": "a" * 40, **dict(meta)})
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            record = self.helper["frame_capture"](run, types.SimpleNamespace(frame=frame), out, state, size, None)
            self.assertEqual([(out / record["files"][kind]).read_bytes().decode() for kind in ("txt", "ansi", "html")],
                             list(self.helper["cells_render"](frame)))
            self.assertEqual((out / record["files"]["txt"]).read_text().rstrip("\n"), frame.text.rstrip("\n"))
            self.assertEqual(record["ok"], record["reason"] is None)
            self.assertEqual(record["status"], "ok" if record["ok"] else "failed")
        return record["reason"]

    def test_shipped_recipes_and_a_full_scenario_validate_and_roundtrip(self):
        load = self.helper["load_scenario"]
        for name in ("frames.json", "creator-tree.json"):
            with self.subTest(name):
                self.assertTrue(load(SCRIPT.with_name(name))["states"])
        data = self.scenario()
        data["active_capacity"] = 4
        data["states"][0].update(
            cast=[{"label": "Root", "workspace": "code/rui", "mode": "bypass", "messages": ["root"]},
                  {"label": "Child", "workspace": "code/rui", "mode": "ask", "creator": "Root", "attached": False,
                   "messages": ["child"]}],
            steps=[{"host": "suspend"}, {"host": "resume"}, {"host": "pause"}, {"wait": "x", "empty_composer": True},
                   {"wait": "x", "min_columns": 140}, {"gone": "x", "min_columns": 140},
                   {"birth": {"label": "New", "creator": "Root", "mode": "ask", "messages": ["x"]}},
                   {"select_row": "Root"},
                   {"mouse": {"at": "Root", "do": "click", "button": "middle"}},
                   {"mouse": {"at": [0, 0], "do": "wheel-up", "button": "right"}},
                   {"mouse": {"at": "Settings", "do": "click"}, "repaint": False}],
            expect_viewport={"46x30": {"expect": ["Root"]}}, expect=[], full_overview=True, absent=["Loading"],
            absent_regex=["x+"], expect_dim=[{"text": "Row", "dim": True, "min_columns": 140}],
            expect_background={"Row": "#ABCDEF"}, expect_style=[{"text": "new", "within": "/new", "bold": True}],
            comparison={"before": {"expect": ["Root"]}})
        data["states"][1]["cast"].append({"label": "Batch {n}", "count": 3, "workspace": "code/batch",
                                          "mode": "ask", "messages": ["hello"], "settle": "pending"})
        data["states"].append({"name": "later", "open": "Batch 3", "needs": ["chat"], "theme": "day", "steps": [
            {"send": {"to": "Fix it", "text": "follow up", "wait": False}}, {"sleep": 0},
            {"gone": "Working", "timeout": 0.5}]})
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "scenario.json"
            path.write_text(json.dumps(data))
            loaded = load(path)
            path.write_text(json.dumps(self.helper["scenario_snapshot"](loaded)))
            self.assertEqual(load(path), loaded)
        self.assertEqual(loaded["sizes"], [(140, 40), (46, 30)])
        self.assertEqual(loaded["states"][1]["expect"], ["Keys"])
        self.assertEqual([c["label"] for c in self.helper["cast_entries"](loaded["states"][1]["cast"])],
                         ["Fix it", "Batch 1", "Batch 2", "Batch 3"])

    def test_invalid_scenarios_are_refused_naming_the_field(self):
        cast = self.scenario()["states"][1]["cast"][0]
        step = lambda *steps: {"steps": list(steps), "expect": []}
        cases = [
            *(({field: value}, field) for field, value in (
                ("expect_dim", {}), ("expect_dim", [{"text": "Row", "dim": True, "min_columns": 0}]), ("expect_style", {}),
                ("expect_style", [{"text": "x", "bold": 1}]), ("expect_style", [{"text": "x", "foreground": "red"}]),
                ("expect_next", ["Row"]), ("expect_next", {"a\nb": "x"}), ("expect_background", ["Row"]))),
            ({"open": "missing"}, "open"), ({"open": []}, "open"), ({"theme": []}, "theme"),
            ({"first_frame": "yes"}, "first_frame"), ({"open": "overview", "first_run": 1}, "first_run"), ({"record": "true"}, "record"),
            ({"name": "../escape"}, "name"), ({"name": 1}, "name"), ({"theme": "dusk"}, "theme"), ({"name": "empty"}, "empty"), ({"expect": None}, "expect"),
            ({"expect": ""}, "expect"), ({"expect": ["valid", 42]}, "expect"), ({"expect_last": "a\nb"}, "expect_last"),
            ({"expect_next": {"label": 42}}, "expect_next"), ({"absent": "Stopping"}, "absent"),
            ({"absent": [""]}, "absent"), ({"absent": ["{session:Missing}"]}, "Missing"),
            ({"absent": [1]}, "absent"), ({"absent": ["a\0b"]}, "absent"),
            *(({"absent_regex": value}, "absent_regex") for value in ("x", ["("], [1], [""], ["a\0b"])),
            *(({"expect_regex": [bad]}, "expect_regex") for bad in ("(", "(" * 600, "a{4294967296}", "a{" + "9" * 4301 + "}")),
            *(({field: ["("]}, field) for field in ("expect_sidebar_regex", "absent_sidebar_regex")),
            *(({"expect_viewport": {"46x30": {field: ["("]}}}, ("46x30", field)) for field in ("expect_regex", "absent_regex")),
            ({"expect_dim": [{"text": "Row", "dim": 1}]}, "expect_dim"),
            ({"expect_dim": [{"text": "Row", "dim": True, "unknown": 1}]}, "expect_dim"),
            ({"expect_background": {"x": "#fff"}}, "expect_background"),
            ({"expect_background": {"a\nb": "#ffffff"}}, "expect_background"),
            ({"expect_style": [{"text": "x"}]}, "expect_style"),
            ({"expect_style": [{"text": "x", "within": "y", "bold": True}]}, "expect_style"),
            *(({"expect_dim": [{"text": text, "dim": True}]}, "expect_dim") for text in ("", "a\nb")),
            *(({"expect_style": [{"text": "x", "bold": True, **change}]}, "expect_style") for change in (
                {"unknown": 1}, {"draft": 1}, {"text": ""}, {"text": "a\nb"})),
            ({"expect_next": {"label": "a\nb"}}, "expect_next"), ({"expect_last": ""}, "expect_last"),
            ({"expect_background": {"": "#ffffff"}}, "expect_background"), ({"expect_background": {"x": 1}}, "expect_background"),
            ({"expect_viewport": {"wrong": {"expect": ["x"]}}}, "viewport"),
            (step({"unknown": "x"}), "step"), (step({"text": "x", "keys": ["Enter"]}), "step"),
            (step({"keys": ["NotAKey"]}), "key"), (step({"wait": "x", "timeout": -1}), "timeout"),
            (step({"sleep": float("nan")}), "sleep"), (step({"send": {"to": "missing", "text": "hi"}}), "send"),
            (step({"send": {"to": "Fix it", "text": "hi", "wait": "false"}}), "send"),
            (step({"send": {"to": ["Fix it"], "text": "hi"}}), "send"),
            ({**step({"host": "restart"}), "upgrade": "failure"}, "upgrade"),
            (step({"birth": {"label": "New", "creator": "Fix it", "mode": "ask", "messages": ["x"], "tools": 1}}), "birth"),
            (step({"host": "resume"}), "Host"), (step({"host": "suspend"}, {"host": "suspend"}), "Host"),
            *((step({"host": "suspend"}, {"host": action}), "Host") for action in ("pause", "start")),
            (step({"gone": "x", "empty_composer": True}), "empty_composer"), (step({"wait": "x", "empty_composer": 1}), "empty_composer"),
            (step({"wait": "x", "min_columns": 0}), "min_columns"),
            (step({"wait": "x", "min_columns": True}), "min_columns"), (step({"keys": ["Enter"], "min_columns": 140}), "min_columns"),
            (step({"mouse": "x"}), "mouse"), (step({"mouse": ["at", "do"]}), "mouse"),
            *((step({"mouse": {"at": at, "do": "click"}}), "mouse") for at in ("", [0], [0, 0, 0], [0.5, 0])),
            (step({"mouse": {"at": "x"}}), "mouse"),
            (step({"mouse": {"at": "x", "do": "drag"}}), "mouse"), (step({"mouse": {"at": "a\nb", "do": "click"}}), "mouse"),
            (step({"mouse": {"at": [-1, 0], "do": "click"}}), "mouse"),
            (step({"mouse": {"at": "x", "do": "click", "button": "four"}}), "mouse"),
            (step({"mouse": {"at": "x", "do": "click", "extra": 1}}), "mouse"),
            (step({"mouse": {"at": "x", "do": "click"}, "repaint": 1}), "repaint"),
            (step({"keys": ["Enter"], "repaint": False}), "repaint"),
            *(({"cast": [{**cast, **change}]}, message) for change, message in (
                ({"workspace": "../outside"}, "workspace"), ({"workspace": "/outside"}, "workspace"),
                ({"mode": "unsafe"}, "mode"), ({"messages": []}, "messages"), ({"label": "Fix it {n}", "count": True}, "count"),
                ({"image": "/etc/x.png"}, "image"), ({"image": "a/../../x.png"}, "image"),
                ({"label": "overview"}, "overview"), ({"creator": "Missing"}, "creator"), ({"sender": "missing"}, "sender"),
                ({"sender": []}, "sender"))),
            ({"cast": [cast, cast]}, "label"),
        ]
        for changes, message in cases:
            with self.subTest(changes=changes):
                self.refused(changes, message)
        self.refused({"open": "Fix it"}, "Fix it", state=0)
        self.refused_scenario({**self.scenario(), "states": []}, "states")
        for capacity in (0, 17, True):
            self.refused({}, "active_capacity", active_capacity=capacity)
        both = {"label": "Both", "workspace": "code/rui", "mode": "ask", "messages": ["x"], "creator": "Fix it", "sender": "Fix it"}
        self.refused({"cast": [cast, both]}, ("creator", "sender"))
        for override in ({"expect": 17}, {"expect_dim": [{"text": "x", "dim": "yes"}]}):
            with self.subTest(before=override):
                self.refused({"comparison": {"before": override}}, "expect")
        for needs in (["empty"], ["chat"], ["missing"], "empty"):
            with self.subTest(needs=needs):
                self.refused({"needs": needs}, "needs", state=0)

    def test_a_state_sees_only_its_own_and_its_needed_states_chats(self):
        data = self.scenario()
        data["states"].append({"name": "later", "open": "Fix it", "steps": []})
        self.refused_scenario(data, ("later", "Fix it"))
        data["states"][-1].update(open="overview", steps=[{"wait": "Fix it"}])
        self.refused_scenario(data, ("later", "Fix it"))
        data["states"].insert(2, {"name": "between", "open": "overview", "needs": ["chat"], "steps": []})
        data["states"][-1]["needs"] = ["between"]
        self.helper["validate_scenario"](data)

    def test_expectation_is_the_last_wait_unless_an_action_follows_it(self):
        expectations = self.helper["frame_expectations"]
        waits = [{"wait": "Earlier"}, {"wait": "Before"}]
        for suffix, expected in (([], ["Before"]), ([{"sleep": 0.1}], ["Before"]), ([{"gone": "Loading"}], ["Before"]),
                                 ([{"keys": ["PgDn"]}, {"wait": "After"}], ["After"])):
            with self.subTest(suffix=suffix):
                self.assertEqual(expectations({"name": "chat", "steps": waits + suffix}), expected)
        for action in ({"mouse": {"at": "x", "do": "move"}}, {"keys": ["PgDn"]}, {"text": "draft"},
                       {"send": {"to": "Fix it", "text": "new"}}, {"host": "pause"}):
            with self.subTest(action=action):
                self.refused({"steps": [{"wait": "Before"}, action]}, ("chat", "expect"))
                for explicit in ("After", []):
                    self.assertEqual(expectations({"name": "chat", "steps": [*waits, action], "expect": explicit}),
                                     [explicit] if explicit else [])

    def test_capture_passes_or_names_what_is_wrong_with_the_screen(self):
        raw_row = r"^ *○ [0123456789abcdefghjkmnpqrstvwxyz]{6} +(?:now|[0-9]+[mhd]) *(?:│.*)?$"
        unicode = {"absent_regex": [raw_row]}
        split = "Chats  Archived".ljust(40) + "│ chat\n Root\nSettings"
        full = {"full_overview": True, "expect": ["Root"]}
        narrow = {"expect": ["Wide"], "expect_viewport": {"46x30": {"expect": ["Narrow"]}}}
        cases = [
            ("▪ Stopped", {"steps": [{"wait": "▪ Stopped"}], "absent": ["Stopping"]}, None),
            ("▪ Stopped  Stopping…", {"absent": ["Stopping"]}, "Stopping"),
            ("Archived tz05sr", {"absent": ["{session:Audit}"]}, "tz05sr"),
            ("Finished", {"steps": [{"wait": "Working"}]}, "Working"),
            ("Finished", {"steps": [{"wait": "Working"}], "expect": []}, None),
            ("Working", {"expect": ["Working", "Docs"]}, "Docs"),
            (WRAPPED_URL, {"expect": [DEVICE_URL]}, None),
            (WRAPPED_URL.replace("ex/device", "xe/device"), {"expect": [DEVICE_URL]}, DEVICE_URL),
            ("Type a task", {"expect": ["What shall we work on?"]}, None),
            ("Close", {"expect": ["[ Close ]"]}, None),
            ("[ Close ]", {"absent": ["Close"]}, "Close"),
            ("No unarchived Sessions.", {"absent": ["No chats yet."]}, "No chats yet."),
            (" ○ New chat  now │ chat", unicode, None),
            (" ○ Existing 9xt4vy  2m", unicode, None),
            *((f" ○ 9xt4vy  now {divider} chat", {"absent_regex": [raw_row.replace("│", written)]}, "9xt4vy")
              for divider in DIVIDER_GLYPHS for written in DIVIDER_GLYPHS if written != "|"),
            ("a\nlast", {"expect_last": "last"}, None),
            ("last\nb", {"expect_last": "last"}, "last"),
            ("▪ Job\n   Stopped", {"expect_next": {"▪ Job": "Stopped"}}, None),
            ("▪ Job\n   Old\n   Stopped", {"expect_next": {"▪ Job": "Stopped"}}, "Stopped"),
            ("Other", {"expect_next": {"▪ Job": "Stopped"}}, "Stopped"),
            ("Context 18 of 9", {"expect_regex": ["Context +[0-9]"]}, None),
            ("Context unknown", {"expect_regex": ["Context +[0-9]"]}, "Context"),
            ("Chats  Archived".ljust(41) + " \n Root\nSettings", full, None),
            (split, full, "overview"),
            (split.replace("│", "|"), full, "overview"),
            (split, {**full, "final_full_overview": False}, None),
        ]
        for screen, state, reason in cases:
            with self.subTest(screen=screen, state=state):
                size = (140, 40) if "full_overview" in state else (100, 30)
                actual = self.capture(screen, size, {"sessions": {"Audit": "tz05sr"}}, **state)
                self.assertTrue(actual is None if reason is None else reason in (actual or ""), actual)
        for size, screen, ok in (((46, 30), "Narrow", True), ((46, 30), "Wide", False), ((140, 40), "Wide", True)):
            with self.subTest(viewport=size, screen=screen):
                self.assertEqual(self.capture(screen, size, **narrow) is None, ok)

    def test_capture_checks_cell_colours_and_dimness_not_text_alone(self):
        marker = "What shall we work on?"
        state = {"expect": [marker], "expect_background": {marker: "#e6ddc8"}}
        for bad in (None, 0, len(marker) - 1):
            with self.subTest(wrong_cell=bad):
                row = tuple(Cell(char, None, False, bg="f3eee2" if index == bad else "e6ddc8")
                            for index, char in enumerate(marker))
                reason = self.capture(committed(marker)._replace(cells=(row,)), **state)
                self.assertEqual(reason is None, bad is None, reason)
        self.assertIsNotNone(self.capture("Row", expect_background={"missing": "#e6ddc8"}))
        for want in (False, True):
            for drawn in (False, True):
                with self.subTest(want=want, drawn=drawn):
                    frame = committed("Row")
                    frame = frame._replace(cells=(tuple(c._replace(faint=drawn) for c in frame.cells[0]),))
                    reason = self.capture(frame, expect_dim=[{"text": "Row", "dim": want}])
                    self.assertEqual(reason is None, want == drawn, reason)
        for faint, ok in (((2, 3, 4), True), ((2, 3), False), ((3, 4), False)):
            with self.subTest(faint=faint):
                cells = tuple(Cell(char, None, False, faint=index in faint) for index, char in enumerate("a Row and more"))
                reason = self.capture(committed("a Row and more")._replace(cells=(cells,)), expect_dim=[{"text": "Row", "dim": True}])
                self.assertEqual(reason is None, ok, reason)
        older = committed("Type a task")
        self.assertIsNone(self.capture(older, expect_dim=[{"text": marker, "dim": False}]))
        self.assertIsNone(self.capture(older, expect_background={marker: "#" + older.background}))
        dim = {"text": "Row", "dim": True}
        self.assertIsNotNone(self.capture("Missing", expect_dim=[dim]))
        self.assertIsNone(self.capture("Missing", (46, 30), expect_dim=[{**dim, "min_columns": 140}]))

    def test_style_expectations_check_only_the_span_inside_its_row(self):
        failure = self.helper["frame_style_failure"]
        ink, body = "1f2d6b", "2f2b25"
        for bad in (None, 3, 4):
            with self.subTest(bad=bad):
                row = tuple(Cell(char, None, index == 5 or index == 4 and bad != 4,
                                 fg_rgb=ink if index >= 3 and not (bad == 3 and index == 3) else body)
                            for index, char in enumerate(" › /new"))
                frame = Frame(46, 30, Cursor(0, 0), False, (row,), "f3eee2", body, body)
                state = {"expect_style": [{"text": "/new", "within": "› /new", "foreground": "#" + ink},
                                          {"text": "ne", "within": "› /new", "bold": True}]}
                self.assertEqual(failure(state, frame) is None, bad is None, failure(state, frame))
        self.assertIsNotNone(failure({"expect_style": [{"text": "gone", "bold": True}]}, committed("Row")))
        row = tuple(Cell(char, None, index > 6) for index, char in enumerate(" /new › /new"))
        twice = committed("")._replace(cells=(row,))
        self.assertIsNone(failure({"expect_style": [{"text": "/new", "within": "› /new", "bold": True}]}, twice))
        self.assertIsNotNone(failure({"expect_style": [{"text": "/new", "bold": True}]}, twice))
        listed = tuple(Cell(char, None, False, fg_rgb=body) for char in "  /new            start a new chat")
        typed = tuple(Cell(char, None, False, fg_rgb=ink) for char in "/new")
        draft = {"expect_style": [{"text": "/new", "draft": True, "foreground": "#" + ink}]}
        for cursor, ok in ((Cursor(4, 1), True), (Cursor(4, 0), False),
                               (Cursor(0, 2), False)):
            with self.subTest(cursor=cursor):
                actual = failure(draft, Frame(46, 30, cursor, True, (listed, typed, ()), "f3eee2", body, body))
                self.assertEqual(actual is None, ok, actual)

    def test_readiness_waits_skip_first_frames_and_reject_unmet_expectations(self):
        ready = self.helper["frame_ready"]
        state = {"name": "s", "steps": [], "expect": ["Stopped"], "absent": ["Stopping"]}
        overview = "Chats  Archived".ljust(40)
        cases = [({}, ("Working", "Stopped Stopping…", "Stopped"), [False, False, True]),
                 ({"absent_regex": [r"^ *○ [a-z0-9]{6} +now"]}, ("Stopped\n ○ 9xt4vy  now", "Stopped\n ○ New chat  now"),
                  [False, True]),
                 ({"expect_viewport": {"140x20": {"expect": ["Wide"]}}}, ("Stopped", "Wide"), [False, True]),
                 ({"full_overview": True, "final_full_overview": False}, ("Stopping…", "Stopped"), [False, True]),
                 ({"expect": [DEVICE_URL]}, (WRAPPED_URL.replace("ex/device", "xe/device"), WRAPPED_URL), [False, True]),
                 ({"full_overview": True}, (overview + "│ Stopped\n Root\nSettings", overview + "  \n Stopped\nSettings"),
                  [False, True])]
        for extra, screens, answers in cases:
            with self.subTest(extra=extra):
                seen = []
                frames = [committed(screen, columns=140) for screen in screens]
                ready(types.SimpleNamespace(wait=lambda predicate, *_a, **_k: seen.extend(
                    predicate(types.SimpleNamespace(completed=frame.text, frame=frame)) for frame in frames),
                    frame=frames[0]), {**state, **extra})
                self.assertEqual(seen, answers)
        ready(types.SimpleNamespace(wait=lambda *_a, **_k: self.fail("polled past the first frame")),
              {**state, "first_frame": True})

    def test_a_first_frame_capture_still_checks_its_screen(self):
        for screen, ok in (("Stopped Stopping…", False), ("Working", False), ("Stopped", True)):
            with self.subTest(screen=screen):
                reason = self.capture(screen, first_frame=True, expect=["Stopped"], absent=["Stopping"])
                self.assertEqual(reason is None, ok)

    def initially_ready(self, screen, first_wait=None):
        seen = []
        self.helper["frame_initial_ready"](types.SimpleNamespace(wait=lambda predicate, *_a, **_k:
            seen.append(bool(predicate(types.SimpleNamespace(completed=screen))))), first_wait)
        return seen[0]

    def test_initial_readiness_needs_a_loaded_list_composer_or_whole_sign_in_page(self):
        listed = "     Chats  Archived\n   Settings"
        modal = ("  Welcome to Rui\n    ChatGPT         Use your subscription\n"
                 "    API key         OpenAI or a custom Responses API\n\n    Close\n")
        split_keys = modal.replace("API key         OpenAI or a custom Responses API",
                                   "OpenAI API key      Use a key\n    Custom connection   Set a base URL")
        cases = [(listed, True), (listed.replace("Chats  Archived", "Sessions  Archived"), True),
                 (COMPOSER, True), (LEGACY_COMPOSER, True), (modal, True), (split_keys, True),
                 ("".join(f"  ▕  {row:<60}▏\n" for row in modal.splitlines()), True),
                 (modal.replace("Welcome to Rui", "Sign in to Rui").replace("Close", "[ Close ]"), True),
                 (listed.replace("Settings", ""), False), (listed.replace("Chats  Archived", ""), False),
                 (" › What shall we work on?", False), (modal + "Opening…", False), (COMPOSER + "\nOpening…", False),
                 *((modal.replace(label, ""), False) for label in ("Welcome to Rui", "ChatGPT", "API key", "Close")),
                 *((split_keys.replace(label, ""), False) for label in ("OpenAI API key", "Custom connection"))]
        for screen, ready in cases:
            with self.subTest(screen=screen):
                self.assertEqual(self.initially_ready(screen), ready)
        self.assertFalse(self.initially_ready(listed, "Ready"))
        self.assertTrue(self.initially_ready(listed + " Ready", "Ready"))
        self.assertTrue(self.initially_ready(listed + " + New Session", "+ New chat"))

    def test_fixture_summary_reads_current_and_historical_bash_sections(self):
        for label in ("stdout:", "stdout tail:"):
            with self.subTest(label=label):
                result = {"output": f"Bash succeeded. Exit code: 0.\n{label}\nprinted\nstdout:\nstdout tail:\n"}
                before = result.copy()
                self.assertEqual(self.helper["fixture_bash_stdout"](result), "printed\nstdout:\nstdout tail:")
                self.assertEqual(result, before)
        self.assertEqual(self.helper["fixture_bash_stdout"]({}), "")
        summary = self.helper["fixture_summary"]
        for text in ("hello", "long tool output", "huge tool output", "relay to abc123"):
            self.assertIn("Fixture", summary(text, 4, 3))
        self.assertNotIn("Fixture", summary("hello", 4, 3, "realistic"))
        answer = self.helper["fixture_answer"]
        self.assertIn("hello", answer("hello", 2))
        self.assertNotIn("Fixture", answer("hello", 2, "realistic"))

    def test_steps_start_only_after_the_opening_screen_is_ready(self):
        stopped = "The Host stopped."
        for screens, first_wait, may_exit in ((["Overview", COMPOSER + "\nOpening…", COMPOSER], None, False),
                                              ([COMPOSER, COMPOSER + "\nReady Opening…", COMPOSER + "\nReady"], "Ready", False),
                                              ([COMPOSER, COMPOSER + "\n" + stopped], stopped, True)):
            with self.subTest(first_wait=first_wait):
                calls, records = self.run_frames_scenario(
                    {"sizes": ["100x30"], "states": [{"name": "initial", "open": "overview",
                                                      "steps": [{"wait": first_wait}] if first_wait else []}]},
                    initial_frames=screens)
                own_steps = [{"wait": first_wait}] if first_wait else []
                started = calls[:calls.index(("step-values", "initial", own_steps))]
                self.assertEqual([call[1:] for call in started if call[0] == "initial-frame"],
                                 [(screen, may_exit) for screen in screens])
                self.assertTrue(records[0]["ok"])

    def test_the_fake_clipboard_offers_the_same_png_every_time(self):
        with tempfile.TemporaryDirectory() as directory:
            run = types.SimpleNamespace(scratch=Path(directory), env=lambda: {"PATH": os.environ["PATH"]})
            pasted = []
            for name in ("first", "second"):
                env = self.helper["fake_clipboard_image"](run, name)
                self.assertIn("WAYLAND_DISPLAY", env)
                def paste(*args, env=env):
                    result = subprocess.run(["wl-paste", *args], env=env, capture_output=True)
                    return result.returncode, result.stdout
                self.assertEqual(paste("--list-types"), (0, b"image/png\n"))
                self.assertNotEqual(paste("--no-newline", "--type", "text/plain")[0], 0)
                code, picture = paste("--no-newline", "--type", "image/png")
                self.assertEqual(code, 0)
                pasted.append(picture)
        self.assertEqual(*pasted)
        self.assertEqual(pasted[0][:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(pasted[0][12:16], b"IHDR")
        self.assertTrue(all(struct.unpack(">II", pasted[0][16:24])))

    def test_a_recording_needs_its_gif_but_not_its_mp4(self):
        encode = self.helper["encode_recording"]
        for failing, outcome in ((None, "movie.mp4"), (".mp4", None), (".gif", "error")):
            with self.subTest(failing=failing), tempfile.TemporaryDirectory() as directory:
                gif = Path(directory) / "movie.gif"
                gif.with_name("frames.concat").write_text("frames")
                ffmpeg = Path(directory) / "ffmpeg"
                ffmpeg.write_text('#!/bin/sh\nfor out; do [ "$before" != -i ] || seen=$seen$(cat "$out") || exit 1; before=$out; done\n'
                                  'case "$seen" in frames*) ;; *) echo "no frames" >&2; exit 1;; esac\n'
                                  f'case "$out" in *{failing or "nothing"}) echo broken >&2; exit 1;; esac\n: > "$out"\n')
                ffmpeg.chmod(0o700)
                with patch.dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}"), contextlib.redirect_stderr(io.StringIO()):
                    if outcome == "error":
                        with self.assertRaisesRegex(self.helper["FrameFailure"], "broken"):
                            encode(gif.with_name("frames.concat"), gif)
                    else:
                        self.assertEqual(encode(gif.with_name("frames.concat"), gif), outcome and gif.with_name(outcome))

    def test_a_bash_tool_is_running_only_while_its_work_counts_one(self):
        running = self.helper["frame_bash_running"]
        for state, expected in (({"kind": "bash", "running": "1"}, True), ({"kind": "bash", "running": "0"}, False),
                                ({"kind": "bash"}, False), ({"kind": "model", "running": "1"}, False), ({}, False)):
            with self.subTest(state=state):
                self.assertEqual(running({"work": {"state": state}}), expected)
        self.assertFalse(running({}))

    def wait_outcome(self, frame, text, **kwargs):
        seen = []
        self.helper["frame_wait"](None, types.SimpleNamespace(wait=lambda predicate, *_a:
            seen.append(predicate(types.SimpleNamespace(completed=frame.text, frame=frame)))), text, **kwargs)
        return seen[0]

    def test_empty_composer_wait_rejects_a_draft_in_every_layout(self):
        from terminal_screen import DIVIDER_GLYPHS, RULE_GLYPHS
        for rule, divider in zip(RULE_GLYPHS, DIVIDER_GLYPHS):
            for split in (False, True):
                prefix = "sidebar".ljust(40) + divider + " " if split else ""
                for draft in ("", "retained | draft"):
                    with self.subTest(rule=rule, split=split, draft=draft):
                        text = "\n".join(prefix + line for line in ["witness", *drawn_composer([draft], rule=rule)])
                        frame = committed(text)._replace(cursor=Cursor(len(prefix) + len(draft), 2), visible=True)
                        self.assertEqual(self.wait_outcome(frame, "witness", empty_composer=True), not draft)
        sent = committed("witness\n" + "\n".join(drawn_composer([""])))._replace(cursor=Cursor(0, 2))
        self.assertFalse(self.wait_outcome(sent._replace(visible=False), "witness", empty_composer=True))
        self.assertTrue(self.wait_outcome(committed("Type a task"), "What shall we work on?"))
        self.assertFalse(self.wait_outcome(committed("Type a task"), "What shall we work on?", absent=True))

    def test_every_named_key_sends_what_a_terminal_sends_for_it(self):
        cursor, page = dict(Up="A", Down="B", Right="C", Left="D", End="F", Home="H"), dict(PgUp=5, PgDn=6)
        plain = {"Enter": b"\r", "Esc": b"\x1b", "Tab": b"\t", "BTab": b"\x1b[Z", "BSpace": b"\x7f",
                 "SGRWheelUp": b"\x1b[<64;10;10M", "SGRWheelDown": b"\x1b[<65;10;10M"}
        def sent(key):
            modifier, _, name = key.rpartition("-")
            code = {"": 1, "S": 2, "M": 3}.get(modifier)
            if key in plain:
                return plain[key]
            if name in cursor:
                return f"\x1b[{'' if code == 1 else f'1;{code}'}{cursor[name]}".encode()
            if name in page:
                return f"\x1b[{page[name]}{'' if code == 1 else f';{code}'}~".encode()
            self.assertEqual(modifier, "C", key)
            return bytes([ord(name) - ord("a") + 1])
        for key in self.helper["KEYS"]:
            with self.subTest(key=key), WITHOUT_SLEEPING:
                written = bytearray()
                self.helper["frame_steps"](None, types.SimpleNamespace(status=None, write=written.extend), [{"keys": [key]}])
                self.assertEqual(bytes(written), sent(key))

    def test_select_row_walks_a_full_overview_and_refuses_a_scrolled_one(self):
        steps, keys = self.helper["frame_steps"], self.helper["KEYS"]
        def painted(selected, bold=False):
            rows = ["   Chats  Archived", " Root"]
            def cell(data, row):
                return types.SimpleNamespace(data=data, bold=row == 1 and bold, reverse=False, underline=0,
                                             bg=(1, 2, 3) if row == 1 and selected else None)
            cells = [[cell(data, row) for data in text] for row, text in enumerate(rows)]
            return types.SimpleNamespace(completed="\n".join(rows), completed_cells=cells,
                                         style=lambda _text: cells[1][1])
        for bold in (False, True):
            self.assertFalse(self.helper["overview_selected"](painted(False, bold), "Root"))
        written = bytearray()
        terminal = types.SimpleNamespace(status=None, write=written.extend,
                                         wait=lambda predicate, *_a, **_k: self.assertTrue(predicate(painted(True))))
        for head in ("Chats  Archived".ljust(41), "Chats  Archived\n"):
            terminal.frame = committed(head + "\n Root\nSettings", columns=140)
            written.clear()
            steps(None, terminal, [{"select_row": "Root"}])
            self.assertEqual(bytes(written), keys["Home"] + keys["S-Down"] * 2)
        terminal.frame = committed("Chats  Archived\n↑ 1 needs you\n Root\nSettings", columns=140)
        with self.assertRaisesRegex(self.helper["FrameFailure"], "Root"):
            steps(None, terminal, [{"select_row": "Root"}])

    def test_narrow_screens_skip_only_the_waits_marked_for_wide_ones(self):
        steps = [{"wait": "Sidebar", "min_columns": 140}, {"gone": "Old", "min_columns": 140}, {"wait": "Input"}]
        for columns in (46, 140):
            with self.subTest(columns=columns), patch.dict(self.helper["frame_steps"].__globals__) as owner:
                waited = []
                owner["frame_wait"] = lambda _run, _terminal, text, gone, *_a: waited.append((text, gone))
                terminal = types.SimpleNamespace(frame=committed("Input", columns=columns), status=None)
                with contextlib.redirect_stderr(io.StringIO()) as log:
                    self.helper["frame_steps"](None, terminal, steps)
                expected = [("Sidebar", False), ("Old", True), ("Input", False)]
                self.assertEqual(waited, expected[2:] if columns < 140 else expected)
                self.assertEqual("Sidebar" in log.getvalue(), columns < 140)

    def test_frames_refuses_unusable_input_before_allocating_a_run(self):
        command = self.helper["cmd_frames"]
        recording, unexpected = self.scenario(), self.scenario()
        recording["states"][0]["record"] = True
        unexpected["states"][1]["steps"] = [{"wait": "Before"}, {"keys": ["PgDn"]}]
        cases = [
            (self.scenario(), {"only": "bad"}, "/lib", ("bad", "empty", "chat")),
            (unexpected, {}, "/lib", ("expect",)),
            (self.scenario(), {}, None, ("screen library",)),
            (recording, {}, "/lib", ("ffmpeg",)),
            (self.scenario(), {"record": True}, "/lib", ("ffmpeg",)),
        ]
        for data, options, library, named in cases:
            with self.subTest(named=named, options=options), tempfile.TemporaryDirectory() as temp:
                path = Path(temp) / "scenario.json"
                path.write_text(json.dumps(data))
                args = types.SimpleNamespace(**{"sha": "a" * 40, "scenario": path, "sizes": None, "only": "empty",
                                                "no_png": False, "record": False, **options})
                allocate = unittest.mock.Mock()
                with patch.dict(command.__globals__, {"load_build": lambda _sha: {"screen_library": library},
                                                      "cmd_new": allocate}), \
                        patch("shutil.which", return_value=None), patch("subprocess.run") as render, \
                        contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as refused:
                    command(args)
                self.assertEqual(refused.exception.code, 2)
                allocate.assert_not_called()
                render.assert_not_called()
                for word in named:
                    self.assertRegex(err.getvalue(), rf"\b{word}\b")

    def test_screen_dependent_commands_refuse_a_build_without_a_screen_library(self):
        for name, args in (("cmd_term", types.SimpleNamespace(run="unused", no_tap=False)),
                           ("cmd_wait", types.SimpleNamespace(run="unused"))):
            command = self.helper[name]
            with self.subTest(command=name), patch.dict(command.__globals__, {
                    "Run": lambda _path: types.SimpleNamespace(meta={"sha": "a" * 40}),
                    "load_build": lambda _sha: {"screen_library": None}}), \
                    contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as refused:
                command(args)
            self.assertEqual(refused.exception.code, 2)
            self.assertIn("screen library", err.getvalue())

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_a_terminal_collection_failure_fails_the_state(self):
        for phase in ("before-capture", "after-capture", "final-commit"):
            with self.subTest(phase=phase):
                self.assert_collector_failure_marks_state(phase)


class EvidencePublicationTest(unittest.TestCase):
    def setUp(self):
        self.helper = runpy.run_path(str(SCRIPT))
        self.head, self.base = "a" * 40, "b" * 40

    def capture(self, out, name="overview", size="140x40", cells="same", sha=None):
        stem = f"{name}@{size}"
        out.mkdir(parents=True, exist_ok=True)
        files = {ext: stem + "." + ext for ext in ("png", "gif")}
        for ext, file in files.items():
            (out / file).write_bytes((cells + ext).encode())
        return dict(name=name, size=size, files=files, ok=True, status="ok", reason=None,
                    sha=sha or self.head, cells_sha256=cells, note="")

    def comparison(self, out):
        before = [self.capture(out / "before", name="same", sha=self.base),
                  self.capture(out / "before", name="changed", cells="old", sha=self.base)]
        after = [self.capture(out / "after", name="same"),
                 self.capture(out / "after", name="changed", cells="new")]
        for side, rows in (("before", before), ("after", after)):
            (out / side / "frames.json").write_text(json.dumps(rows))
        return self.helper["paired_frames"](out, self.head, self.base)

    def test_pairs_order_cell_identity_and_shared_renderer_provenance(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            result = self.comparison(out)
            self.assertEqual([(r["name"], r["same"]) for r in result["pairs"]], [("changed", False), ("same", True)])
            self.assertEqual(result, json.loads((out / "pairs.json").read_text()))
            page = (out / "index.html").read_text()
            self.assertLess(page.index("changed ·"), page.index("same ·"))
            self.assertIn("same · 140x40 — same", page)
            self.assertIn('src="before/changed@140x40.gif"', page)
            self.assertIn('src="after/changed@140x40.gif"', page)
            with self.assertRaisesRegex(ValueError, "different states"):
                (out / "before/frames.json").write_text("[]")
                self.helper["paired_frames"](out, self.head, self.base)

    def test_committed_cell_hash_detects_style_and_text_but_ignores_cursor(self):
        capture = self.helper["frame_capture"]
        run = types.SimpleNamespace(meta={"sha": self.head})
        state = dict(name="test", expect=[])
        frame = committed("same text")
        changed = frame._replace(cells=tuple(tuple(c._replace(bold=True) for c in row) for row in frame.cells))
        with tempfile.TemporaryDirectory() as directory:
            hashes = [capture(run, types.SimpleNamespace(frame=f), Path(directory), state, (100, 20), None)["cells_sha256"]
                      for f in (frame, frame._replace(cursor=Cursor(0, 0)), changed, committed("different"))]
        self.assertEqual(hashes[0], hashes[1])
        self.assertEqual(len(set(hashes)), 3)

    def test_manifest_selection_changed_default_all_states_gifs_and_failures(self):
        select = self.helper["publication_frames"]
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            data = self.comparison(out)
            head, base, rows, files = select(out)
            self.assertEqual((head, base), (self.head, self.base))
            self.assertEqual([r["name"] for r in rows], ["changed"])
            self.assertEqual(set(files), {f"{side}/changed@140x40.{ext}" for side in ("before", "after") for ext in ("png", "gif")})
            self.assertEqual(len(select(out, include_same=True)[2]), 2)
            self.assertEqual([r["name"] for r in select(out, "same", True)[2]], ["same"])
            with self.assertRaisesRegex(ValueError, "no changed captures"):
                select(out, "same")
            with self.assertRaisesRegex(ValueError, "unknown states"):
                select(out, "absent")
            data["pairs"][0]["before"].update(ok=False, reason="did not load")
            (out / "pairs.json").write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, "failed capture.*did not load"):
                select(out)

    def test_missing_build_names_head_or_base_before_allocating_either_run(self):
        command = self.helper["cmd_frames"]
        scope = command.__globals__
        for missing in (self.head, self.base):
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as directory:
                cache = Path(directory)
                if missing == self.base:
                    manifest = cache / "builds" / self.head / "manifest.json"
                    manifest.parent.mkdir(parents=True)
                    manifest.write_text("{}")
                stderr = io.StringIO()
                args = types.SimpleNamespace(sha=self.head, before=self.base, out=str(cache / "out"))
                with (patch.dict(scope, CACHE=cache, require_screen=lambda _: None,
                                 run_frames=lambda args: self.fail("allocated a run before checking builds")),
                      patch("subprocess.check_output", side_effect=[self.head, self.base]),
                      contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit)):
                    command(args)
                self.assertIn(f"no build for {missing}", stderr.getvalue())
                self.assertIn(f"verify-rui build {missing}", stderr.getvalue())
                self.assertFalse((cache / "out").exists())



    def test_native_publish_remote_spellings_and_invalid_capture_paths(self):
        for url in ("https://github.com/owner/repo", "https://github.com/owner/repo.git",
                    "git@github.com:owner/repo.git", "ssh://git@github.com/owner/repo.git"):
            self.assertEqual(self.helper["github_repository"](url), "owner/repo")
        with self.assertRaisesRegex(ValueError, "GitHub"):
            self.helper["github_repository"]("https://example.test/owner/repo")
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            record = self.capture(out)
            for name in ("../outside.png", str(out / "overview@140x40.png")):
                record["files"]["png"] = name
                (out / "frames.json").write_text(json.dumps([record]))
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, "invalid capture file"):
                    self.helper["publication_frames"](out)

    def publish_fixture(self, root, head=None, retry=False):
        remote = root / "origin.git"
        subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
        fake = root / "bin"
        fake.mkdir()
        log = root / "gh.log"
        gh = fake / "gh"
        gh.write_text("#!" + sys.executable + "\n" + """import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with open(os.environ['PUBLISH_LOG'], 'a') as f: f.write(json.dumps(args) + '\\n')
method = args[args.index('--method') + 1] if '--method' in args else 'GET'
endpoint = [arg.removeprefix('repos/DivyanshGolyan/rui/') for arg in args if arg.startswith('repos/')]
if (args[0], method, endpoint) == ('api', 'GET', ['pulls/1549']):
    print(json.dumps({'state': os.environ.get('PUBLISH_STATE', 'open'), 'head': {'sha': os.environ['PUBLISH_HEAD']}}))
elif (args[0], method, endpoint) != ('api', 'POST', ['actions/workflows/screens-comment.yml/dispatches']):
    raise AssertionError(args)
""")
        gh.chmod(0o755)
        env = {**os.environ, "PATH": str(fake) + os.pathsep + os.environ["PATH"],
               "PUBLISH_LOG": str(log), "PUBLISH_HEAD": head or self.head,
               "RUI_SCREENS_REMOTE": str(remote), "GIT_ALLOW_PROTOCOL": "file",
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
               "GIT_CONFIG_COUNT": "0"}
        if retry:
            real_git = shutil.which("git")
            wrapper = fake / "git"
            wrapper.write_text("#!" + sys.executable + "\n" + """import os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
marker = Path(os.environ['PUBLISH_MARKER'])
if args and args[0] == 'push' and not marker.exists():
    marker.touch()
    subprocess.run([os.environ['REAL_GIT'], 'init', '-q', os.environ['RACE_REPO']], check=True)
    def git(*args):
        subprocess.run([os.environ['REAL_GIT'], '-C', os.environ['RACE_REPO'], *args], check=True, capture_output=True)
    git('config', 'user.name', 'Race')
    git('config', 'user.email', 'race@example.com')
    Path(os.environ['RACE_REPO'], 'other').write_text('concurrent')
    git('add', 'other')
    git('commit', '-qm', 'concurrent')
    git('push', os.environ['PUBLISH_REMOTE'], 'HEAD:refs/heads/pr-screens')
os.execv(os.environ['REAL_GIT'], [os.environ['REAL_GIT'], *args])
""")
            wrapper.chmod(0o755)
            env.update(REAL_GIT=real_git, PUBLISH_MARKER=str(root / "raced"),
                       RACE_REPO=str(root / "race"), PUBLISH_REMOTE=str(remote))
        return remote, log, env

    def publish_run(self, out, env, *args, script=SCRIPT):
        return subprocess.run([sys.executable, str(script), "publish", str(out), "--pr", "1549", "--repo", "DivyanshGolyan/rui", *args],
                              env=env, text=True, capture_output=True)

    def dispatches(self, log):
        calls = [json.loads(line) for line in log.read_text().splitlines()]
        found = [dict(value.split("=", 1) for flag, value in zip(call, call[1:]) if flag == "-f")
                 for call in calls if any(arg.endswith("/dispatches") for arg in call)]
        for fields in found:
            self.assertEqual({name: fields[name] for name in ("ref", "inputs[pr]", "inputs[head]")},
                             {"ref": "main", "inputs[pr]": "1549", "inputs[head]": self.head})
            self.assertRegex(fields["inputs[gen]"], r"^[0-9]{1,20}$")
        return [fields["inputs[gen]"] for fields in found]

    def test_publish_with_a_media_store_uploads_images_and_commits_only_manifests(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            remote, log, env = self.publish_fixture(root)
            curl = root / "bin" / "curl"
            curl.write_text("#!" + sys.executable + "\n" + """import json, os, sys
with open(os.environ['PUBLISH_LOG'], 'a') as f: f.write(json.dumps(['curl', sys.stdin.read(), *sys.argv[1:]]) + '\\n')
""")
            curl.chmod(0o755)
            account = "0123456789abcdef0123456789abcdef"
            env.update(RUI_SCREENS_MEDIA_URL="https://pub-1.r2.dev/", R2_ACCOUNT_ID=account,
                       R2_SCREENS_ACCESS_KEY_ID="key", R2_SCREENS_SECRET_ACCESS_KEY="secret")
            result = self.publish_run(out, env)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            gen, = self.dispatches(log)
            prefix = f"pr-1549/{self.head}/{gen}"
            uploads = [call for call in calls if call[0] == "curl"]
            self.assertTrue(uploads)
            for call in uploads:
                self.assertEqual(call[1], 'user = "key:secret"\n')
                self.assertNotIn("secret", " ".join(call[2:]))
                self.assertTrue(call[-1].startswith(f"https://{account}.r2.cloudflarestorage.com/rui-screens/{prefix}/"))
                kind = {"png": "image/png", "gif": "image/gif"}[call[-1].rsplit(".", 1)[1]]
                self.assertIn(f"Content-Type: {kind}", call)
            self.assertIn(f"rui-screens/{prefix}/before/changed%40140x40.png", " ".join(c[-1] for c in uploads))
            files = subprocess.check_output(["git", "--git-dir", str(remote), "ls-tree", "-r", "--name-only", "pr-screens"], text=True).split()
            self.assertEqual(sorted(files), [f"{prefix}/{name}" for name in ("diff.json", "shots-meta.json", "shots.json")])
            meta = json.loads(subprocess.check_output(["git", "--git-dir", str(remote), "show", f"pr-screens:{prefix}/shots-meta.json"], text=True))
            self.assertEqual(meta, {"head": self.head, "base": self.base, "media": f"https://pub-1.r2.dev/{prefix}"})
            del env["R2_SCREENS_SECRET_ACCESS_KEY"]
            refused = self.publish_run(out, env)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("R2_SCREENS_SECRET_ACCESS_KEY", refused.stderr)

    def test_publish_immutable_generations_scr_2(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            remote, log, env = self.publish_fixture(root)
            result = self.publish_run(out, env)
            self.assertEqual(result.returncode, 0, result.stderr)
            first_gen, = self.dispatches(log)
            first_tree = subprocess.check_output(["git", "--git-dir", str(remote), "rev-parse",
                                                  f"pr-screens:pr-1549/{self.head}/{first_gen}"])
            result = self.publish_run(out, env, "--all")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(first_tree, subprocess.check_output(["git", "--git-dir", str(remote), "rev-parse",
                                                  f"pr-screens:pr-1549/{self.head}/{first_gen}"]))
            gens = self.dispatches(log)
            self.assertEqual(len(set(gens)), 2)
            self.assertLess(int(gens[0]), int(gens[1]))
            for gen, count in zip(gens, (0, 1)):
                prefix = f"pr-screens:pr-1549/{self.head}/{gen}"
                data = subprocess.check_output(["git", "--git-dir", str(remote), "show", prefix + "/diff.json"], text=True)
                self.assertEqual(json.loads(data)["same_count"], count)
                subprocess.check_output(["git", "--git-dir", str(remote), "show", prefix + "/after/changed@140x40.png"])
            same, = json.loads(data)["same"]
            self.assertEqual(same["name"], "same")
            for side in ("before", "after"):
                self.assertEqual(same[side]["files"]["png"], f"{side}/same@140x40.png")
                self.assertIn(f"pr-1549/{self.head}/{gens[1]}/{side}/same@140x40.png", self.remote_files(remote))

    def test_publish_preserves_concurrent_publication_scr_8(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            remote, log, env = self.publish_fixture(root, retry=True)
            result = self.publish_run(out, env)
            self.assertEqual(result.returncode, 0, result.stderr)
            files = subprocess.check_output(["git", "--git-dir", str(remote), "ls-tree", "-r", "--name-only", "pr-screens"], text=True)
            self.assertIn("other", files)
            gen, = self.dispatches(log)
            self.assertIn(f"pr-1549/{self.head}/{gen}/diff.json", files)
            self.assertTrue((root / "raced").exists())

    def published(self, prefix_of, *names):
        remote, gen = prefix_of
        return [subprocess.check_output(["git", "--git-dir", str(remote), "show",
                f"pr-screens:pr-1549/{self.head}/{gen}/{name}"], text=True) for name in names]

    @contextlib.contextmanager
    def publication(self, **fixture):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            yield root, out, self.publish_fixture(root, **fixture)

    def remote_files(self, remote):
        return subprocess.check_output(["git", "--git-dir", str(remote), "ls-tree", "-r", "--name-only",
                                        "pr-screens"], text=True).split()

    def test_publish_goes_where_it_is_told_whatever_the_checkouts_origin(self):
        for origin in (None, "https://github.com/fork/rui.git"):
            with self.subTest(origin=origin), self.publication() as (root, out, (remote, log, env)):
                script = root / "checkout" / SCRIPT.relative_to(Path(__file__).parents[2])
                script.parent.mkdir(parents=True)
                shutil.copyfile(SCRIPT, script)
                git = ["git", "-C", str(root / "checkout")]
                subprocess.run([*git, "init", "-q"], check=True)
                if origin:
                    subprocess.run([*git, "remote", "add", "origin", origin], check=True)
                result = self.publish_run(out, env, script=script)
                self.assertEqual(result.returncode, 0, result.stderr)
                gen, = self.dispatches(log)
                self.assertIn(f"pr-1549/{self.head}/{gen}/diff.json", self.remote_files(remote))
                self.assertEqual({arg.split("/")[1] + "/" + arg.split("/")[2] for line in log.read_text().splitlines()
                                  for arg in json.loads(line) if arg.startswith("repos/")}, {"DivyanshGolyan/rui"})

    def test_publish_selected_media_and_dispatch(self):
        with self.publication() as (_root, out, (remote, log, env)):
            pairs_file = out / "pairs.json"
            pairs = json.loads(pairs_file.read_text())
            pairs["pairs"][0]["after"]["files"]["html"] = "after/unpublished.html"
            pairs_file.write_text(json.dumps(pairs))
            result = self.publish_run(out, env)
            self.assertEqual(result.returncode, 0, result.stderr)
            gen, = self.dispatches(log)
            files = self.remote_files(remote)
            self.assertIn(f"pr-1549/{self.head}/{gen}/before/changed@140x40.png", files)
            self.assertFalse([name for name in files if "same@" in name])
            shots, diff, meta = map(json.loads, self.published((remote, gen), "shots.json", "diff.json", "shots-meta.json"))
            self.assertEqual([r["name"] for r in shots], ["changed"])
            self.assertNotIn("html", shots[0]["files"])
            self.assertEqual([r["name"] for r in diff["changed"]], ["changed"])
            self.assertNotIn("html", diff["changed"][0]["after"]["files"])
            self.assertEqual(meta, {"head": self.head, "base": self.base})

    def test_publish_refuses_a_closed_or_moved_pr_and_oversized_media(self):
        cases = [("closed", {}, {"PUBLISH_STATE": "closed"}, ()),
                 ("moved", {"head": self.base}, {}, ()),
                 ("one file", {}, {}, (("after", 20 * 1024 * 1024 + 1),)),
                 ("total", {}, {}, (("before", 11 * 1024 * 1024), ("after", 11 * 1024 * 1024)))]
        for label, fixture, extra, sizes in cases:
            with self.subTest(label), self.publication(**fixture) as (_root, out, (remote, log, env)):
                for side, size in sizes:
                    with (out / side / "changed@140x40.png").open("wb") as f:
                        f.truncate(size)
                result = self.publish_run(out, {**env, **extra})
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("Traceback", result.stderr)
                self.assertEqual(subprocess.run(["git", "-C", str(remote), "show-ref"], capture_output=True).stdout, b"")
                if log.exists():
                    self.assertNotIn("dispatches", log.read_text())

    def test_comparison_reads_each_builds_own_committed_recipe(self):
        def recipe(text, name="overview"):
            return {"sizes": "140x40", "states": [
                {"name": name, "open": "overview", "steps": [{"wait": text}], "expect": [text]}]}
        cases = [
            ("unchanged", recipe("Same"), recipe("Same"), {}, ["Same", "Same"]),
            ("changed", recipe("New"), recipe("Old"), {}, ["Old", "New"]),
            ("new screen", recipe("New"), recipe("Existing", "older"), {}, ["New"]),
            ("checkout ignored", recipe("Head"), recipe("Base"), {"checkout": recipe("Uncommitted")}, ["Base", "Head"]),
            ("explicit", recipe("New"), None, {"explicit": recipe("Explicit")}, ["Explicit", "Explicit"]),
            ("base fails", recipe("New"), recipe("Old"), {"fail_before": True}, ["Old", "New"]),
        ]
        for label, head, base, options, expected in cases:
            with self.subTest(label):
                ran, data, out_check = self.compare_recipes(head, base, **options)
                self.assertCountEqual(ran, [(side, "overview", [{"wait": text}], [text])
                                            for side, text in zip(("base", "head")[-len(expected):], expected)])
                pair, new = data["pairs"][0], label == "new screen"
                self.assertEqual((pair["new"], "before" in pair, pair["same"]), (new, not new, not new and len(set(expected)) == 1))
                out_check(label)
        with contextlib.redirect_stderr(io.StringIO()) as stderr, self.assertRaises(SystemExit) as refused:
            self.compare_recipes(recipe("Head"), recipe("Base"), selected="future",
                                 checkout=recipe("Future", "future"))
        self.assertEqual(refused.exception.code, 2)
        self.assertIn("future", stderr.getvalue())

    def compare_recipes(self, head_recipe, base_recipe, *, selected="overview", explicit=None,
                        fail_before=False, checkout=None):
        command = self.helper["cmd_frames"]
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        scripts = root / "checkout" / SCRIPT.parent.relative_to(SCRIPT.parents[4])
        scripts.mkdir(parents=True)
        head_path = scripts / "frames.json"

        def git(*argv):
            return subprocess.check_output(["git", "-C", str(scripts), "-c", "user.name=t", "-c", "user.email=t@t.invalid",
                                            "-c", "commit.gpgsign=false", *argv], text=True).strip()
        git("init", "-q", str(root / "checkout"))
        shas = {}
        later_recipe = {**head_recipe, "states": [{**state, "expect": ["Later"]} for state in head_recipe["states"]]}
        for side, committed_recipe in (("base", base_recipe), ("head", head_recipe), ("later", later_recipe)):
            if committed_recipe is not None:
                head_path.write_text(json.dumps(committed_recipe))
                git("add", "frames.json")
            git("commit", "-q", "--allow-empty", "-m", side)
            shas[git("rev-parse", "HEAD")] = side
        head_path.write_text(json.dumps(checkout or head_recipe))
        given = root / "given.json"
        given.write_text(json.dumps(explicit))
        base, head, _later = shas
        ran = []

        def run(args):
            kind, where = self.helper["recipe_source"](args.sha, args.scenario)
            load = self.helper["revision_scenario" if kind == "revision" else "load_scenario"]
            states = {state["name"]: state for state in load(where, args.sizes)["states"]}
            records, failed = [], fail_before and args.sha == base
            for name in args.only.split(",") if args.only else states:
                ran.append((shas[args.sha], name, states[name]["steps"], states[name]["expect"]))
                records.append(self.capture(Path(args.out), name=name, cells=states[name]["expect"][0], sha=args.sha))
                if failed:
                    records[-1].update(ok=False, reason="base readiness failed", status="failed")
            (Path(args.out) / "frames.json").write_text(json.dumps(records))
            if failed:
                raise SystemExit(1)

        args = types.SimpleNamespace(sha=head, before=base, out=str(root / "out"), only=selected,
                                     sizes=None, scenario=str(given) if explicit else None, record=False)
        with patch.dict(command.__globals__, HERE=scripts / "verify-rui", run_frames=run, load_build=lambda sha: {},
                        require_screen=lambda _: None), \
                contextlib.chdir(root / "checkout"), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) if fail_before else contextlib.nullcontext() as stopped:
                command(args)
            if fail_before:
                self.assertEqual(stopped.exception.code, 1)

        def publishable(label):
            if fail_before:
                with self.assertRaisesRegex(ValueError, "base readiness failed"):
                    self.helper["publication_frames"](root / "out")
                return
            files = self.helper["publication_frames"](root / "out", include_same=True)[3]
            sides = ("after",) if label == "new screen" else ("before", "after")
            self.assertEqual(set(files), {f"{side}/overview@140x40.{kind}" for side in sides for kind in ("png", "gif")})

        return ran, json.loads((root / "out/pairs.json").read_text()), publishable


class SettingsTerminal:
    rows = ("Notifications", "", "", "", "Version")
    status = None

    def __init__(self, keys, activated, screen):
        self.names = {data: key for key, data in keys.items()}
        self.activated, self.screen = activated, screen
        self.asked, self.open, self.row, self.waits, self.typed = False, False, 0, [], b""

    @property
    def capture(self):
        text = self.screen() + ("\nNotifications" if self.open else "")
        return types.SimpleNamespace(completed=text, frame=committed(text), generation=3)

    def mouse(self, event, repaint=True):
        self.read_keys()
        if event["do"] == "click" and event.get("button", "left") == "left":
            self.activate(event["at"])

    def write(self, data):
        self.typed += data

    def read_keys(self):
        while self.typed:
            pressed = max((name for name in self.names if self.typed.startswith(name)), key=len, default=self.typed)
            self.typed = self.typed[len(pressed):]
            self.press(self.names.get(pressed))

    def press(self, key):
        if key == "Esc":
            self.asked = False
        elif not self.open:
            return
        elif key in ("Up", "Down"):
            self.row = min(max(self.row + (1 if key == "Down" else -1), 0), len(self.rows) - 1)
        elif key == "Enter":
            self.activate(self.rows[self.row])

    def activate(self, name):
        if name == "Settings":
            self.asked, self.row = True, 0
        if name != "Version" or self.open:
            self.activated.append(name)

    def wait(self, predicate, description, *_args, **_kwargs):
        self.read_keys()
        if self.open != self.asked and predicate(self.capture):
            raise AssertionError(f"went on before the screen changed: {description}")
        self.open = self.asked
        self.waits.append((predicate, self.capture.completed))
        if not predicate(self.capture):
            raise AssertionError(description)


class UpgradeFramesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.helper = runpy.run_path(str(SCRIPT))

    def test_upgrade_frames_refuse_root_before_build_or_run_allocation(self):
        frames = self.helper["run_frames"]
        with tempfile.TemporaryDirectory() as directory:
            scenario = Path(directory) / "scenario.json"
            scenario.write_text(json.dumps({"sizes": ["140x40"], "states": [
                {"name": "current", "upgrade": "current", "open": "overview", "steps": []}]}))
            args = types.SimpleNamespace(scenario=str(scenario), sizes=None, only="current", sha="a" * 40)
            with patch.multiple(os, getuid=lambda: 0, geteuid=lambda: 0), \
                    patch.dict(frames.__globals__, {"load_build": lambda *_args: self.fail("loaded build before root refusal"),
                                                   "cmd_new": lambda *_args: self.fail("launched run as root")}), \
                    contextlib.redirect_stderr(io.StringIO()) as error, self.assertRaises(SystemExit):
                frames(args)
            self.assertIn("UID-global", error.getvalue())

    def test_upgrade_fixture_identity_requires_explicit_matching_dedicated_account(self):
        import pwd
        guard = self.helper["require_upgrade_fixture_user"]
        with patch.multiple(os, getuid=lambda: 1234, geteuid=lambda: 1234), \
                patch.object(pwd, "getpwuid", return_value=types.SimpleNamespace(pw_name="rui-s7-sidebar")):
            for expected in ("", "ordinary-user"):
                with self.subTest(expected=expected), patch.dict(os.environ, {"VERIFY_RUI_UPGRADE_FIXTURE_USER": expected}), \
                        contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                    guard()
            with patch.dict(os.environ, {"VERIFY_RUI_UPGRADE_FIXTURE_USER": "rui-s7-sidebar"}):
                guard()

    def test_actor_manifest_rejects_missing_modified_and_wrong_lineage(self):
        check = self.helper["upgrade_actor"]
        with tempfile.TemporaryDirectory() as directory:
            actor = Path(directory) / "actor"
            actor.write_bytes(b"release actor")
            build = {"sha": "a" * 40, "tree": "tree", "upgrade_actor": {
                "binary": str(actor), "sha256": self.helper["sha256"](actor), "sha": "a" * 40, "tree": "tree"}}
            self.assertEqual(check(build), actor)
            for key, value in (("sha", "b" * 40), ("tree", "other"), ("sha256", "wrong"),
                               ("binary", str(actor.parent / "absent"))):
                invalid = copy.deepcopy(build)
                invalid["upgrade_actor"][key] = value
                with self.subTest(key=key), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                    check(invalid)
            actor.write_bytes(b"changed actor")
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                check(build)

    def test_sidebar_rule_junctions_and_legacy_vertical_endings(self):
        split = self.helper["frame_split_row"]
        failure = self.helper["frame_row_failure"]
        for line in ("│ chat", "┤ chat", "Chats ┤ chat"):
            self.assertEqual(split(line), ("", "", line))
        for line, separator in (("─" * 20 + "┤ Notifications", "┤"),
                                ("-" * 20 + "+ Notifications", "+"),
                                ("─" * 20 + "│ status", "│"),
                                ("-" * 20 + "| ", "|")):
            left, found, pane = split(line)
            with self.subTest(separator=separator):
                self.assertEqual((left, found, pane), (line[:20], separator, line[21:]))
                bar = "|" if separator in "+|" else "│"
                screen = line[:20] + separator + pane + "\n" + " Settings 0.78.10000".ljust(20) + bar + " chat"
                self.assertIsNone(failure({"expect_sidebar_regex": [r" *Settings +0\.78\.10000 *"]}, screen))
                self.assertIsNotNone(failure({"absent_sidebar_regex": [r" *Settings +0\.78\.10000 *"]}, screen))
                self.assertIsNone(failure({"absent_sidebar_regex": [r".*chat.*"]}, screen))
                result = failure({"expect_sidebar_regex": [r" *Settings +0\.78\.10000 *"],
                                  "expect_sidebar_rule": True}, screen)
                self.assertEqual(result is None, separator in "┤+")

    def test_upgrade_relaunch_waits_for_the_same_settled_chat_on_both_sides(self):
        drive = self.helper["frame_drive_upgrade"]
        marker = "Upgrade witness"
        def chat(witness=marker, stale=""):
            return (f" {witness}\n ──────────────\n › retained draft\n ──────────────\n"
                    f" gpt-6.1-sol · low{stale}")
        for before in (False, True):
            version = "0.78.10000"
            notice = f"\nUpgraded to {version}" if before else ""
            screens = [chat("Another chat") + notice, chat(stale="\nReading this chat…") + notice,
                       chat() + ("" if before else "\nNotifications"), chat() + notice]
            observed = []
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                selected = root / ".local/bin/rui"
                process = types.SimpleNamespace(pid=42)
                def wait(predicate, _description, **_kwargs):
                    for index, plain in enumerate(screens):
                        observed.append(index)
                        if predicate(types.SimpleNamespace(completed=plain)):
                            return
                    self.fail("settled same-chat relaunch was not accepted")
                terminal = types.SimpleNamespace(wait=wait, mouse=lambda _event: None, process=process)
                run = types.SimpleNamespace(home=root, store=root / "store",
                                            meta={"upgrade_previous_instance": "old"},
                                            rui_cmd=lambda *_args: types.SimpleNamespace(returncode=0, stderr="", stdout='{"instance":"new"}'))
                state = {"upgrade": "chat", "open": marker, "comparison_side": "before" if before else "after"}
                os_semantics = types.SimpleNamespace(process_executable=lambda _pid: selected.resolve())
                with self.subTest(before=before), patch.dict(sys.modules, {"os_semantics": os_semantics}), \
                        patch.dict(drive.__globals__, {"frame_wait": lambda *_a, **_k: None}):
                    drive(run, terminal, state, (None, None, version), steps=lambda *_a, **_k: None)
                self.assertEqual(observed, [0, 1, 2, 3])

    def test_replacement_host_requires_confirmed_current_instance_retirement(self):
        pause = self.helper["frame_pause_owned_host"]
        for retirement in ("unconfirmed", "confirmed"):
            with self.subTest(retirement=retirement), tempfile.TemporaryDirectory() as directory:
                events = []
                stopped = False
                def command(*args, **_kwargs):
                    nonlocal stopped
                    events.append(args)
                    if args[:2] == ("host", "pause"):
                        self.assertEqual(args[-2:], ("--instance", "replacement-instance"))
                        stopped = True
                        body = {"status": "acknowledged", "instance": "replacement-instance", "retirement": retirement}
                    else:
                        body = {"status": "unavailable"} if stopped else {"status": "ready", "instance": "replacement-instance"}
                    return types.SimpleNamespace(returncode=0, stdout=json.dumps(body), stderr="")
                run = types.SimpleNamespace(store=Path(directory) / "store", evidence=Path(directory), rui_cmd=command,
                                            owned=lambda: [{"kind": "host", "pid": 123, "lstart": "retired-original"}])
                with patch.dict(pause.__globals__, {"process_start": lambda _pid: None}):
                    if retirement == "unconfirmed":
                        with self.assertRaises(self.helper["FrameFailure"]):
                            pause(run)
                        self.assertFalse((Path(directory) / "upgrade-host-lifecycle.jsonl").exists())
                    else:
                        pause(run)
                        receipt = json.loads((Path(directory) / "upgrade-host-lifecycle.jsonl").read_text())
                        self.assertEqual(receipt["instance"], "replacement-instance")
                        self.assertEqual(receipt["retirement"], "confirmed")
                self.assertEqual(events[0][:2], ("host", "status"))
                self.assertEqual(events[1][:2], ("host", "pause"))
                self.assertEqual(len(events), 2 if retirement == "unconfirmed" else 3)

    def test_chat_readiness_requires_settled_composer_and_footer_in_chat_pane(self):
        ready = self.helper["frame_chat_ready"]
        settle = self.helper["frame_failure_settled"]
        for split in (False, True):
            for rule in ("─", "-", "┄"):
                with self.subTest(split=split, rule=rule):
                    prefix = " Upgrade witness".ljust(40) + ("|" if rule == "-" else "│") if split else ""

                    def chat(witness="Upgrade witness", rows=("retained draft",), footer="model · low"):
                        return "\n".join(prefix + line for line in [" " + witness,
                                          *(" " + row for row in drawn_composer(list(rows), footer, rule=rule))])

                    self.assertTrue(ready(chat(), "Upgrade witness"))
                    self.assertFalse(ready(chat(), empty=True))
                    for placeholder in ("What shall we work on?", "Type a task"):
                        self.assertTrue(ready(chat(rows=(placeholder,)), empty=True))
                    self.assertFalse(ready(chat(), "Different witness"))
                    self.assertFalse(ready(chat("Other chat", ("Upgrade witness",)), "Upgrade witness"))
                    for stale in ("Opening…", "Reading this chat…", "Host paused", "Notifications"):
                        self.assertFalse(ready(chat() + "\n" + stale))
                    self.assertFalse(ready(chat(footer="")))
                    self.assertTrue(ready(chat(rows=("retained draft", "another line")), "Upgrade witness"))
                    if rule != "┄":
                        broken = re.sub("retained draft +" + re.escape("|" if rule == "-" else "│"), "no composer", chat())
                        self.assertFalse(ready(broken))
                    if split:
                        self.assertTrue(ready(chat("Another chat")))
                        self.assertFalse(ready(chat("Another chat"), "Upgrade witness"))
        self.assertFalse(ready("Upgrade witness\nSettings\ngpt-6.1-sol · low"))
        self.assertTrue(ready("\n".join([" 界".ljust(39) + "│ witness │ detail"]
                                        + [" " * 40 + "│ " + row for row in drawn_composer(["draft"])]), "witness"))
        for before in (False, True):
            marker = "! Couldn't reach GitHub; nothing changed" if before else "Update failed"
            empty = marker + "\n" + "\n".join(drawn_composer(["What shall we work on?"]))
            seen = []
            settle(types.SimpleNamespace(wait=lambda predicate, _d: seen.extend(
                predicate(types.SimpleNamespace(completed=screen))
                for screen in (empty + "\nHost paused", empty.replace(marker, ""),
                               empty.replace("What shall we work on?", "a draft".ljust(22)), empty))), before)
            self.assertEqual(seen, [False, False, False, True])

    def test_upgrade_driving_accepts_old_and_new_empty_composers_on_both_sides(self):
        drive = self.helper["frame_drive_upgrade"]
        for side in ("before", "after"):
            for placeholder in ("Type a task", "What shall we work on?"):
                for upgrade in ("current", "available", "updating", "failure"):
                    with self.subTest(side=side, placeholder=placeholder, upgrade=upgrade), \
                            tempfile.TemporaryDirectory() as directory:
                        composer = "\n".join(drawn_composer([placeholder]))
                        inside, after = {"updating": (" · publishing", "" if side == "before" else "Updating…"), "failure": (
                            "couldn't reach GitHub", "! Couldn't reach GitHub; nothing changed" if side == "before" else "Update failed")
                            }.get(upgrade, ("", ""))
                        activated = []
                        def screen():
                            if terminal.open:
                                return inside if "Version" in activated else ""
                            shown = after if "Version" in activated else ""
                            return shown if shown == "Updating…" else shown + "\n" + composer
                        terminal = SettingsTerminal(self.helper["KEYS"], activated, screen)
                        releases = types.SimpleNamespace(version="1", requests=["/releases/redirect"])
                        gate = object() if upgrade == "updating" else None
                        with WITHOUT_SLEEPING:
                            drive(types.SimpleNamespace(home=Path(directory)), terminal,
                                  {"upgrade": upgrade, "comparison_side": side}, (releases, gate, "1"))
                        self.assertEqual(activated, ["Settings", "Version"] if inside else [])
                        self.assertFalse(terminal.open)
                        accepts = lambda predicate, text: predicate(types.SimpleNamespace(completed=text))
                        if not inside:
                            releases.requests.clear()
                            self.assertEqual(all(accepts(*wait) for wait in terminal.waits), side == "before")
                        for marker in filter(None, (inside, after)):
                            self.assertFalse(all(accepts(predicate, text.replace(marker, ""))
                                                 for predicate, text in terminal.waits if marker in text), marker)
                        opened, text = terminal.waits[0]
                        self.assertFalse(accepts(opened, text.replace(placeholder, "a draft".ljust(len(placeholder)))))
                        if upgrade == "failure":
                            settled, text = terminal.waits[-1]
                            self.assertFalse(accepts(settled, text + "\nHost paused"))

    def test_upgrade_viewport_reveals_the_list_only_when_a_chat_hides_it(self):
        reveal = self.helper["frame_upgrade_viewport"]
        chat, listed = "What shall we work on?", "Settings"
        cases = [(46, False, chat, "updating", None, "Esc"), (46, False, chat, "chat", None, None),
                 (46, False, listed, "failure", None, None), (140, False, chat, "available", None, None),
                 (140, True, "", "updating", "before", "Left"), (140, False, "", "updating", None, None),
                 (140, True, "", "chat", "before", None)]
        for columns, visible, screen, upgrade, side, key in cases:
            with self.subTest(columns=columns, upgrade=upgrade, side=side):
                def shown(completed, visible):
                    frame = types.SimpleNamespace(columns=columns, visible=visible)
                    terminal.frame, terminal.capture = frame, types.SimpleNamespace(completed=completed, frame=frame)
                def wait(predicate, description, *_args, **_kwargs):
                    self.assertFalse(predicate(types.SimpleNamespace(completed="", frame=None)))
                    self.assertFalse(predicate(terminal.capture), "accepted the screen from before the key")
                    shown(*(listed, visible) if sent == self.helper["KEYS"]["Esc"] else (screen, False))
                    self.assertTrue(predicate(terminal.capture), description)
                    settled.append(bytes(sent))
                sent, settled = bytearray(), []
                terminal = types.SimpleNamespace(status=None, write=sent.extend, wait=wait)
                shown(screen, visible)
                with WITHOUT_SLEEPING:
                    reveal(None, terminal, {"upgrade": upgrade, "comparison_side": side})
                self.assertEqual(sent, self.helper["KEYS"][key] if key else b"")
                self.assertEqual(settled, [sent] if key else [])

    def retry_upgrade(self, installed):
        journey = self.helper["frame_upgrade_journey"]
        events, specimens = [], []
        gate = types.SimpleNamespace(entered=types.SimpleNamespace(is_set=lambda: "archive requested" in events),
                                     release=types.SimpleNamespace(set=lambda: events.append("released")))
        releases = types.SimpleNamespace(status={"/releases/latest": 403}, gate_archive=lambda: events.append("gate set") or gate)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run = types.SimpleNamespace(home=root, store=root / "store", meta={"upgrade_previous_instance": "old"},
                rui_cmd=lambda *_a: types.SimpleNamespace(returncode=0, stderr="",
                    stdout=json.dumps(installed if "installed" in events else {"status": "ready", "instance": "old"})))
            terminal = SettingsTerminal(self.helper["KEYS"], events, lambda: (
                sidebar_card("12 MB", "overview") if "installed" in events else
                "Updating…" if "Update failed" in events else "Update failed")
                + ("\n Version  0.70.10000 · up to date" if "Version" in events else ""))
            settle, activate = terminal.wait, terminal.activate
            def click(name):
                if name == "Update failed":
                    self.assertFalse(releases.status, "retried while GitHub still refused")
                    self.assertIn("gate set", events, "retried before the server could hold the archive")
                activate(name)
            terminal.activate = click
            def wait(predicate, *args, **kwargs):
                for cause, effect in (("Update failed", "archive requested"), ("released", "installed")):
                    if cause in events and effect not in events:
                        self.assertFalse(predicate(terminal.capture), f"went on before: {effect}")
                        events.append(effect)
                settle(predicate, *args, **kwargs)
            terminal.wait = wait
            def capture(_run, _terminal, _out, specimen, _size, _reason):
                self.assertEqual(terminal.open, specimen["name"] == "settings-version-up-to-date")
                events.append(specimen["name"])
                specimens.append(specimen)
                return {"ok": True}
            with patch.dict(journey.__globals__, {"frame_capture": capture}), WITHOUT_SLEEPING:
                try:
                    journey(run, terminal, {"name": "failure", "upgrade": "failure", "comparison_side": "after"},
                            (releases, None, "0.70.10000"), root, (46, 30))
                except self.helper["FrameFailure"]:
                    events.append("refused")
            record = json.loads((root / "journeys/failure/journey.json").read_text())
        return events, specimens, terminal.open, record

    def test_upgrade_retry_reports_success_only_with_a_new_ready_host(self):
        for status, instance in (("ready", "old"), ("starting", "new")):
            with self.subTest(status=status, instance=instance):
                events, specimens, *_ = self.retry_upgrade({"status": status, "instance": instance})
                self.assertIn("refused", events)
                self.assertEqual([specimen["name"] for specimen in specimens], ["retry-updating"])

    def test_upgrade_retry_releases_the_archive_only_after_capturing_the_update(self):
        events, specimens, still_open, record = self.retry_upgrade({"status": "ready", "instance": "new"})
        self.assertFalse(still_open)
        self.assertNotIn("refused", events)
        order = [events.index(event) for event in (
            "Update failed", "archive requested", "retry-updating", "released", "installed", "retry-completed",
            "Settings", "Version", "settings-version-up-to-date")]
        self.assertEqual(order, sorted(order))
        def accepts(specimen, screen):
            seen = []
            self.helper["frame_ready"](types.SimpleNamespace(wait=lambda predicate, *_a, **_k: seen.append(
                predicate(types.SimpleNamespace(completed=screen, frame=committed(screen))))), specimen)
            return seen[0]
        updating, completed, version = specimens
        self.assertTrue(accepts(updating, "Updating…"))
        for early in ("Settings", "Update failed", "Updating…\nUpdate failed", "Updating…\nNotifications"):
            self.assertFalse(accepts(updating, early), early)
        screens = [(sidebar_card(tail, "overview"), tail == "12 MB")
                   for tail in ("12 MB", "Update to 0.70.10000", "0.70.10000", "Updating…")]
        screens += [(sidebar_card("12 MB", layout), True) for layout in ("ascii-overview", "chat", "ascii-chat")]
        screens += [(" Settings 12 MB", False), (sidebar_card("12", "overview"), False)]
        screens += [(shown + "\n" + sidebar_card("12 MB", "overview"), False) for shown in (
            "Rui 0.70.10000", "Update to 0.70.9", "Updating…", "Update failed", "Notifications")]
        for screen, settled in screens:
            with self.subTest(screen=screen):
                self.assertEqual(accepts(completed, screen), settled)
        self.assertTrue(accepts(version, " Version  0.70.10000 · up to date"))
        self.assertFalse(accepts(version, " Version  0.70.9999 · update available"))
        self.assertEqual(len(record["records"]), 3)

    def upgrade_parent(self, root, **extra):
        (root / "evidence").mkdir()
        (root / "home/.config/rui").mkdir(parents=True)
        project = root / "home/code/rui"
        (project / "src").mkdir(parents=True)
        (project / "src/example.txt").write_text("source fixture\n")
        (root / "scratch").mkdir()
        actor = root / "actor"
        actor.write_bytes(b"actor")
        meta = {"scratch": str(root / "scratch"), "home": str(root / "home"), "store": str(root / "store"),
                "binary": str(actor), "project": str(project), "sessions": {}, **extra}
        (root / "run.json").write_text(json.dumps(meta))
        build = {"sha": "a" * 40, "tree": "tree", "upgrade_actor": {
            "binary": str(actor), "sha256": self.helper["sha256"](actor), "sha": "a" * 40, "tree": "tree"}}
        return self.helper["Run"](root), build, meta

    @contextlib.contextmanager
    def upgrade_fixture_stubs(self, closed, **replacements):
        import upgrade_fixture
        class Releases:
            origin = "http://127.0.0.1:1"
            def __init__(self, _payload):
                self.status = {}
                self.requests = []
            def close(self):
                closed()
        with patch.object(upgrade_fixture, "Releases", Releases), \
                patch("subprocess.check_output", return_value="rui 0.70.10000 (fixture)"), \
                patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
                patch.dict(self.helper["frame_upgrade_run"].__wrapped__.__globals__, replacements):
            yield

    def test_upgrade_failure_retires_host_and_server_and_restores_parent(self):
        frame_run = self.helper["frame_upgrade_run"]
        for setup_failure in (True, False):
            with self.subTest(setup_failure=setup_failure), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                run, build, meta = self.upgrade_parent(root)
                events = []

                def close():
                    events.append("server closed")
                    raise RuntimeError("cleanup failed")

                def launch(isolated, *, restartable=False):
                    self.assertTrue(restartable)
                    self.assertEqual(isolated.project, isolated.home / "code/rui")
                    self.assertEqual((isolated.project / "src/example.txt").read_text(), "source fixture\n")
                    (isolated.project / "src/example.txt").write_text("isolated change\n")
                    self.assertEqual((run.project / "src/example.txt").read_text(), "source fixture\n")
                    isolated.store.mkdir()
                    events.append("host started")
                    return types.SimpleNamespace(stdout='{"instance":"old-instance"}')

                def command(_run, *args, **_kwargs):
                    events.append(args[:2])
                    if args[:2] == ("host", "pause"):
                        body = {"status": "acknowledged", "instance": "replacement", "retirement": "confirmed"}
                    else:
                        body = {"status": "unavailable"} if ("host", "pause") in events else \
                            {"status": "ready", "instance": "replacement"}
                    return types.SimpleNamespace(returncode=0, stdout=json.dumps(body), stderr="")

                failure = OSError("setup failed") if setup_failure else RuntimeError("body failed")
                copying = patch("shutil.copytree", side_effect=failure) if setup_failure else contextlib.nullcontext()
                with self.upgrade_fixture_stubs(close, launch_host=launch), \
                        patch.object(type(run), "rui_cmd", command), copying, \
                        self.assertRaises(type(failure)) as caught:
                    with frame_run(run, {"name": "failure", "upgrade": "failure"}, build) as (isolated, _state, fixture):
                        self.assertNotEqual(isolated.home, run.home)
                        self.assertNotEqual(isolated.store, run.store)
                        self.assertEqual(isolated.env()["HOME"], str(isolated.home))
                        self.assertEqual(isolated.meta["store"], str(isolated.store))
                        self.assertEqual(isolated.meta["project"], str(isolated.project))
                        self.assertEqual(fixture[0].status, {"/releases/latest": 403})
                        (root / "run.json").write_text(json.dumps(isolated.meta))
                        raise failure
                self.assertIs(caught.exception, failure)
                self.assertTrue(any("cleanup failed" in note for note in failure.__notes__))
                self.assertIn("server closed", events)
                self.assertEqual(json.loads((root / "run.json").read_text()), meta)
                self.assertEqual("host started" in events, not setup_failure)
                self.assertEqual(("host", "pause") in events, not setup_failure)

    def test_upgrade_stages_the_cast_before_a_clean_restartable_host(self):
        frame_run = self.helper["frame_upgrade_run"]
        for has_cast, refused in ((False, False), (True, False), (True, True)):
            with self.subTest(has_cast=has_cast, refused=refused), tempfile.TemporaryDirectory() as directory:
                run, build, _meta = self.upgrade_parent(Path(directory), frame_env={"LD_PRELOAD": "/fixture.so"})
                events = []
                run._shot_clock = types.SimpleNamespace(reset=lambda: events.append("reset"))
                cast = [{"label": "fixture"}] if has_cast else []

                def launch(isolated, *, restartable, without_preload=False):
                    events.append(("launch", without_preload))
                    self.assertTrue(restartable)
                    self.assertEqual(isolated.meta["frame_env"]["LD_PRELOAD"], "/fixture.so")
                    return types.SimpleNamespace(stdout='{"instance":"clean"}')

                def seed(_run, entries, *, ordered):
                    self.assertEqual(entries, cast)
                    self.assertTrue(ordered)
                    events.append("seed")

                def pause(_run):
                    events.append("retire")
                    if refused:
                        raise self.helper["FrameFailure"]("retirement unconfirmed")

                closed = unittest.mock.Mock()
                with self.upgrade_fixture_stubs(closed, launch_host=launch, frame_pause_owned_host=pause,
                                                seed_cast=seed), \
                        self.assertRaises(self.helper["FrameFailure"]) if refused else contextlib.nullcontext():
                    with frame_run(run, {"name": "chat", "upgrade": "chat", "cast": cast}, build) as (isolated, _, _):
                        self.assertEqual(isolated.meta["upgrade_previous_instance"], "clean")
                        self.assertEqual(getattr(isolated, "_upgrade_seeded", False), has_cast)
                closed.assert_called_once_with()
                expected = [("launch", False), "seed", "reset", "retire"] if has_cast else []
                self.assertEqual(events, expected + ([] if refused else [("launch", True)]))


if __name__ == "__main__":
    unittest.main()
