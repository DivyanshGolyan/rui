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
import subprocess
import struct
import sys
import tempfile
import threading
import time
import urllib.request
import types
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).parents[2] / ".claude/skills/verify-rui/scripts/verify-rui"


sys.path.insert(0, str(SCRIPT.parents[4] / "tests/integration"))
from terminal_screen import PLACEHOLDER, Cell, Cursor, Frame, KittyGraphics, cell_width, composer_drawing


COMPOSER = "\n".join(composer_drawing(30, [PLACEHOLDER], "gpt-6.1-sol · low"))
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
                return types.SimpleNamespace(returncode=0, stdout='{"status":"unavailable"}', stderr="")
            connections = [{"name": "codex", "label": "ChatGPT (device code)", "route": "chatgpt_device"}]
            return types.SimpleNamespace(returncode=0, stdout=json.dumps({"status": "ready", "instance": "i", "capabilities": {"connections": connections}}), stderr="")
        if args[:2] == ("host", "pause"):
            state["serving"] = False
            receipt = {"status": "acknowledged", "instance": "i", "retirement": "confirmed"}
            return types.SimpleNamespace(returncode=0, stdout=json.dumps(receipt), stderr="")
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


class VerifyRuiTest(unittest.TestCase):
    def test_resize_ignores_inflight_spinner_until_reset_frame_commits(self):
        import io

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

    def test_host_launcher_uses_exact_credential_free_generic_settings(self):
        launch = runpy.run_path(str(SCRIPT))["launch_host"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            state = {"serving": False}
            run = types.SimpleNamespace(
                rui=Path("/candidate/rui"), store=root / "store", project=root, evidence=root,
                meta={"host_options": {"active_capacity": 8, "host_setenv": ["HOST_ONLY=secret"]},
                      "fixture_url": "http://127.0.0.1:1234/responses"},
                env=lambda: {"HOME": str(root)}, own=lambda *_args, **_kwargs: None, owned=lambda: [],
                rui_cmd=host_cli(state))
            captured = {}

            def start(argv, **kwargs):
                captured.update(argv=argv, env=kwargs["env"])
                kwargs["stdout"].close()
                kwargs["stderr"].close()
                state["serving"] = True
                return types.SimpleNamespace(pid=123, poll=lambda: None)

            for restartable in (False, True):
                with self.subTest(restartable=restartable), patch("subprocess.Popen", start):
                    state["serving"] = False
                    launch(run, restartable=restartable, processes=host_processes(real_spawn))
                expected = ["/candidate/rui", "host", "serve", "--store", str(run.store), "--set", "providers={}",
                            "--set", "models.catalogUrl=http://127.0.0.1:1/api.json",
                            "--set", "providers.codex.endpoint=http://127.0.0.1:1234/responses",
                            "--set", "providers.codex.unauthenticated=true"]
                if not restartable:
                    expected += ["--test-call-ceiling", "8", "--test-retry-waits-ms", "50,100,150"]
                self.assertEqual(captured["argv"], expected)
                self.assertEqual(captured["env"]["HOST_ONLY"], "secret")
                if restartable:
                    self.assertFalse({option.split("=")[0] for option in captured["argv"]} & hidden_serve_options(),
                                     "Upgrade refuses to restart a Host launched with a hidden serve option")

    @contextlib.contextmanager
    def fixture_requests(self):
        from host_process import wait_for

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scratch = root / "scratch"
            scratch.mkdir()
            untrusted = root / "candidate/tests/integration"
            untrusted.mkdir(parents=True)
            (untrusted / "model_fixture.py").write_text('raise RuntimeError("candidate fixture loaded")\n')
            (root / "run.json").write_text(json.dumps({
                "id": "tool-fixture-test", "scratch": str(scratch),
                "home": str(scratch / "home"), "store": str(scratch / "store"),
                "project": str(scratch), "binary": "/unused/rui",
                "source": str(root / "candidate"),
            }))
            with subprocess.Popen([sys.executable, str(SCRIPT), "_fixture", str(root)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as provider:
                try:
                    port = scratch / "fixture.port"
                    wait_for(lambda: port.exists() or provider.poll() is not None,
                             "tool fixture port or child exit", timeout=60)
                    self.assertTrue(port.exists(), "tool fixture did not start")
                    url = "http://127.0.0.1:" + port.read_text() + "/responses"

                    def request(items):
                        body = json.dumps({"input": items}).encode()
                        with urllib.request.urlopen(urllib.request.Request(url, body,
                                {"Content-Type": "application/json"}), timeout=60) as reply:
                            return [json.loads(line[6:]) for line in reply.read().decode().splitlines()
                                    if line.startswith("data: {")]

                    yield root, scratch, request
                finally:
                    provider.terminate()
                    provider.communicate(timeout=60)

    def test_image_consent_fixture_emits_one_typed_image_call_then_summary(self):
        with self.fixture_requests() as (root, scratch, request):
            user = {"role": "user", "content": "Review with an image consent check."}
            events = request([user])
            calls = [event["item"] for event in events
                     if event.get("type") == "response.output_item.done"
                     and event.get("item", {}).get("type") == "function_call"]
            self.assertEqual(len(calls), 1, events)
            self.assertEqual(calls[0]["name"], "read_image")
            self.assertEqual(json.loads(calls[0]["arguments"]), {"path": str(scratch / "design/checkout.png")})
            request([user, {"type": "function_call_output", "call_id": calls[0]["call_id"],
                            "output": "Image read denied."}])
            records = [json.loads(line) for line in (root / "evidence/provider.jsonl").read_text().splitlines()]
            self.assertEqual([row["kind"] for row in records if "kind" in row],
                             ["image-consent-call", "tool-summary"])

    def test_parallel_commands_use_returned_shell_ids_and_stop_after_failed_setup(self):
        with self.fixture_requests() as (_, scratch, request):
            user = {"role": "user", "content": "Run parallel bash jobs"}
            def calls(*outputs):
                return [event["item"] for event in request([user, *outputs])
                        if event.get("type") == "response.output_item.done"
                        and event["item"]["type"] == "function_call"]

            setup = calls()
            self.assertEqual([call["name"] for call in setup], ["shell", "shell"])
            ids = ["a" * 32, "b" * 32]
            outputs = []
            for identity, call in zip(ids, setup):
                self.assertEqual(json.loads(call["arguments"]), {"operation": "open", "directory": str(scratch)})
                outputs.append({"type": "function_call_output", "call_id": call["call_id"],
                                "output": json.dumps({"id": identity})})
            runs = calls(*outputs)
            self.assertEqual([call["name"] for call in runs], ["shell", "shell"])
            args = [json.loads(call["arguments"]) for call in runs]
            self.assertEqual([(item["operation"], item["id"]) for item in args], [("run", identity) for identity in ids])
            outputs[1]["output"] = "Denied."
            self.assertEqual(calls(*outputs), [])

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
                    "context": {"store": "/tmp/store", "session": "fybw8c", "kind": "message", "key": "fixture-request"},
                    "configuration": {"provider": "codex", "model": "gpt-5.5"},
                    "answer": {"status": "accepted", "replayed": False, "session": "fybw8c", "admission": "1"},
                    "input": {"type": "text", "bytes": "22"}, "queue": {"status": "queued", "admission": "1"},
                }), stderr="request: fixture-request\n")
            sent_to.append(args[args.index("--session") + 1])
            return types.SimpleNamespace(returncode=0, stdout='{"context":{"key":"fixture-request"}}', stderr="request: fixture-request\n")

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

    def test_doctor_validates_registered_session_references(self):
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
            binary = root / "rui"
            binary.touch()
            for name, metadata, payload, rc, expected in cases:
                with self.subTest(name=name, metadata=metadata, payload=payload):
                    reports = []
                    run = types.SimpleNamespace(root=root, scratch=root, home=root / "home", store=root / "store",
                        evidence=root, rui=binary, sock=root / "absent-socket",
                        meta={"sha": "sha", "binary_sha256": "hash", "source": temp,
                              "fixture_url": "http://fixture/responses", "id": "run", "host_instance": "host", **metadata},
                        owned=lambda: [{"kind": "host", "pid": 123, "lstart": "start"}])
                    run.sid = types.MethodType(module["Run"].sid, run)
                    def command(*args, **kwargs):
                        if args[:2] == ("session", "list"):
                            return types.SimpleNamespace(returncode=rc, stdout=payload if isinstance(payload, str)
                                                         else json.dumps(payload), stderr="")
                        return types.SimpleNamespace(returncode=0, stdout='{"instance":"host"}', stderr="")
                    run.rui_cmd = unittest.mock.Mock(side_effect=command)
                    replacements = {"Run": lambda _path: run, "sha256": lambda _path: "hash",
                        "load_build": lambda identifier: {"sha": identifier, "head": "sha", "files_sha256": {"rui": "hash"}},
                        "process_start": lambda _pid: ("start",), "accessibility": lambda: "unused",
                        "append_jsonl": lambda _path, report: reports.append(report)}
                    with patch.dict(doctor.__globals__, replacements), \
                            patch("subprocess.run", side_effect=lambda argv, **_kwargs: types.SimpleNamespace(
                                stdout="sha" if argv[0] == "git" else "n" + str(run.store))), \
                            patch("urllib.request.urlopen", return_value=io.BytesIO(b'{"verify_rui_fixture":"run"}')), \
                            contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as result:
                        doctor(types.SimpleNamespace(run=root, expect_sha=None))
                    session_check = next(check for check in reports[0]["checks"]
                                         if check["check"] == "configured Sessions present")
                    self.assertEqual(session_check["ok"], expected)
                    self.assertEqual(result.exception.code, 0 if expected else 1)
                    self.assertEqual(reports[0]["verdict"], "PASS" if expected else "ISSUES")
                    self.assertEqual(sum(call.args[:2] == ("session", "list")
                                         for call in run.rui_cmd.call_args_list), 1)

    def test_tap_resolves_recorded_build_in_run_cache(self):
        tap = runpy.run_path(str(SCRIPT))["tap_main"]
        with tempfile.TemporaryDirectory() as temp:
            cache = Path(temp) / "cache"
            for identifier in ("a" * 40, "tree-" + "b" * 64):
                with self.subTest(identifier=identifier):
                    build = cache / "builds" / identifier
                    build.mkdir(parents=True)
                    (build / "manifest.json").write_text(json.dumps({"screen_library": identifier}))
                    run = types.SimpleNamespace(root=cache / "runs" / "run",
                                                meta={"sha": identifier, "source": "/source"})
                    def require_screen(record):
                        self.assertEqual(record["screen_library"], identifier)
                        raise RuntimeError("build resolved")
                    with patch.dict(tap.__globals__, {"Run": lambda _path: run, "require_screen": require_screen}), \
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


class RecordedRun(unittest.TestCase):
    def setUp(self):
        self.module = runpy.run_path(str(SCRIPT))
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        meta = {"home": str(self.root), "store": str(self.root / "store"), "scratch": str(self.root),
                "project": str(self.root), "sha": "a" * 40, "binary": str(self.root / "rui"),
                "sessions": {"demo": "k7m2qx", "approve": "a6hzpf"}}
        (self.root / "run.json").write_text(json.dumps(meta))
        build = self.root / "builds" / meta["sha"]
        build.mkdir(parents=True)
        (build / "manifest.json").write_text(json.dumps({"screen_library": "fixture"}))
        self.run = self.module["Run"](self.root)
        self.term = self.run.term_dir("test")
        self.term.mkdir(parents=True)
        self.log = self.term / "frames.jsonl"
        self.append = self.module["append_jsonl"]
        self.run.rui.write_text('''#!/bin/sh
set -eu
case "$1 $2" in
    'request list') exec cat list ;;
    'request inspect'|'request read-result')
        test "$*" = "request $2 --store $HOME/store --key new" ;;
    *) exit 64 ;;
esac
if [ "$2" = inspect ] && [ -f processing ]; then
    cat processing
    mv processing observed
    exit
fi
if [ "$2" = read-result ]; then
    if [ -f receipt ]; then cat receipt >> evidence/provider.jsonl; fi
    if [ -f reply ]; then cat reply >> evidence/terms/test/frames.jsonl; mv reply displayed; fi
fi
cat "$2"
''')
        self.run.rui.chmod(0o700)
        (self.root / "list").write_text('["old"]')

    def wait(self, after, *args, success=True):
        result = subprocess.run([sys.executable, SCRIPT, "wait", self.root, "test", "--after", str(after), *args],
                                env=dict(os.environ, VERIFY_RUI_CACHE=str(self.root)), text=True, capture_output=True,
                                timeout=20)
        self.assertEqual(result.returncode, 0 if success else 1, result)
        return json.loads(result.stdout.splitlines()[0]) if success else result


class RecordingTest(RecordedRun):
    def record(self, generation, screen):
        frame = dict(screen=screen, gen=generation, t_ns=generation * 10, cursor=[0, 0])
        return json.dumps(frame, ensure_ascii=False).encode() + b"\n"

    def test_independent_waits_catch_transient_markers_across_split_writes(self):
        late = self.record(4, "ready 🚀")
        split = late.index("🚀".encode()) + 1
        self.log.write_bytes(self.record(1, "ready") + self.record(2, "ready") + self.record(3, "ready exclude") + late[:5])
        first, second = self.module["FrameReader"](self.term), self.module["FrameReader"](self.term)
        self.assertEqual([f["gen"] for f in first.frames()], [1, 2, 3])
        self.assertEqual(next(second.frames())["gen"], 1)
        for chunk in (late[5:split], late[split:-1]):
            with self.log.open("ab") as log:
                log.write(chunk)
            self.assertEqual(list(first.frames()), [])
        with self.log.open("ab") as log:
            log.write(late[-1:] + self.record(5, "gone"))
        self.assertEqual([f["screen"] for f in first.frames()], ["ready 🚀", "gone"])
        self.assertEqual([f["gen"] for f in second.frames()], [2, 3, 4, 5])
        for after, expected in ((2, 4), (1, 2)):
            self.assertEqual(self.wait(after, "--marker", "ready", "--absent", "exclude")["gen"], expected)

    def test_wait_reads_the_last_commit_when_the_terminal_exits_during_a_scan(self):
        self.log.write_bytes(self.record(1, "open"))
        reader = self.module["FrameReader"](self.term)

        def received(frame):
            if frame["screen"] == "open":
                with self.log.open("ab") as log:
                    log.write(self.record(2, "received"))
                (self.term / "exit.json").write_text("{}")
            return frame["screen"] == "received"

        self.assertEqual(reader.wait(received, "reply", time.monotonic() + 5)["gen"], 2)

    def test_timeout_reports_last_complete_screen_and_rejects_malformed_complete_line(self):
        self.log.write_bytes(self.record(1, "last") + b'{"screen":')
        miss = self.wait(3, "--marker", "missing", "--timeout", "1", success=False)
        self.assertEqual(miss.stdout, "last\n")
        self.assertIn("timeout", miss.stderr)
        with self.log.open("ab") as log:
            log.write(b"\n")
        malformed = self.wait(3, "--marker", "missing", success=False)
        self.assertIn("frames.jsonl", malformed.stderr)
        self.assertNotIn("timeout", malformed.stderr)

    def test_grade_rejects_a_corrupt_record_before_the_last_complete_frame(self):
        self.log.write_bytes(self.record(1, "open") + b'{bad\n' + self.record(3, "ready") + b'{"gen":4}')
        with self.assertRaisesRegex(self.module["FrameFailure"], "frames.jsonl"):
            self.module["Grader"](self.run, self.module["FrameReader"](self.term), "a6hzpf", time.monotonic() + 5)

    def test_grade_keeps_first_matching_evidence_through_repaints_and_rechecks(self):
        self.log.write_bytes(self.record(1, "● Record thirty progress steps"))
        grader = self.module["Grader"](self.run, self.module["FrameReader"](self.term), "a6hzpf", time.monotonic() + 5)
        self.assertIsNone(grader.consent_shown()[1]["prompt_frame_gen"])
        with self.log.open("ab") as log:
            log.write(self.record(2, "● Record thirty progress steps") + self.record(3, "repaint"))
        self.assertEqual(grader.consent_shown()[1]["prompt_frame_gen"], 2)
        with self.log.open("ab") as log:
            log.write(self.record(4, "● Record thirty progress steps"))
        self.append(self.run.evidence / "provider.jsonl", {"kind": "consent-call", "n": 1})
        passed, facts = grader.consent_shown()
        self.assertTrue(passed, facts)
        self.assertEqual(facts["prompt_frame_gen"], 2)


class SubmissionTest(RecordedRun):
    def setUp(self):
        super().setUp()
        self.requests = self.run.home / ".config/rui/requests"
        self.requests.mkdir(parents=True)
        self.record = {"key": "new", "kind": "message", "session": "a6hzpf", "store": str(self.run.store),
                       "text": {"state": "value", "value": "hello physical"}}
        self.answer = 'Fixture answer 8: received "hello physical"'
        self.target = "a6hzpf"
        self.provider(7, "earlier", 7)

    def provider(self, n, text, received):
        from model_fixture import model_instructions
        prompt = model_instructions(store=self.run.store, session=self.target, model="gpt-5.5")
        body = self.run.evidence / "provider" / f"request-{n:04d}.json"
        body.parent.mkdir(exist_ok=True)
        body.write_text(json.dumps({"instructions": prompt}))
        self.append(self.run.evidence / "provider.jsonl", {"n": n, "t_ns": received, "kind": "echo", "user_text": text})

    def draw(self, gen, feed, draft="", *, late=False, caret=None, width=70, marker="", status=""):
        box = composer_drawing(width, draft.split("\n"), "model · low", status)
        if marker:
            start = (width - len(marker)) // 2
            box[0] = box[0][:start - 1] + " " + marker + " " + box[0][start + len(marker) + 1:]
        rows = feed.splitlines() + box
        if caret is None:
            caret = cell_width(draft.split("\n")[-1])
        self.append(self.root / "reply" if late else self.log, {
            "gen": gen, "t_ns": 10 * gen, "screen": "\n".join(rows), "cursor": [2 + caret, len(rows) - 2]})

    def enter(self, session="a6hzpf", *, received=None):
        grader = self.module["Grader"](self.run, self.module["FrameReader"](self.term), session, time.monotonic() + 5)
        when = grader.reader.last["t_ns"] + 1 if grader.reader.last else 1
        self.append(self.term / "input.jsonl", {"text": "\r", "hex": "0d", "t_ns": when})
        (self.root / "list").write_text('["old", "new"]')
        (self.requests / "new.json").write_text(json.dumps(self.record))
        text = self.record["text"]["value"]
        self.provider(8, text, when + 1 if received is None else received)
        observation = {"state": "completed", "kind": "message", "target": session, "result": {"status": "completed"},
                       "input": {"type": "text", "bytes": str(len(text.encode())),
                                 "sha256": self.module["content_digest"](text.encode())}}
        (self.root / "inspect").write_text(json.dumps({"key": "new", "observation": observation}))
        (self.root / "read-result").write_text(self.answer)
        return grader

    def test_repaint_cannot_confirm_a_receipt_before_the_draft_or_enter(self):
        text = "hello physical"
        (self.term / "term.json").write_text(json.dumps({"session": "approve"}))
        self.draw(3, "", text)
        self.enter(received=10)
        self.draw(4, text + "\n\n" + self.answer)
        (self.term / "exit.json").write_text("{}")
        path = self.run.evidence / "provider.jsonl"
        records = self.module["read_jsonl"](path)
        for when, passed in ((10, False), (30, False), (31, False), (32, True), (41, False)):
            with self.subTest(received=when):
                records[-1]["t_ns"] = when
                path.write_text("".join(json.dumps(record) + "\n" for record in records))
                proof = self.wait(3, "--submission", text, '["old"]', "1", success=passed)
                if passed:
                    self.assertEqual(proof["gen"], 4)

    def test_only_the_live_copy_of_a_turn_can_confirm_submission(self):
        self.draw(1, "", "hello physical")
        grader = self.enter()
        turn = "hello physical\n\n" + self.answer
        self.draw(2, turn, marker="↓")
        self.draw(3, turn, marker="↓ 12 new")
        self.draw(4, "↓ 12 new\n\n" + turn)
        (self.term / "exit.json").write_text("{}")
        passed, facts = grader.submit()
        self.assertTrue(passed, facts)
        self.assertEqual(facts["gen"], 4)

    def link_renderer(self):
        renderer = Path(os.environ["RUI_TEST_VERIFY_RENDER"]).resolve(strict=True)
        self.run.rui.with_name("rui-verify-render").symlink_to(renderer)

    @unittest.skipUnless(os.environ.get("RUI_TEST_VERIFY_RENDER"), "screen renderer not selected")
    def test_complete_draft_follows_visual_rows_at_each_width(self):
        self.link_renderer()
        text = "  hello\n\n" + "a" * 43 + " "
        wrapped = "  hello\n\n" + "a" * 40 + "\naaa "
        self.draw(1, "", wrapped, width=44, caret=3)
        self.draw(2, "", wrapped.replace("\n\n", "\n"), width=44)
        self.draw(3, "", wrapped, width=44)
        self.draw(4, "", text, width=78)
        (self.term / "exit.json").write_text("{}")
        self.assertEqual(self.wait(0, "--draft", text)["gen"], 3)
        self.assertEqual(self.wait(3, "--draft", text)["gen"], 4)

    @unittest.skipUnless(os.environ.get("RUI_TEST_VERIFY_RENDER"), "screen renderer not selected")
    def test_rendered_prompt_and_echo_both_require_their_own_content(self):
        self.link_renderer()
        text = "Fix `main.py`"
        self.record["text"]["value"] = text
        self.answer = 'Fixture answer 8: received "Fix `main.py`"'
        prompt = " " * 65 + "Fix main.py"
        reply = 'Fixture answer 8: received "Fix main.py"'
        self.draw(1, "", text, width=78)
        grader = self.enter()
        for gen, (sent, answer) in enumerate(((text, reply), (prompt, self.answer), (prompt, reply)), 2):
            self.draw(gen, "\n" + sent + "\n\n\n" + answer, width=78)
        (self.term / "exit.json").write_text("{}")
        passed, facts = grader.submit(text)
        self.assertTrue(passed, facts)
        self.assertEqual(facts["gen"], 4)

    def test_draft_wait_skips_identical_visible_rows_when_the_box_reports_hidden_lines(self):
        text = "four\nfive\nsix"
        for gen, label in enumerate(("↑ 3 more lines", "↓ 1 more line", "^ 2 - v 4 more lines"), 1):
            self.draw(gen, "", text, marker=label)
        self.draw(4, "↑ 3 more lines", text)
        (self.term / "exit.json").write_text("{}")
        self.assertEqual(self.wait(0, "--draft", text)["gen"], 4)
        (self.term / "term.json").write_text(json.dumps({"session": "approve"}))
        miss = self.wait(1, "--submission", text, '["old"]', "1", success=False)
        self.assertIn("complete draft", miss.stderr)

    def test_opening_notice_blocks_only_the_status_position(self):
        text = "Opening…"
        self.draw(1, "", text, status=text)
        self.draw(2, "", text, status="Opening...")
        self.draw(3, "", text)
        self.draw(4, text, "hello")
        (self.term / "exit.json").write_text("{}")
        self.assertEqual(self.wait(0, "--draft", text)["gen"], 3)
        self.assertEqual(self.wait(3, "--draft", "hello")["gen"], 4)

    def test_draft_distinguishes_placeholder_literal_and_padding_at_the_caret(self):
        self.draw(1, "", PLACEHOLDER, caret=0)
        self.draw(2, "", PLACEHOLDER)
        self.draw(3, "", "x ")
        self.draw(4, "", "x")
        self.draw(5, "", " ")
        self.draw(6, "", "")
        self.draw(7, "", "one\n\ntwo ")
        (self.term / "exit.json").write_text("{}")
        for after, draft, gen in ((0, "", 1), (0, PLACEHOLDER, 2), (0, "x ", 3), (0, "x", 4),
                                  (4, " ", 5), (4, "", 6), (4, "one\n\ntwo ", 7)):
            with self.subTest(after=after, draft=draft):
                self.assertEqual(self.wait(after, "--draft", draft)["gen"], gen)

    def test_draft_ignores_row_padding_but_preserves_indentation_blank_rows_and_the_end_caret(self):
        self.draw(1, "", "one\n\ntwo ")
        self.draw(2, "", "  one\ntwo ")
        self.draw(3, "", "  one\n\ntwo")
        self.draw(4, "", "  one\n\ntwo ")
        (self.term / "exit.json").write_text("{}")
        for text in ("  one\n\ntwo ", "  one \n\ntwo ", "  one\n \ntwo ", "  one  \n \ntwo "):
            with self.subTest(text=text):
                self.assertEqual(self.wait(0, "--draft", text)["gen"], 4)

    def test_submission_distinguishes_messages_with_the_same_visible_draft(self):
        text = "one \n \ntwo"
        visible = "one\n\ntwo"
        self.draw(1, "", visible)
        (self.term / "term.json").write_text(json.dumps({"session": "approve"}))
        self.record["text"]["value"] = text
        self.answer = 'Fixture answer 8: received "one \\n \\ntwo"'
        self.enter()
        self.draw(2, visible + "\n\n" + self.answer)
        (self.term / "exit.json").write_text("{}")
        proof = self.wait(1, "--submission", text, '["old"]', "1")
        self.assertEqual((proof["gen"], proof["provider"]), (2, [[8, text]]))
        mismatch = self.wait(1, "--submission", visible, '["old"]', "1", success=False)
        self.assertIn("expected a saved Message", mismatch.stderr)

    def test_empty_draft_skips_literal_at_home_and_hidden_caret(self):
        for gen, visible, placeholder in ((1, True, False), (2, False, True), (3, True, True)):
            self.append(self.log, {"gen": gen, "t_ns": gen, "cursor": [2, 1], "screen": COMPOSER,
                                   "visible": visible, "placeholder": placeholder})
        (self.term / "exit.json").write_text("{}")
        self.assertEqual(self.wait(0, "--draft", "")["gen"], 3)

    def test_draft_uses_normalized_text_and_terminal_cells_in_either_pane(self):
        (self.term / "exit.json").write_text("{}")
        for prefix, column in (("", 2), ("界" * 20 + "│", 43)):
            for typed, drawn, width in (("abc", "abc", 3), ("🚀", "🚀", 2), ("é", "é", 1), ("e\u0301", "é", 1)):
                with self.subTest(sidebar=bool(prefix), typed=typed):
                    screen = "\n".join(prefix + row for row in drawn_composer([drawn]))
                    self.log.unlink(missing_ok=True)
                    for gen, shift in enumerate((-1, 1, 0), 1):
                        self.append(self.log, {"gen": gen, "t_ns": gen, "screen": screen, "cursor": [column + width + shift, 1]})
                    self.assertEqual(self.wait(0, "--draft", typed)["gen"], 3)
                    self.assertEqual(self.wait(0, "--marker", typed)["gen"], 1)
                    if typed != drawn:
                        miss = self.wait(0, "--absent", typed, success=False)
                        self.assertIn("exited before", miss.stderr)

    def test_submission_timeout_names_the_message_and_the_expired_command(self):
        def expired_command(*args, timeout, log):
            raise subprocess.TimeoutExpired(["rui", *args], timeout)

        run = types.SimpleNamespace(rui_cmd=expired_command)
        before = self.module["SubmissionStart"](frozenset(), 0)
        with self.assertRaises(self.module["FrameFailure"]) as failure:
            self.module["wait_submission"](run, None, "a6hzpf", "hello physical", before, None, time.monotonic() + 30)
        self.assertIn("timeout", str(failure.exception))
        self.assertIn("new Message for a6hzpf", str(failure.exception))
        self.assertIn("request", str(failure.exception))
        self.assertIn("list", str(failure.exception))

    def test_evidence_timeout_names_the_wait_when_the_budget_expires_before_launch(self):
        expired = time.monotonic()
        with self.assertRaisesRegex(self.module["FrameFailure"], "timeout.*new Message.*deadline expired"):
            self.module["wait_evidence"](lambda: self.module["remaining"](expired), "new Message", expired + 30)

    def test_submission_timeout_reports_newest_complete_screen_and_any_record_error(self):
        (self.term / "term.json").write_text(json.dumps({"session": "approve"}))
        self.draw(1, "ready", "hello physical")
        with self.log.open("ab") as stream:
            stream.write(b"{bad\n")
        self.draw(3, "input rejected")
        with self.log.open("ab") as stream:
            stream.write(b'{"screen":"unfinished"}')
        miss = self.wait(1, "--submission", "hello physical", '["old"]', "1", "--timeout", "1", success=False)
        self.assertIn("timeout", miss.stderr)
        self.assertIn("new Message", miss.stderr)
        self.assertIn("frames.jsonl", miss.stderr)
        self.assertIn("input rejected", miss.stdout)
        self.assertNotIn("unfinished", miss.stdout)

    def test_draft_wait_ignores_history_and_the_manual_wait_uses_the_post_paste_mark(self):
        draft = "Investigate the failing test"
        text = draft + "line1\nline2"
        old = text + '\n\nFixture answer 7: received "earlier"'
        self.draw(1, old, "I")
        self.draw(2, old, draft)
        self.draw(3, old, text)
        self.assertEqual(self.wait(0, "--marker", draft, "--composer")["gen"], 1)
        self.assertEqual(self.wait(0, "--draft", draft)["gen"], 2)
        self.assertEqual(self.wait(2, "--draft", text)["gen"], 3)
        (self.term / "term.json").write_text(json.dumps({"session": "approve"}))
        self.record["text"]["value"] = text
        self.answer = 'Fixture answer 8: received "Investigate the failing testline1\\nline2"'
        self.enter()
        self.draw(4, old + "\n\n" + text)
        self.draw(5, text + "\n\n" + self.answer, late=True)
        self.draw(6, "repaint", late=True)
        proof = self.wait(3, "--submission", text, '["old"]', "1")
        self.assertEqual((proof["gen"], proof["provider"]), (5, [[8, text]]))
        earlier = self.wait(2, "--submission", text, '["old"]', "1", success=False)
        self.assertIn("complete draft", earlier.stderr)

    def test_submission_preserves_paragraph_breaks_and_requires_the_answer_next(self):
        text = "one\n\ntwo"
        self.record["text"]["value"] = text
        self.answer = 'Fixture answer 8: received "one\\n\\ntwo"'
        self.draw(1, "", text)
        grader = self.enter()
        self.draw(2, "one two\n\n" + self.answer)
        self.draw(3, text + "\n\nNot confirmed · ctrl+r retries original\n\n" + self.answer)
        self.draw(4, text + "\n\n" + self.answer)
        (self.term / "exit.json").write_text("{}")
        passed, facts = grader.submit(text)
        self.assertTrue(passed, facts)
        self.assertEqual(facts["gen"], 4)

    def test_lost_acknowledgement_needs_the_confirmed_turn_and_keeps_the_first_matching_frame(self):
        self.draw(1, "", "hello physical")
        grader = self.enter()
        self.draw(2, "hello physical\n\nNot confirmed · ctrl+r retries original\n\n" + self.answer)
        self.draw(3, "hello physical\n\n" + self.answer, late=True)
        self.draw(4, "repaint", late=True)
        for attempt in range(2):
            with self.subTest(attempt=attempt):
                passed, facts = grader.submit()
                self.assertTrue(passed, facts)
                self.assertEqual(facts["gen"], 3)
        (self.root / "list").write_text('["old", "new", "duplicate"]')
        self.assertFalse(grader.submit()[0])

    def test_submit_waits_for_both_the_answer_and_success_of_the_original_message(self):
        history = 'Fixture answer 7: received "earlier"'
        self.draw(1, history, "hello physical")
        grader = self.enter()
        (self.root / "processing").write_text(json.dumps({"key": "new", "observation": {
            "kind": "message", "target": "a6hzpf", "state": "processing"}, "other": "completed"}))
        self.draw(2, history + "\n\nhello physical")
        self.draw(3, "hello physical\n\n" + self.answer, late=True)
        passed, facts = grader.submit()
        self.assertTrue(passed, facts)
        self.assertTrue((self.root / "observed").exists())
        self.assertEqual(facts["gen"], 3)

    def test_repeated_realistic_reply_must_follow_the_new_input_in_the_chat(self):
        self.run.meta["answers"] = "realistic"
        self.answer = self.module["fixture_answer"]("hello tmux", 8, "realistic")
        self.target = self.record["session"] = "k7m2qx"
        self.record["text"]["value"] = "hello tmux"
        visible = self.answer.replace("`", "").replace("and the test", "and\n the test")
        prior = "hello tmux\n\n" + self.module["fixture_answer"]("hello tmux", 7, "realistic").replace("`", "")
        self.draw(1, prior)
        grader = self.enter("k7m2qx")
        self.draw(2, "hello tmux")
        self.draw(3, prior)
        self.draw(4, prior + "\n\nhello tmux\n\n" + visible, late=True)
        passed, facts = grader.tmux_submit()
        self.assertTrue(passed, facts)
        self.assertEqual(facts["gen"], 4)

    def test_repeated_answer_with_a_sidebar_and_trimmed_blank_rows(self):
        self.run.meta["answers"] = "realistic"
        self.answer = self.module["fixture_answer"]("hello physical", 8, "realistic")
        turn = "hello physical\n\n" + self.answer.replace("`", "")
        previous = self.module["fixture_answer"]("hello physical", 7, "realistic").replace("`", "")
        self.draw(1, "hello physical\n\n" + previous, "hello physical")
        grader = self.enter()
        sidebar = "│" + " " * 38 + "│"
        rows = (previous + "\n\n" + turn + "\n\n").splitlines() + drawn_composer([""], width=90)
        screen = "\n".join((sidebar + " " + row).rstrip() for row in rows)
        self.append(self.term / "frames.jsonl", {"gen": 2, "t_ns": 20, "screen": screen, "cursor": [43, len(rows) - 2]})
        (self.term / "exit.json").write_text("{}")
        passed, facts = grader.submit()
        self.assertTrue(passed, facts)
        self.assertEqual(facts["gen"], 2)

    def test_stale_echo_and_completed_request_without_displayed_result_do_not_pass(self):
        history = 'Fixture answer 7: received "hello physical"'
        self.draw(1, history, "hello physical")
        grader = self.enter()
        self.draw(2, history + "\n\nhello physical")
        self.draw(3, history + "\n\nhello physical\n\nFixture answer 8: received \"other\"")
        (self.term / "exit.json").write_text("{}")
        passed, facts = grader.submit()
        self.assertFalse(passed)
        self.assertIn("exited before reply", facts["error"])

    def test_submit_rejects_a_capture_for_another_session(self):
        self.record["session"] = "k7m2qx"
        grader = self.enter()
        self.draw(2, "hello physical\n\n" + self.answer)
        self.assertFalse(grader.submit()[0])

    def test_submit_rejects_provider_text_from_the_other_session(self):
        self.target = "k7m2qx"
        grader = self.enter()
        self.draw(2, "hello physical\n\n" + self.answer)
        self.assertFalse(grader.submit()[0])

    def test_submission_rejects_equal_length_substitution_in_the_store_alone(self):
        text = "input"
        self.record["text"]["value"] = text
        self.answer = 'Fixture answer 8: received "input"'
        self.draw(1, "", text)
        (self.term / "term.json").write_text(json.dumps({"session": "approve"}))
        self.enter()
        self.draw(2, text + "\n\n" + self.answer)
        (self.term / "exit.json").write_text("{}")
        args = (1, "--submission", text, '["old"]', "1")
        proof = self.wait(*args)
        self.assertEqual(proof["gen"], 2)
        self.assertEqual(proof["input"]["sha256"], "295e577a7a0c2608c470cb327496d5b7f60b8f53b5ebf48f6878d2cdd614e333")
        path = self.root / "inspect"
        inspected = json.loads(path.read_text())
        inspected["observation"]["input"]["sha256"] = self.module["content_digest"](b"other")
        path.write_text(json.dumps(inspected))
        self.assertIn("input", self.wait(*args, success=False).stderr)

    def test_submit_rejects_a_different_saved_result(self):
        grader = self.enter()
        self.draw(2, "hello physical\n\n" + self.answer)
        (self.root / "read-result").write_text("unrelated result")
        self.assertFalse(grader.submit()[0])

    def test_duplicate_while_waiting_for_the_display_invalidates_the_submission(self):
        grader = self.enter()
        self.append(self.root / "receipt", {"n": 9, "kind": "echo", "user_text": "hello physical"})
        self.draw(3, "hello physical\n\n" + self.answer, late=True)
        passed, facts = grader.submit()
        self.assertFalse(passed)
        self.assertIn("provider requests changed", facts["error"])


class ScrollTest(RecordedRun):
    def draw(self, gen, feed, scrolled=False):
        rows = drawn_composer([""], width=70)
        if scrolled:
            rows[0] = rows[0][:33] + " ↓ " + rows[0][36:]
        self.append(self.log, {"gen": gen, "t_ns": 10 * gen, "cursor": [2, 3],
                               "screen": "\n".join([*feed, *rows])})

    def send(self, when, data):
        self.append(self.term / "input.jsonl", {"t_ns": when, "hex": data.hex(), "text": data.decode()})

    def grader(self):
        return self.module["Grader"](self.run, self.module["FrameReader"](self.term), "a6hzpf", time.monotonic() + 5)

    def test_wheel_requires_reports_in_direction_and_order_around_changed_feed(self):
        up, down = b"\x1b[<64;12;5M", b"\x1b[<65;12;5M"
        for first, last, moved, sent, passed in (
                (up, down, True, 25, True), (b"\x1b[M`**", b"\x1b[Ma**", True, 25, True),
                (down, up, True, 25, False), (b"\x1b[A", b"\x1b[B", True, 25, False),
                (b"\x1b[<0;12;5M", down, True, 25, False), (up, down, False, 25, False),
                (up, down, True, 15, False), (up, b"", True, 25, False)):
            with self.subTest(first=first, last=last, moved=moved, sent=sent):
                self.draw(1, "BC")
                grade = self.grader()
                self.send(11, first[:3])
                self.send(12, first[3:])
                self.draw(2, "AB" if moved else "BC", True)
                self.send(sent, last)
                self.draw(3, "BC")
                self.draw(4, "CD")
                ok, facts = grade.tmux_wheel()
                self.assertEqual(ok, passed, facts)
                if passed:
                    self.assertEqual((facts["history_gen"], facts["live_gen"]), (2, 3))

    def test_plain_page_and_wheel_each_move_into_history_and_return(self):
        self.draw(1, "BC")
        keys = self.module["KEYS"]
        for i, (first, last, enter, leave) in enumerate(((keys["PgUp"] * 2, keys["Esc"], "pgup", "esc"),
                                                        (keys["SGRWheelUp"], keys["SGRWheelDown"], "wheel_up", "wheel_down"))):
            gen = 1 + 2 * i
            grade = self.grader()
            self.send(gen * 10 + 1, first)
            self.draw(gen + 1, "AB", True)
            ok, facts = getattr(grade, enter)()
            self.assertTrue(ok, facts)
            grade = self.grader()
            self.send(gen * 10 + 11, last)
            self.draw(gen + 2, "BC")
            ok, facts = getattr(grade, leave)()
            self.assertTrue(ok, facts)
        grade = self.grader()
        self.send(51, keys["Down"])
        self.draw(6, "BC")
        self.assertFalse(grade.wheel_down()[0])


class CleanupTest(unittest.TestCase):
    def setUp(self):
        self.module = runpy.run_path(str(SCRIPT))
        self.cache = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.root = self.cache / "runs" / f"run-abcdefg-{os.getpid()}"
        self.evidence = self.root / "evidence"
        self.evidence.mkdir(parents=True)
        self.scratch = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="vr.", dir=self.module["SCRATCH_PARENT"])))
        for name in ("home", "project", "store"):
            (self.scratch / name).mkdir(parents=True)
        self.capture = self.scratch / "home/capture"
        self.capture.write_text("saved request")
        self.args = types.SimpleNamespace(run=self.root, no_export=False, sha="abcdefg", keep=False)
        binary = self.cache / "rui"
        binary.write_text("""#!/bin/sh
case "$1 $2" in
    'request list')
        if [ "$FAIL" = parse ]; then echo invalid; else echo '["one", "two"]'; fi ;;
    'request inspect')
        if [ "$FAIL" = request ] && [ "$6" = one ]; then exit 9; fi
        cat "$HOME/capture" ;;
    'session inspect')
        [ "$5" = --session ] && [ "$7" = --profile ] || exit 2
        [ "$FAIL" != session ] || exit 9
        printf '{"session":{"reference":"%s"},"profile":"%s"}' "$6" "$8" ;;
    'session list') echo '[]' ;;
    'host status')
        if [ -f "$HOME/stopped" ]; then echo '{"status":"unavailable"}'
        elif [ "$FAIL" = ownership ]; then echo '{"status":"owned_unavailable"}'
        elif [ "$FAIL" = invalid ]; then echo '[]'
        else echo '{"status":"ready","instance":"current"}'; fi ;;
    'host pause')
        [ ! -f "$HOME/stopped" ] || exit 6
        if [ "$FAIL" = pause ]; then echo 'pause refused' >&2; exit 6; fi
        if [ "$FAIL" = held ]; then
            echo 'still holds this Store' >&2
            echo '{"status":"acknowledged","instance":"current","retirement":"unconfirmed"}'
        else
            touch "$HOME/stopped"
            echo '{"status":"acknowledged","instance":"current","retirement":"confirmed"}'
        fi ;;
    *) exit 64 ;;
esac
""")
        binary.chmod(0o700)
        self.meta = dict(scratch=str(self.scratch), home=str(self.scratch / "home"), store=str(self.scratch / "store"),
                         project=str(self.scratch / "project"), binary=str(binary), sha=self.args.sha,
                         binary_sha256="synthetic", sessions={"demo": "k7m2qx", "approve": "a6hzpf"})
        (self.root / "run.json").write_text(json.dumps(self.meta))
        self.env = dict(os.environ, VERIFY_RUI_CACHE=str(self.cache))
        self.output = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.errors = self.enterContext(contextlib.redirect_stderr(io.StringIO()))

    def test_evidence_counts_only_complete_recorded_frames(self):
        log = self.evidence / "terms/demo/frames.jsonl"
        log.parent.mkdir(parents=True)
        log.write_bytes(b'{"gen":1}\n\n{"gen":2}\n{"gen":3}')
        self.module["cmd_evidence"](self.args)
        summary = json.loads((self.evidence / "summary.json").read_text())
        self.assertEqual(summary["terms"]["demo"]["frames"], 2)
        log.write_bytes(b'{"gen":1}\n{bad\n{"gen":3}\n')
        with self.assertRaises(SystemExit) as failure:
            self.module["cmd_evidence"](self.args)
        self.assertEqual(failure.exception.code, 1)
        self.assertIn("frames.jsonl", self.errors.getvalue())

    def test_evidence_saves_a_distinct_full_report_for_each_registered_session(self):
        sessions = {"Other": "c05f9p"}
        self.meta.update(no_sessions=True, sessions=sessions)
        (self.root / "run.json").write_text(json.dumps(self.meta))
        self.module["cmd_evidence"](self.args)
        out = self.evidence / "export"
        original, = out.glob("*-inspect.json")

        sessions.update({"other": "jm15ge", "Agent name": "tz05sr", "agent name": "j375n3", "../escape": "5amfa2",
                         "a/b": "y85vcz", "a_b": "p8age3", "@612f62": "q4tnkc", "é" * 50: "my0qnp"})
        (self.root / "run.json").write_text(json.dumps(self.meta))
        self.module["cmd_evidence"](self.args)
        reports = {path.stem: json.loads(path.read_text()) for path in out.glob("*-inspect.json")}
        self.assertEqual(reports[original.stem]["session"]["reference"], sessions["Other"])
        self.assertCountEqual([(r["session"]["reference"], r["profile"]) for r in reports.values()],
                              [(sid, "full") for sid in sessions.values()])
        self.assertEqual(len({name.casefold() for name in reports}), len(sessions))
        for label in ("other", "agent name", "a_b"):
            self.assertEqual(reports[f"{label}-inspect"]["session"]["reference"], sessions[label])
        summary = json.loads((self.evidence / "summary.json").read_text())
        self.assertEqual(summary["exports_rc"], {"request-list": 0, "sessions": 0, **dict.fromkeys(reports, 0)})

    def test_evidence_includes_sessions_added_to_the_default_cast(self):
        self.meta["sessions"]["other"] = "jm15ge"
        (self.root / "run.json").write_text(json.dumps(self.meta))
        self.module["cmd_evidence"](self.args)
        commands = self.module["read_jsonl"](self.evidence / "commands.jsonl")
        self.assertCountEqual([c["argv"][5:] for c in commands if c["argv"][1:3] == ["session", "inspect"]],
                              [["--session", sid, "--profile", "full"] for sid in self.meta["sessions"].values()])

    def test_evidence_reports_incomplete_exports_and_keeps_inspection_results(self):
        for failure in ("request", "session", "parse", "none", "empty"):
            with self.subTest(failure=failure):
                self.meta["frame_env"] = {"FAIL": failure}
                if failure == "empty":
                    self.meta.update(no_sessions=True, sessions={})
                (self.root / "run.json").write_text(json.dumps(self.meta))
                if failure in ("none", "empty"):
                    self.module["cmd_evidence"](self.args)
                else:
                    with self.assertRaises(SystemExit) as error:
                        self.module["cmd_evidence"](self.args)
                    self.assertNotEqual(error.exception.code, 0)
                summary = json.loads((self.evidence / "summary.json").read_text())
                if failure == "parse":
                    self.assertIn("error", summary["captures"][0])
                else:
                    self.assertEqual([c["inspect_rc"] for c in summary["captures"]], [9 if failure == "request" else 0, 0])
                if failure == "empty":
                    self.assertEqual(summary["exports_rc"], {"request-list": 0, "sessions": 0})
                else:
                    for name in ("demo-inspect", "approve-inspect"):
                        self.assertEqual(summary["exports_rc"][name], 9 if failure == "session" else 0)

    def test_cleanup_keeps_scratch_until_the_session_registry_is_recorded(self):
        self.meta.pop("sessions")
        self.meta["no_sessions"] = True
        for recorded in (False, True):
            if recorded:
                self.meta["sessions"] = {}
            (self.root / "run.json").write_text(json.dumps(self.meta))
            with self.assertRaises(SystemExit) as status:
                self.module["cmd_cleanup"](self.args)
            self.assertEqual(status.exception.code, 0 if recorded else 1)
            summary = json.loads((self.evidence / "summary.json").read_text())
            self.assertEqual(bool(summary.get("registry_error")), not recorded)
            self.assertEqual(summary["exports_rc"], {"request-list": 0, "sessions": 0})
            self.assertEqual([c["inspect_rc"] for c in summary["captures"]], [0, 0])
            report = self.module["read_jsonl"](self.root / "cleanup.jsonl")[-1]
            self.assertEqual(report["export"], "succeeded" if recorded else "failed")
            self.assertEqual(report["teardown"], "succeeded")
            self.assertEqual(self.capture.exists(), not recorded)

    def export_with_timeout(self, resource, target):
        class StalledRun(self.module["Run"]):
            def rui_cmd(self, *argv, **kwargs):
                if argv[:2] == (resource, "inspect") and target in argv:
                    command = [str(self.rui), *map(str, argv)]
                    raise subprocess.TimeoutExpired(command, 1, output=b"partial", stderr=b"diagnostic")
                return super().rui_cmd(*argv, **kwargs)

        with self.assertRaises(SystemExit) as status:
            self.module["export_evidence"](StalledRun(self.root))
        self.assertEqual(status.exception.code, 1)
        commands = self.module["read_jsonl"](self.evidence / "commands.jsonl")
        self.assertEqual([c["rc"] for c in commands if target in c["argv"]], [124])
        return json.loads((self.evidence / "summary.json").read_text())

    def test_evidence_keeps_other_reports_and_requests_after_a_session_timeout(self):
        self.meta["sessions"] = {"other": "jm15ge", **self.meta["sessions"]}
        (self.root / "run.json").write_text(json.dumps(self.meta))
        summary = self.export_with_timeout("session", "jm15ge")
        out = self.evidence / "export"
        self.assertEqual(summary["exports_rc"]["other-inspect"], 124)
        self.assertEqual((out / "other-inspect.json").read_text(), "partial")
        diagnostic = out / "other-inspect.stderr"
        self.assertIn("diagnostic", diagnostic.read_text())
        self.assertIn("timed out", diagnostic.read_text())
        for label in ("demo", "approve"):
            self.assertEqual(summary["exports_rc"][f"{label}-inspect"], 0)
            report = json.loads((out / f"{label}-inspect.json").read_text())
            self.assertEqual((report["session"]["reference"], report["profile"]), (self.meta["sessions"][label], "full"))
        self.assertEqual([(c["key"], c["inspect_rc"]) for c in summary["captures"]], [("one", 0), ("two", 0)])
        for key in ("one", "two"):
            self.assertEqual((out / f"request-{key}.json").read_text(), "saved request")
        self.module["cmd_evidence"](self.args)
        self.assertFalse(diagnostic.exists())
        self.assertEqual(json.loads((out / "other-inspect.json").read_text())["session"]["reference"], "jm15ge")

    def test_evidence_keeps_later_captures_after_a_request_timeout(self):
        summary = self.export_with_timeout("request", "one")
        self.assertEqual([(c["key"], c["inspect_rc"]) for c in summary["captures"]], [("one", 124), ("two", 0)])
        out = self.evidence / "export"
        self.assertIn("timed out", (out / "request-one.json").read_text())
        self.assertEqual((out / "request-two.json").read_text(), "saved request")

    def test_cleanup_stops_the_fixture_and_keeps_captures_until_export_succeeds(self):
        def child(*argv, **kwargs):
            if rc == "timeout":
                raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
            if rc:
                return subprocess.CompletedProcess(argv, rc, "", "refused")
            return self.module["verify_child"](*argv, **kwargs)

        with subprocess.Popen(["sleep", "60"]) as fixture:
            self.module["Run"](self.root).own("fixture", fixture.pid)
            try:
                for rc in (7, "timeout", 0):
                    with self.assertRaises(SystemExit) as status:
                        self.module["cmd_cleanup"](self.args, verify=child)
                    self.assertIsNotNone(fixture.poll())
                    self.assertEqual(bool(status.exception.code), bool(rc))
                    self.assertEqual(self.scratch.exists(), bool(rc))
                    self.assertEqual((self.capture if rc else self.evidence / "export/request-one.json").read_text(), "saved request")
                    last = (self.root / "cleanup.jsonl").read_text().splitlines()[-1]
                    report = json.loads(last)
                    self.assertEqual(report["export"], "failed" if rc else "succeeded")
                    self.assertEqual(report["teardown"], "succeeded")
                    if rc:
                        self.assertNotIn("exported evidence", self.output.getvalue())
                        self.assertIn("refused" if rc == 7 else "TimeoutExpired", last)
            finally:
                if fixture.poll() is None:
                    fixture.terminate()

    def test_cleanup_of_a_stopped_frame_removes_scratch(self):
        self.module["frame_steps"](self.module["Run"](self.root), types.SimpleNamespace(status=None), [{"host": "pause"}])
        self.assertFalse(self.module["frame_cleanup_failed"](self.root))
        self.assertFalse(self.scratch.exists())

    def test_cleanup_can_skip_export_after_saving_a_failed_capture(self):
        self.meta["frame_env"] = {"FAIL": "request"}
        (self.root / "run.json").write_text(json.dumps(self.meta))
        with self.assertRaises(SystemExit) as status:
            self.module["cmd_cleanup"](self.args)
        self.assertEqual(status.exception.code, 1)
        self.assertEqual(self.capture.read_text(), "saved request")
        self.args.no_export = True
        with self.assertRaises(SystemExit) as retry:
            self.module["cmd_cleanup"](self.args)
        self.assertEqual(retry.exception.code, 0)
        self.assertFalse(self.scratch.exists())
        first, second = self.module["read_jsonl"](self.root / "cleanup.jsonl")
        self.assertEqual((first["export"], first["retirement"]), ("failed", "confirmed"))
        self.assertEqual((second["export"], second["retirement"]), ("skipped", "already-unavailable"))

    def test_cleanup_keeps_captures_until_store_retirement_is_confirmed(self):
        for failure, detail in (("held", "still holds this Store"), ("ownership", "owned_unavailable"), ("invalid", "status")):
            with self.subTest(failure=failure):
                self.meta["frame_env"] = {"FAIL": failure}
                (self.root / "run.json").write_text(json.dumps(self.meta))
                with self.assertRaises(SystemExit) as status:
                    self.module["cmd_cleanup"](self.args)
                self.assertEqual(status.exception.code, 1)
                self.assertEqual(self.capture.read_text(), "saved request")
                summary = json.loads(self.output.getvalue().splitlines()[-1])
                self.assertEqual(summary["export"], "succeeded")
                self.assertEqual(summary["retirement"], "unconfirmed")
                self.assertEqual(summary["teardown"], "failed")
                self.assertIn(detail, self.errors.getvalue())

    def test_cleanup_reports_failed_host_pause_even_without_survivors(self):
        self.args.no_export = True
        self.meta["frame_env"] = {"FAIL": "pause"}
        (self.root / "run.json").write_text(json.dumps(self.meta))
        with self.assertRaises(SystemExit) as status:
            self.module["cmd_cleanup"](self.args)
        self.assertNotEqual(status.exception.code, 0)
        summary = json.loads(self.output.getvalue().splitlines()[-1])
        self.assertIn("pause refused", self.errors.getvalue())
        self.assertEqual(summary["export"], "skipped")
        self.assertEqual(summary["teardown"], "failed")
        listing = subprocess.check_output([sys.executable, SCRIPT, "list"], text=True, env=self.env)
        self.assertIn("cleanup failed", listing)

    def test_physical_launch_uses_the_allocated_approve_session(self):
        class LaunchObserved(Exception):
            pass

        def child(*argv, **kwargs):
            if argv[0] == "term":
                session = argv[argv.index("--session") + 1]
                self.assertEqual(self.module["session_argv"](self.module["Run"](self.root), session)[-1], "a6hzpf")
                raise LaunchObserved
            return subprocess.CompletedProcess(argv, 0, str(self.root), "")

        def launch(app, script):
            self.assertEqual(app, "test")
            self.assertTrue(script.read_text().rstrip().endswith(" a6hzpf"))
            raise LaunchObserved

        self.args.app = "test"
        self.args.keep = self.args.no_tmux = True
        for self.args.smoke, self.args.rehearse in ((True, False), (False, False), (False, True)):
            with self.subTest(smoke=self.args.smoke, rehearse=self.args.rehearse):
                with self.assertRaises(LaunchObserved):
                    self.module["cmd_physical"](self.args, verify=child, launch=launch)
                (self.evidence / "physical").rename(self.evidence / f"physical-{self.args.smoke}-{self.args.rehearse}")
                if not self.args.rehearse:
                    term = self.evidence / "terms/phys"
                    argv = json.loads((term / "term.json").read_text())["argv"]
                    term.rename(term.with_name(f"gui-{self.args.smoke}"))
                    self.assertEqual(argv[-1], "a6hzpf")

    def test_rehearsal_reports_cleanup_failure_even_after_all_steps_pass(self):
        def child(*argv, **kwargs):
            if argv[0] == "cleanup":
                return subprocess.CompletedProcess(argv, 8, "", "teardown refused")
            return subprocess.CompletedProcess(argv, 0, str(self.root), "")

        self.args.rehearse = self.args.no_tmux = True
        self.args.smoke = False
        self.args.app = "test"
        with self.assertRaises(SystemExit) as status:
            self.module["cmd_physical"](self.args, verify=child, physical_steps=[])
        self.assertNotEqual(status.exception.code, 0)
        self.assertNotIn("cleaned up", self.output.getvalue())
        self.assertIn("teardown refused", self.errors.getvalue())
        result = json.loads((self.evidence / "physical/result.json").read_text())
        self.assertEqual(result["verdict"], "REHEARSAL-ISSUES")

    def test_frame_setup_error_survives_cleanup_failure(self):
        self.meta["frame_env"] = {"FAIL": "pause"}
        (self.root / "run.json").write_text(json.dumps(self.meta))
        scenario = """
import os, runpy, sys, types
from pathlib import Path
module = runpy.run_path(sys.argv[1])
root = Path(sys.argv[2])
root.rename(root.with_name(f"run-aaaaaaa-{os.getpid()}"))
with module["frame_run"](types.SimpleNamespace(sha="a" * 40, keep=False), {}, []):
    raise AssertionError("no build installed")
"""
        result = subprocess.run([sys.executable, "-c", scenario, SCRIPT, self.root], env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("no build", result.stderr)
        self.assertRegex(result.stderr, r"cleanup.*exit 1")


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

    def test_tool_image_state_seeds_its_picture_and_opens_the_read_row(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        state = {entry["name"]: entry for entry in scenario["states"]}["chat-tool-image"]
        self.assertEqual(state["cast"][0]["image"], "design/checkout.png")
        self.assertEqual(state["cast"][0]["mode"], "bypass")
        self.assertIn({"mouse": {"at": "✓ Read an image", "do": "click"}}, state["steps"])
        for image, message in (("/etc/checkout.png", "relative"), ("design/../../checkout.png", "relative")):
            data = self.scenario()
            data["states"][1]["cast"][0]["image"] = image
            with self.assertRaisesRegex(ValueError, message):
                self.helper["validate_scenario"](data)

    def test_creator_cast_and_viewport_assertions_validate_before_launch(self):
        data = {"active_capacity": 4, "sizes": ["140x40", "46x30"], "states": [{
            "name": "creator", "open": "overview", "full_overview": True,
            "cast": [
                {"label": "Root", "workspace": "code/rui", "mode": "bypass", "tools": "start_agent,shell", "messages": ["root"]},
                {"label": "Child", "workspace": "code/rui", "mode": "ask", "creator": "Root", "attached": False, "messages": ["child"]},
            ],
            "steps": [{"select_row": "Root"}, {"keys": ["Left"]},
                      {"birth": {"label": "New", "creator": "Root", "attached": True, "mode": "bypass", "messages": ["new"]}}],
            "expect_viewport": {"140x40": {"expect": ["Root", "Child"]}, "46x30": {"expect": ["Root"]}},
            "comparison": {"before": {"expect": ["Root"], "expect_viewport": {}}},
        }]}
        validate = self.helper["validate_scenario"]
        normalized = validate(data)
        self.assertEqual(normalized["active_capacity"], 4)
        self.assertEqual(self.helper["frame_viewport_state"](normalized["states"][0], 46, 30)["expect"], ["Root"])
        for change, message in (
                (lambda d: d.update(active_capacity=0), "active_capacity"),
                (lambda d: d["states"][0]["cast"][1].update(creator="Missing"), "earlier cast"),
                (lambda d: d["states"][0]["cast"][1].update(sender="Root"), "exclusive"),
                (lambda d: d["states"][0].update(expect_viewport={"wrong": {"expect": ["x"]}}), "viewport")):
            invalid = copy.deepcopy(data)
            change(invalid)
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                validate(invalid)
        self.assertEqual(validate(self.scenario()).get("active_capacity", 2), 2)

    def test_full_overview_rejects_blank_wide_chat_and_selects_drawn_row(self):
        is_overview = self.helper["is_full_overview"]
        split = committed("Chats  Archived".ljust(40) + "│ chat\n Root\nSettings", columns=140)
        self.assertFalse(is_overview(split))
        full = committed("Chats  Archived".ljust(41) + " \n Root\nSettings", columns=140)
        self.assertTrue(is_overview(full))
        captured = []
        def painted(selected, bold):
            rows = ["   Chats  Archived", " Root"]
            def cell(data, row):
                tinted = row == 1 and selected
                return types.SimpleNamespace(data=data, bold=row == 1 and bold, bg=(1, 2, 3) if tinted else None, reverse=False, underline=0)
            cells = [[cell(data, row) for data in text] for row, text in enumerate(rows)]
            return types.SimpleNamespace(completed="\n".join(rows), completed_cells=cells,
                                         style=lambda text: cells[1][1] if text == "Root" else None)
        self.assertFalse(self.helper["overview_selected"](painted(False, True), "Root"))
        capture = painted(True, False)
        terminal = types.SimpleNamespace(frame=full, status=None, write=captured.append,
                                         wait=lambda predicate, *_a, **_k: self.assertTrue(predicate(capture)))
        self.helper["frame_steps"](None, terminal, [{"select_row": "Root"}])
        keys = self.helper["KEYS"]
        self.assertEqual(captured, [keys["Home"] + keys["S-Down"] * 2])
        gap = committed("Chats  Archived\n│    │\n│ Root │\nSettings", columns=140)
        terminal.frame = gap
        self.helper["frame_steps"](None, terminal, [{"select_row": "Root"}])
        self.assertEqual(captured[-1], keys["Home"] + keys["S-Down"] * 2)
        terminal.frame = committed("Chats  Archived\n↑ 1 needs you\n Root\nSettings", columns=140)
        with self.assertRaisesRegex(self.helper["FrameFailure"], "scrolled"):
            self.helper["frame_steps"](None, terminal, [{"select_row": "Root"}])

    def test_full_overview_is_required_at_readiness_and_capture(self):
        state = {"name": "fold", "full_overview": True, "expect": ["Root"]}
        full = committed("Chats  Archived".ljust(41) + " \n Root\nSettings", columns=140)
        for separator in ("│", "|"):
            split = committed("Chats  Archived".ljust(40) + separator + " chat\n Root\nSettings", columns=140)
            observed = []
            def wait(predicate, *_args, **_kwargs):
                for frame in (split, full):
                    observed.append(predicate(types.SimpleNamespace(frame=frame, completed=frame.text)))
            terminal = types.SimpleNamespace(frame=split, wait=wait)
            self.helper["frame_ready"](terminal, state)
            self.assertEqual(observed, [False, True])
            run = types.SimpleNamespace(meta={"sha": "a" * 40, "sessions": {}})
            with tempfile.TemporaryDirectory() as temp:
                record = self.helper["frame_capture"](run, terminal.frame, Path(temp), state, (140, 40), None)
            self.assertFalse(record["ok"])
            self.assertEqual(record["reason"], "state left full overview before capture")

    def test_mermaid_frame_requires_an_image_at_readiness_and_capture(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        state = next(entry for entry in scenario["states"] if entry["name"] == "mermaid-labels")
        pending = committed("Diagram complete.")
        graphics = KittyGraphics()
        graphics.command("f=100,i=1", "QUJD", Cursor(0, 0))
        graphics.command("a=p,i=1,c=6,r=3", "", Cursor(0, 1))
        ready = pending._replace(images=graphics.shown())

        def wait(predicate, *_args, **_kwargs):
            self.assertFalse(predicate(types.SimpleNamespace(frame=pending, completed=pending.text)))
            self.assertTrue(predicate(types.SimpleNamespace(frame=ready, completed=ready.text)))

        terminal = types.SimpleNamespace(wait=wait, frame=pending)
        self.helper["frame_ready"](terminal, state)
        run = types.SimpleNamespace(meta={"sha": "a" * 40})
        for frame in (pending, ready):
            with self.subTest(images=len(frame.images)), tempfile.TemporaryDirectory() as temp:
                captured = self.helper["frame_capture"](run, frame, Path(temp), state, (100, 20), None)
                self.assertEqual(captured["ok"], bool(frame.images))

    def test_creator_tree_nesting_is_indent_only_in_overview_and_sidebar(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("creator-tree.json"))
        frames = {
            "tree-unicode": (
                "╭──── Chats  Archived ────╮\n│     Tree root ▾ 10      │\n"
                "│       Attached worker  │\n╰──── Settings ──────────╯",
                "│     Tree root ▾ 10      │\n│   │ ╰ Attached worker  │",
                "│     Tree root ▾ 10      │\n│     ● Attached worker  │",
            ),
            "tree-ascii": ("|     Tree root v 10   |\n|       Attached worker  |", "|   | ` Attached worker  |", "|     * Attached worker  |"),
            "sidebar-unicode": ("│     Tree root\n│       Attached worker", "│   │ ╰ Attached worker", "│     ● Attached worker"),
            "sidebar-ascii": ("|     Tree root\n|       Attached worker", "|   | ` Attached worker", "|     * Attached worker"),
        }
        for name, (indented, guided, mark_left_behind) in frames.items():
            state = next(item for item in scenario["states"] if item["name"] == name)
            wide = self.helper["frame_viewport_state"](state, 140, 40)
            self.assertTrue(wide["expect_regex"], name)
            for pattern in wide["expect_regex"]:
                self.assertRegex(indented, pattern, name)
                self.assertNotRegex(guided, pattern, name)
                self.assertNotRegex(mark_left_behind, pattern, name)
            if name == "tree-unicode":
                failure = self.helper["frame_row_failure"]
                self.assertIsNone(failure(wide, indented))
                for connector in ("│", "╰"):
                    with self.subTest(connector=connector):
                        guided_root = indented.replace("     Tree root", f"   {connector} Tree root")
                        self.assertIn("unexpected row matching", failure(wide, guided_root) or "")

    def test_edge_open_finishes_in_chat_only_on_the_new_version(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("creator-tree.json"))
        for name in ("edge-open-unicode", "edge-open-ascii"):
            state = next(item for item in scenario["states"] if item["name"] == name)
            self.assertTrue(state["full_overview"])
            self.assertFalse(state["final_full_overview"])
            before = {**state, **state["comparison"]["before"]}
            self.assertTrue(before["final_full_overview"])
            self.assertIn("Allow once", state["expect"])
            narrow = self.helper["frame_viewport_state"](state, 46, 30)
            self.assertEqual(narrow["expect_regex"], [])
            self.assertEqual(narrow["expect"], ["Allow once", "Deny"])
            self.assertIn("Opening", narrow["absent"])
            self.assertEqual(before["expect_viewport"], {})
            split = committed("Chats  Archived".ljust(40) + "│ chat\nQuestion leaf\nAllow once\nSettings", columns=140)
            outcomes = []
            terminal = types.SimpleNamespace(frame=split, wait=lambda predicate, *_a, **_k:
                outcomes.append(predicate(types.SimpleNamespace(frame=split, completed=split.text))))
            self.helper["frame_ready"](terminal, state)
            self.helper["frame_ready"](terminal, before)
            self.assertEqual(outcomes, [True, False])
            run = types.SimpleNamespace(meta={"sha": "a" * 40, "sessions": {}})
            with tempfile.TemporaryDirectory() as temp:
                after_capture = self.helper["frame_capture"](run, terminal.frame, Path(temp), state, (140, 40), None)
                before_capture = self.helper["frame_capture"](run, terminal.frame, Path(temp), before, (140, 40), None)
            self.assertTrue(after_capture["ok"])
            self.assertEqual(before_capture["reason"], "state left full overview before capture")

    def test_host_suspension_validates_actions_and_lifetime(self):
        for steps in ([{"host": "suspend"}], [{"host": "suspend"}, {"host": "resume"}],
                      [{"host": "suspend"}, {"host": "resume"}, {"host": "pause"}]):
            data = self.scenario()
            data["states"][0].update(steps=steps, expect=[])
            self.helper["validate_scenario"](data)
        for steps in ([{"host": "resume"}], [{"host": "suspend"}, {"host": "suspend"}],
                      [{"host": "suspend"}, {"host": "pause"}], [{"host": "suspend"}, {"host": "start"}]):
            data = self.scenario()
            data["states"][0].update(steps=steps, expect=[])
            with self.assertRaisesRegex(ValueError, "Host"):
                self.helper["validate_scenario"](data)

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

    def test_empty_composer_wait_with_clipped_split_rule(self):
        for bar, rule in (("│", "─"), ("|", "-")):
            for draft in ("", "retained | draft"):
                box = drawn_composer([draft], rule=rule)
                text = "\n".join(("witness" if index == 0 else "").ljust(40) + bar + " " + row for index, row in enumerate(box))
                frame = committed(text)._replace(cursor=Cursor(42 + len(draft), 1), visible=True)
                outcomes = []
                terminal = types.SimpleNamespace(wait=lambda predicate, *_args: outcomes.append(
                    predicate(types.SimpleNamespace(completed=frame.text, frame=frame))))
                with self.subTest(bar=bar, draft=draft):
                    self.helper["frame_wait"](None, terminal, "witness", empty_composer=True)
                    self.assertEqual(outcomes, [not draft])

    def test_empty_composer_wait_rejects_pre_enter_draft_and_accepts_feed_message(self):
        wait = self.helper["frame_wait"]
        drafted = "\n".join(drawn_composer(["witness"]))
        sent = "witness\n" + "\n".join(drawn_composer([""]))
        samples = [committed(drafted)._replace(cursor=Cursor(7, 1), visible=True),
                   committed(sent)._replace(cursor=Cursor(0, 2), visible=True),
                   committed(sent)._replace(cursor=Cursor(0, 2), visible=False)]
        outcomes = []
        terminal = types.SimpleNamespace(wait=lambda predicate, *_args: outcomes.extend(
            predicate(types.SimpleNamespace(completed=frame.text, frame=frame)) for frame in samples))
        wait(None, terminal, "witness", empty_composer=True)
        self.assertEqual(outcomes, [False, True, False])
        data = self.scenario()
        data["states"][0].update(steps=[{"wait": "witness", "empty_composer": True}])
        self.helper["validate_scenario"](data)
        for step in ({"gone": "witness", "empty_composer": True}, {"wait": "witness", "empty_composer": 1}):
            data["states"][0].update(steps=[step], expect=[])
            with self.assertRaisesRegex(ValueError, "empty_composer"):
                self.helper["validate_scenario"](data)

    def test_frame_glyph_owner_accepts_legacy_rule_and_ascii_in_both_layouts(self):
        from terminal_screen import DIVIDER_GLYPHS, RULE_GLYPHS
        wait = self.helper["frame_wait"]
        ready = self.helper["frame_chat_ready"]
        for rule, divider in zip(RULE_GLYPHS, DIVIDER_GLYPHS):
            for split in (False, True):
                prefix = "sidebar".ljust(40) + divider + " " if split else ""
                samples = ["\n".join(prefix + line for line in ["witness", *drawn_composer([draft], rule=rule)])
                           for draft in ("", "draft")]
                frames = [committed(text)._replace(cursor=Cursor(len(prefix), 2), visible=True) for text in samples]
                outcomes = []
                terminal = types.SimpleNamespace(wait=lambda predicate, *_args: outcomes.extend(
                    predicate(types.SimpleNamespace(completed=frame.text, frame=frame)) for frame in frames))
                with self.subTest(rule=rule, divider=divider, split=split):
                    wait(None, terminal, "witness", empty_composer=True)
                    self.assertEqual(outcomes, [True, False])
                    chat = "\n".join(prefix + line for line in ["witness", *drawn_composer(["What shall we work on?"], rule=rule)])
                    self.assertTrue(ready(chat, "witness", empty=True))
                    self.assertFalse(ready(chat.replace("What shall we work on?", "draft".ljust(22)), empty=True))

    def test_dim_expectations_validate_and_assert_saved_cells_not_text_alone(self):
        for value in (None, {}, [{"text": "", "dim": True}], [{"text": "Row", "dim": 1}],
                      [{"text": "Row", "dim": True, "min_columns": False}],
                      [{"text": "Row", "dim": True, "unknown": 1}]):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "expect_dim"):
                data = self.scenario()
                data["states"][0]["expect_dim"] = value
                self.helper["validate_scenario"](data)
        for dim in (False, True):
            state = {"name": "dim-row", "steps": [], "expect": "Row",
                     "expect_dim": [{"text": "Row", "dim": dim}]}
            for drawn in (False, True):
                frame = committed("Row")
                frame = frame._replace(cells=tuple(tuple(cell._replace(faint=drawn) for cell in row)
                                                  for row in frame.cells))
                with self.subTest(want=dim, drawn=drawn), tempfile.TemporaryDirectory() as temp:
                    record = self.helper["frame_capture"](types.SimpleNamespace(meta={"sha": "a" * 40}),
                        frame, Path(temp), state, (100, 20), None)
                    self.assertEqual(record["ok"], dim == drawn)
                    self.assertTrue((Path(temp) / record["files"]["txt"]).exists())
            self.assertIsNotNone(self.helper["frame_dim_failure"](state, committed("Missing")))
            state["expect_dim"][0]["min_columns"] = 140
            self.assertIsNone(self.helper["frame_dim_failure"](state, committed("Missing", columns=46)))
        frame = committed("Row")
        frame = frame._replace(cells=((frame.cells[0][0]._replace(faint=True), *frame.cells[0][1:]),))
        self.assertIsNotNone(self.helper["frame_dim_failure"](
            {"expect_dim": [{"text": "Row", "dim": True}]}, frame))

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

    def test_min_columns_is_a_positive_integer_for_wait_gone_or_mouse(self):
        validate = self.helper["validate_scenario"]
        for action in ("wait", "gone", "mouse"):
            target = {"at": "Settings", "do": "click"} if action == "mouse" else "Sidebar"
            data = self.scenario()
            data["states"][0].update(steps=[{action: target, "min_columns": 140}], expect=[])
            self.assertEqual(validate(data)["states"][0]["steps"], data["states"][0]["steps"])
            for value in (None, 0, -1, True, 140.0, "140"):
                with self.subTest(action=action, value=value), self.assertRaisesRegex(ValueError, "min_columns"):
                    data["states"][0]["steps"][0]["min_columns"] = value
                    validate(data)
        for step in ({"text": "draft"}, {"keys": ["Enter"]}, {"sleep": 1},
                     {"exited": 0},
                     {"host": "pause"}, {"send": {"to": "Fix it", "text": "hello"}}):
            with self.subTest(step=step), self.assertRaisesRegex(ValueError, "min_columns"):
                data = self.scenario()
                data["states"][1].update(steps=[{**step, "min_columns": 140}], expect=[])
                validate(data)

    def test_min_columns_skips_narrow_sidebar_steps_and_logs_the_reason(self):
        steps = [{"wait": "Sidebar", "min_columns": 140},
                 {"mouse": {"at": "Settings", "do": "click"}, "min_columns": 140},
                 {"gone": "Old sidebar", "min_columns": 140, "timeout": 3},
                 {"wait": "Input"}, {"gone": "Loading"}]
        for columns in (46, 140, 180):
            with self.subTest(columns=columns), patch.dict(self.helper["frame_steps"].__globals__) as owner:
                wait = unittest.mock.Mock()
                owner["frame_wait"] = wait
                terminal = types.SimpleNamespace(frame=committed("Input", columns=columns), status=None, mouse=unittest.mock.Mock())
                with contextlib.redirect_stderr(io.StringIO()) as log:
                    self.helper["frame_steps"](None, terminal, steps)
                expected = [] if columns < 140 else [
                    unittest.mock.call(None, terminal, "Sidebar", False, 20, False),
                    unittest.mock.call(None, terminal, "Old sidebar", True, 3, False),
                ]
                expected += [unittest.mock.call(None, terminal, "Input", False, 20, False),
                             unittest.mock.call(None, terminal, "Loading", True, 20, False)]
                self.assertEqual(wait.call_args_list, expected)
                self.assertEqual(terminal.mouse.call_count, int(columns >= 140))
                if columns < 140:
                    self.assertIn("skip wait 'Sidebar': 46 columns < 140", log.getvalue())
                    self.assertIn("skip gone 'Old sidebar': 46 columns < 140", log.getvalue())
                else:
                    self.assertEqual(log.getvalue(), "")

    def test_mouse_steps_validate_shared_nested_shape(self):
        validate = self.helper["validate_scenario"]
        for action in ("move", "click", "press", "release", "wheel-up", "wheel-down"):
            for target in ("Settings", [0, 0], [139, 39]):
                for button in ("left", "right", "middle"):
                    data = self.scenario()
                    data["states"][0].update(steps=[{"mouse": {"at": target, "do": action, "button": button}}], expect=[])
                    self.assertEqual(validate(data)["states"][0]["steps"], data["states"][0]["steps"])
        for value in ("click", {}, {"at": "Settings"}, {"at": "Settings", "do": "hover"},
                      {"at": "", "do": "click"}, {"at": "bad\nrow", "do": "click"},
                      {"at": [-1, 0], "do": "click"}, {"at": [True, 0], "do": "click"},
                      {"at": [0], "do": "click"}, {"at": "Settings", "do": "click", "button": "four"},
                      {"at": "Settings", "do": "click", "on": "text"}):
            with self.subTest(value=value), self.assertRaises(ValueError):
                data = self.scenario()
                data["states"][0]["steps"] = [{"mouse": value}]
                validate(data)
        data = self.scenario()
        data["states"][0]["record"] = "true"
        with self.assertRaisesRegex(ValueError, "record"):
            validate(data)

    def test_mouse_targets_first_drawn_cell_and_records_no_reporting_mode(self):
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
                self.assertEqual(writes, [payload, payload] if payload else [])
                self.assertEqual([r["emitted"] for r in self.helper["read_jsonl"](terminal.log / "mouse.jsonl")], [bool(payload)] * 2)
                with self.assertRaisesRegex(self.helper["FrameFailure"], "absent from committed frame"):
                    terminal.mouse({"at": "absent", "do": "move"})
                with self.assertRaisesRegex(self.helper["FrameFailure"], "outside"):
                    terminal.mouse({"at": [100, 0], "do": "click"})

    def mouse_terminal(self, root, payload=b"encoded"):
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
                    _, observed = self.helper["frame_steps"](None, terminal, [{"mouse": {"at": "Settings", "do": action}}])
                self.assertEqual(waited.call_count, 3)
                record = self.helper["frame_capture"](types.SimpleNamespace(meta={"sha": "a" * 40}),
                    observed.frame, root, {"name": "hover", "steps": [], "expect": "Settings"}, (100, 20), None)
                self.assertTrue(record["ok"])
                self.assertIn("background:#345678", (root / record["files"]["html"]).read_text())
                self.assertEqual((root / record["files"]["txt"]).read_text(), "Settings\n")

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

    def test_repaint_is_a_boolean_mouse_step_modifier_only(self):
        validate = self.helper["validate_scenario"]
        for repaint in (True, False):
            data = self.scenario()
            step = {"mouse": {"at": "Settings", "do": "move"}, "repaint": repaint}
            data["states"][0].update(steps=[step], expect=[])
            self.assertEqual(validate(data)["states"][0]["steps"], [step])
        for repaint in (None, 0, 1, "false", [], {}):
            data = self.scenario()
            data["states"][0].update(steps=[{"mouse": {"at": "Settings", "do": "move"}, "repaint": repaint}], expect=[])
            with self.subTest(repaint=repaint), self.assertRaisesRegex(ValueError, "invalid repaint"):
                validate(data)
        for step in ({"text": "draft"}, {"keys": ["Enter"]}, {"wait": "Settings"}, {"gone": "Settings"},
                     {"sleep": 1}, {"host": "pause"}, {"exited": 0},
                     {"send": {"to": "Fix it", "text": "message"}}):
            data = self.scenario()
            data["states"][1].update(steps=[{**step, "repaint": False}], expect=[])
            with self.subTest(step=step), self.assertRaisesRegex(ValueError, "invalid repaint"):
                validate(data)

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

    def test_encoder_uses_separate_palette_pass_and_same_concat(self):
        with patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0, stderr="")) as run:
            self.helper["encode_recording"](Path("/tmp/frames.concat"), Path("/tmp/movie.gif"))
        commands = [call.args[0] for call in run.call_args_list]
        self.assertEqual(len(commands), 3)
        self.assertIn("palettegen=max_colors=128:stats_mode=diff", commands[0])
        self.assertIn("[0:v][1:v]paletteuse=diff_mode=rectangle:dither=bayer:bayer_scale=5", commands[1])
        self.assertIn("/tmp/palette.png", commands[0])
        self.assertIn("/tmp/palette.png", commands[1])
        for command in commands:
            self.assertEqual(command[command.index("-i") + 1], "/tmp/frames.concat")
            self.assertNotIn("split", " ".join(command))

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

    def test_recordings_require_ffmpeg_before_allocating_any_run(self):
        command = self.helper["cmd_frames"]
        for cli_flag in (False, True):
            with self.subTest(cli_flag=cli_flag), tempfile.TemporaryDirectory() as temp:
                data = self.scenario()
                data["states"][0]["record"] = not cli_flag
                path = Path(temp) / "scenario.json"
                path.write_text(json.dumps(data))
                args = types.SimpleNamespace(sha="a" * 40, scenario=path, sizes=None,
                                             only="empty", no_png=False, record=cli_flag)
                with patch.dict(command.__globals__, {"load_build": lambda _sha: {"screen_library": "/test/library"},
                                                      "cmd_new": unittest.mock.Mock()}), patch.dict(os.environ), \
                        patch("shutil.which", return_value=None), patch("subprocess.run") as render, \
                        contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                    allocate = command.__globals__["cmd_new"]
                    command(args)
                allocate.assert_not_called()
                render.assert_not_called()
                self.assertEqual(err.getvalue(), "verify-rui: recordings require ffmpeg\n")

    def test_frames_refuses_missing_screen_library_before_run_allocation(self):
        command = self.helper["cmd_frames"]
        for png in (True, False):
            with tempfile.TemporaryDirectory() as temp:
                path = Path(temp) / "scenario.json"
                path.write_text(json.dumps(self.scenario()))
                args = types.SimpleNamespace(sha="a" * 40, scenario=path, sizes=None, only=None, no_png=png)
                with patch.dict(command.__globals__, {"load_build": lambda _sha: {"screen_library": None},
                                                      "cmd_new": unittest.mock.Mock()}) as _patch, \
                        contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                    allocate = command.__globals__["cmd_new"]
                    command(args)
                allocate.assert_not_called()
                self.assertEqual(err.getvalue(), "verify-rui: this build has no screen library\n")

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_plain_pty_sets_size_before_exec_answers_queries_and_commits_exit(self):
        from terminal_screen import RESIZE_RESET
        program = rf"""
import os, signal, tty
tty.setraw(0)
os.write(1, b'\x1b]11;?\x1b\\')
reply = os.read(0, 128)
def draw(text):
    width, height = os.get_terminal_size()
    os.write(1, {RESIZE_RESET!r} + ('\x1b[?2026h' + str(width) + 'x' + str(height) + ':' + text + '\x1b[?2026l').encode())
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
        from terminal_screen import RESIZE_RESET
        command = self.helper["cmd_frames"]
        terminal_type = self.helper["FrameTerminal"]
        failure = RuntimeError("final commit failed" if phase == "final-commit" else "collection failed")
        saved_when_failed = []
        program = rf"""
import os, signal, tty
tty.setraw(0)
def draw():
    os.write(1, {RESIZE_RESET!r} + '\x1b[?2026h─────────╮\r\nReady    │\r\n── x ────╯\x1b[?2026l'.encode())
signal.signal(signal.SIGWINCH, lambda *_args: draw())
draw()
while True:
    data = os.read(0, 1)
    if data == b'f':
        os.write(1, b'x')
    elif data == b'q':
        break
"""

        class Terminal(terminal_type):
            def _feed(self, data):
                if getattr(self, "fail_feed", False):
                    raise failure
                return super()._feed(data)

            def _collected(self, error):
                if self.state["name"] == "failing" and phase == "final-commit":
                    with patch.object(self.capture, "commit", side_effect=failure):
                        return super()._collected(error)
                return super()._collected(error)

            def close(self):
                try:
                    if phase != "before-capture" and self.state["name"] == "failing":
                        fail_collection(self)
                finally:
                    super().close()

        def fail_collection(terminal):
            saved = (root / "out/failing@60x6.html").is_file()
            terminal.fail_feed = phase != "final-commit"
            terminal.write(b"q" if phase == "final-commit" else b"f")
            wait_for(lambda: terminal.collected, "injected collector outcome", drain=False)
            self.assertNotIn("error", vars(terminal))
            for read in (lambda: terminal.frame,
                         lambda: terminal.wait(lambda _capture: True, "already visible", timeout=0, allow_exit=True)):
                with self.assertRaises(RuntimeError) as raised:
                    read()
                self.assertIs(raised.exception, failure)
            saved_when_failed.append(saved)

        def ready(terminal, state, **kwargs):
            if phase == "before-capture" and state["name"] == "failing" and terminal.frame.columns == 60:
                fail_collection(terminal)
            return self.helper["frame_ready"](terminal, state, **kwargs)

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
                            "FrameTerminal": Terminal, "frame_ready": ready}
            with patch.dict(command.__globals__, replacements), patch.dict(os.environ), \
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
            self.assertEqual(saved_when_failed, [phase != "before-capture"])
            self.assertTrue(all("html" in record["files"] for record in failed))

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_collection_failure_before_last_capture_fails_state(self):
        self.assert_collector_failure_marks_state("before-capture")

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_collection_failure_after_last_capture_fails_state(self):
        self.assert_collector_failure_marks_state("after-capture")

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_final_commit_failure_fails_state(self):
        self.assert_collector_failure_marks_state("final-commit")

    @unittest.skipUnless(os.environ.get("RUI_TEST_GHOSTTY_VT"), "native observer library not selected")
    def test_mouse_steps_send_first_matching_cell_and_exact_sgr_bytes(self):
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
        terminal = self.committed_terminal("Other", (100, 20))
        terminal.capture.mouse = unittest.mock.Mock()
        terminal.write = unittest.mock.Mock()
        with self.assertRaisesRegex(self.helper["FrameFailure"], "mouse target absent from committed frame: 'Missing'"):
            self.helper["frame_steps"](None, terminal, [{"mouse": {"at": "Missing", "do": "move"}}])
        terminal.capture.mouse.assert_not_called()
        terminal.write.assert_not_called()

    def test_mouse_validation(self):
        for value in ({"at": "Target", "do": "move"}, {"at": "Target", "do": "click"}):
            data = self.scenario()
            data["states"][1].update(steps=[{"mouse": value}], expect="Target")
            self.helper["validate_scenario"](data)
        for value in (None, {}, {"at": "", "do": "move"}, {"at": "x", "do": "drag"},
                      {"at": "x\ny", "do": "move"}, {"at": "x\ry", "do": "move"},
                      {"at": "x", "do": "move", "extra": 1}):
            data = self.scenario()
            data["states"][1].update(steps=[{"mouse": value}], expect=[])
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "mouse"):
                self.helper["validate_scenario"](data)

    def test_sizes(self):
        parse = self.helper["parse_sizes"]
        self.assertEqual(parse("140x40,46x30"), [(140, 40), (46, 30)])
        self.assertEqual(parse(["1x1"]), [(1, 1)])
        for value in (None, [], "", "0x30", "46x0", "-1x3", "12X3", "12x", "2x3,", "2x3,2x3", [42], " 2x3"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                parse(value)

    def test_first_run_states_are_isolated_and_validate_before_launch(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        states = {state["name"]: state for state in scenario["states"]}
        for name in ("first-run", "first-run-browser", "first-run-codex", "first-run-key", "first-run-anthropic", "first-run-custom"):
            self.assertTrue(states[name]["first_run"])
            self.assertEqual(states[name]["open"], "overview")
        for name in ("first-run-browser", "first-run-codex"):
            self.assertEqual(states[name]["env"]["RUI_TEST_LOGIN"], "waiting")
        for invalid in ("yes", 1, None):
            data = self.scenario()
            data["states"][0]["first_run"] = invalid
            with self.assertRaisesRegex(ValueError, "first_run must be a boolean"):
                self.helper["validate_scenario"](data)

    def test_load_and_validate_scenario(self):
        data = self.scenario()
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "scenario.json"
            path.write_text(json.dumps(data))
            loaded = self.helper["load_scenario"](path)
            self.assertEqual(loaded["sizes"], [(140, 40), (46, 30)])
            self.assertEqual(loaded["states"][0]["sizes"], [(140, 40), (46, 30)])
            self.assertEqual(loaded["states"][0]["expect"], [])
            self.assertEqual(loaded["states"][1]["expect"], ["Keys"])
            snapshot = self.helper["scenario_snapshot"](loaded)
            path.write_text(json.dumps(snapshot))
            self.assertEqual(self.helper["load_scenario"](path), loaded)
            self.assertEqual(data, self.scenario())
        default = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        self.assertEqual(default["sizes"], [(140, 40), (46, 30)])
        self.assertGreater(len(default["states"]), 25)

    def test_regex_absences_validate_and_roundtrip_before_launch(self):
        pattern = r"^ *○ [0123456789abcdefghjkmnpqrstvwxyz]{6} +(?:now|[0-9]+[mhd])\b"
        data = self.scenario()
        data["states"][0]["absent_regex"] = [pattern]
        validated = self.helper["validate_scenario"](data)
        self.assertEqual(validated["states"][0]["absent_regex"], [pattern])
        self.assertEqual(self.helper["validate_scenario"](self.helper["scenario_snapshot"](validated)), validated)
        for invalid in (None, "pattern", [""], [12], ["nul\0"], ["("], ["(?q)"]):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "absent_regex"):
                data["states"][0]["absent_regex"] = invalid
                self.helper["validate_scenario"](data)

    def test_regex_absences_reject_dynamic_rows_in_readiness_and_saved_captures(self):
        state = {"name": "no-empty-rows", "steps": [], "expect": ["Settings"],
                 "absent_regex": [r"^ *○ [0123456789abcdefghjkmnpqrstvwxyz]{6} +(?:now|[0-9]+[mhd])\b"]}
        clean = " + New chat\n   Existing conversation  3h\n   Settings"
        run = types.SimpleNamespace(meta={"sha": "a" * 40})
        for size in ((140, 40), (46, 30)):
            for sid, age in (("9xt4vy", "now"), ("emged6", "7m"), ("000000", "3h"), ("zzzzzz", "12d"),
                             ("9xt4vy", "now │"), ("emged6", "7m│ Model")):
                with self.subTest(size=size, sid=sid, age=age), tempfile.TemporaryDirectory() as temp:
                    bad = f"{clean}\n ○ {sid}                  {age}"

                    def wait(predicate, description, **_kwargs):
                        self.assertIn("absent_regex", description)
                        self.assertFalse(predicate(types.SimpleNamespace(completed=bad)))
                        self.assertTrue(predicate(types.SimpleNamespace(completed=clean)))

                    self.helper["frame_ready"](types.SimpleNamespace(wait=wait), state)
                    for frame, expected in ((bad, False), (clean, True)):
                        record = self.helper["frame_capture"](run, committed(frame, *size), Path(temp), state, size, None)
                        self.assertEqual(record["ok"], expected)
                        if not expected:
                            self.assertIn("unexpected row matching", record["reason"])
                            self.assertIn(sid, record["reason"])
                        self.assertEqual((Path(temp) / record["files"]["txt"]).read_text(), frame + "\n")
                    terminal = self.committed_terminal(bad, size)
                    transition = {**state, "first_frame": True}
                    observed = self.helper["frame_ready"](terminal, transition)
                    self.assertFalse(self.helper["frame_capture"](run, observed.frame, Path(temp), transition, size, None)["ok"])
        for row in (" ○ Existing 9xt4vy  2m", " ○ 9xt4vy extra  2m", " ○ 9xt4vy  text  2m",
                    " ○ 9xt4vy", "text mentions ○ 9xt4vy  2m"):
            with self.subTest(named_or_nonrow=row):
                self.assertIsNone(self.helper["frame_row_failure"](state, clean + "\n" + row))
        for row in (" ○ 9xt4vy  now │", " ○ emged6  now│ Model", " ○ 000000  2m │chat text"):
            with self.subTest(raw_sidebar=row):
                self.assertIsNotNone(self.helper["frame_row_failure"](state, row))
        for row in (" ○ New chat  now │", " ○ New chat  now │Model",
                    " ○ Existing 9xt4vy  2m │chat", " ○ 9xt4vy extra  2m │chat"):
            with self.subTest(named_sidebar=row):
                self.assertIsNone(self.helper["frame_row_failure"](state, row))
        self.assertIsNone(self.helper["frame_row_failure"]({"name": "unrelated"}, " ○ 9xt4vy  now"))

    def test_raw_id_guard_recognizes_legacy_and_solid_dividers_in_old_recipes(self):
        from terminal_screen import DIVIDER_GLYPHS
        failure = self.helper["frame_row_failure"]
        for recipe_glyph in DIVIDER_GLYPHS[:2]:
            pattern = r"^ *○ [0123456789abcdefghjkmnpqrstvwxyz]{6} +(?:now|[0-9]+[mhd]) *(?:" + recipe_glyph + r".*)?$"
            state = {"name": "read-image-approval", "absent_regex": [pattern]}
            for divider in DIVIDER_GLYPHS:
                with self.subTest(recipe=recipe_glyph, frame=divider):
                    self.assertIsNotNone(failure(state, f" ○ 9xt4vy  now {divider} chat"))
                    self.assertIsNone(failure(state, f" ○ New chat  now {divider} chat"))

    @contextlib.contextmanager
    def pinned_recipe(self, raw, **hooks):
        with tempfile.TemporaryDirectory() as temp, contextlib.chdir(temp):
            root = Path.cwd()
            script = root / SCRIPT.relative_to(SCRIPT.parents[4])
            script.parent.mkdir(parents=True)
            script.with_name("frames.json").write_bytes(raw)
            subprocess.check_call(["git", "init", "-q"])
            subprocess.check_call(["git", "add", "."])
            subprocess.check_call(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
                                   "commit", "-qm", "recipe"])
            head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
            tree = subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], text=True).strip()
            build = {"source": str(root), "tree": tree, "screen_library": "/test/library"}
            with self.frame_commands(root, {"HERE": script, "load_build": lambda _: build, **hooks}):
                yield head

    def test_approval_guards_reject_raw_ids_in_file_and_revision_recipes(self):
        from terminal_screen import DIVIDER_GLYPHS
        failure = self.helper["frame_row_failure"]
        path = SCRIPT.with_name("frames.json")
        with self.pinned_recipe(path.read_bytes()) as head:
            revision = self.helper["revision_scenario"](head, None)
        for source, scenario in (("file", self.helper["load_scenario"](path)), ("revision", revision)):
            states = {s["name"]: s for s in scenario["states"]}
            for name in ("mcp-configuration-approval", "timer-approval", "read-image-approval"):
                for suffix in ("", *(f" {glyph} chat" for glyph in DIVIDER_GLYPHS)):
                    with self.subTest(source=source, name=name, suffix=suffix):
                        self.assertIsNotNone(failure(states[name], f" ○ 9xt4vy  2s{suffix}"))
                        self.assertIsNone(failure(states[name], f" ○ Named session  2s{suffix}"))

    def test_recipe_glyphs_expand_once_and_json_escapes_stay_literal_in_captures(self):
        recipe = r"""{"sizes": "80x24", "states": [{
            "name": "example", "open": "overview", "steps": [],
            "expect_regex": ["^{rule}+{divider}$", "^\u007bdivider}$", "^{r\u0075le}$"]
        }]}"""

        def allocate(args, *_):
            run = types.SimpleNamespace(meta={"sha": args.sha}, evidence=Path(args.out), cleanup_failed=False)
            return contextlib.nullcontext((run, None))

        def capture(_args, run, _build, out, state, records, **_kwargs):
            size, = state["sizes"]
            frame = committed("──│\n{divider}\n{rule}", *size)
            records.append(self.helper["frame_capture"](run, frame, out, state, size, None))
            return not records[-1]["ok"]

        with self.pinned_recipe(recipe.encode(), frame_run=allocate, frame_state=capture) as head:
            for command in (["frames", head], ["frames", head, "--before", head], ["shots", head]):
                with self.subTest(command=command), tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()):
                    self.helper["main"]([*command, "--out", temp, "--no-png"])
                    out = Path(temp)
                    for folder in (out / "before", out / "after") if "--before" in command else (out,):
                        record, = json.loads((folder / "frames.json").read_text())
                        self.assertTrue(record["ok"], record["reason"])

    def test_empty_chat_roundtrips_and_current_chat_labels_exclude_raw_ids(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        states = {state["name"]: state for state in scenario["states"]}
        for name in ("start-empty", "day-start", "start-busy", "overview-printable-ignored", "many-sessions",
                     "many-sessions-middle", "many-sessions-end", "many-sessions-pinned-end",
                     "empty-chat-left", "empty-chat-model-left", "empty-chat-two-left"):
            with self.subTest(state=name):
                state = states[name]
                self.assertEqual(set(state["sizes"]), {(140, 40), (46, 30)})
                self.assertIsNotNone(self.helper["frame_row_failure"](state, " ○ 9xt4vy                  2m"))
        for name, state in states.items():
            if state.get("first_run"):
                continue
            with self.subTest(raw_id_excluded_in_state=name):
                self.assertIsNotNone(self.helper["frame_row_failure"](state, "─" * 20 + "┼" + "─" * 20 + "\n" + " ○ 9xt4vy  now".ljust(20) + "│ chat"))
        for name in ("chat-empty", "start-model", "start-effort", "start-picked"):
            state = states[name]
            self.assertIn({"wait": "What shall we work on?"}, state["steps"])
            self.assertIn("○ New chat", state["absent"])
            self.assertEqual(state["sizes"], [(140, 40), (46, 30)])
        for name in ("empty-chat-left", "empty-chat-model-left", "empty-chat-two-left"):
            state = states[name]
            self.assertTrue(state["first_frame"])
            self.assertIn("What shall we work on?", state["absent"])
            self.assertIn("Existing conversation", state["expect"])
            self.assertEqual(state["steps"][-1], {"gone": "What shall we work on?"})
        model = states["empty-chat-model-left"]["steps"]
        opened = model.index({"mouse": {"at": "gpt-6.1-sol", "do": "click"}})
        typed = model.index({"text": "6.1-terra"})
        picked = model.index({"keys": ["Down", "Enter"]})
        self.assertEqual(model[opened + 1:typed], [{"wait": "Model"}])
        self.assertEqual(model[typed + 1:picked], [{"wait": "│ 6.1-terra "}, {"wait": "gpt-6.1-terra"}])
        self.assertNotIn({"wait": "Model           ter"}, model)
        self.assertNotIn({"mouse": {"at": "gpt-6.1-terra", "do": "click"}}, model)
        self.assertIn({"wait": "gpt-6.1-terra ·"}, model)
        self.assertIn({"gone": "Model"}, model)
        self.assertEqual(sum(step == {"keys": ["Home", "Enter"]} for step in states["empty-chat-two-left"]["steps"]), 2)
        self.assertIn("Existing second conversation", states["empty-chat-two-left"]["expect"])
        self.assertTrue(states["empty-chat-left"]["cast"][0]["messages"])
        self.assertTrue(states["empty-chat-two-left"]["cast"][0]["messages"])

    def test_launch_frames_distinguish_resized_chat_and_fresh_narrow_overview(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        states = {state["name"]: state for state in scenario["states"]}
        wide, narrow = states["wide-launch"], states["narrow-launch"]
        self.assertIn({"wait": "Chats  Archived"}, wide["steps"])
        self.assertIn({"wait": "What shall we work on?", "min_columns": 100}, wide["steps"])
        self.assertEqual(wide["expect"], ["What shall we work on?"])
        self.assertIn("enter open", wide["absent"])
        self.assertEqual(narrow["sizes"], [(46, 30)])
        self.assertEqual(narrow["expect"], ["Chats  Archived", "Settings"])
        self.assertIn("What shall we work on?", narrow["absent"])
        self.assertIn("enter open", narrow["absent"])
        self.assertIn("+ New chat", narrow["absent"])
        failure = self.helper["frame_row_failure"]
        tabs = "╭──── Chats  Archived ─── ⌕ Search ─ ✚ New ──╮\n╰──── Settings ───────── Rui footprint 10 MB ╯"
        self.assertIsNone(failure(narrow, tabs))
        self.assertIsNone(failure(narrow, "+---- Chats  Archived --- S Search - + New --+"))
        self.assertIsNotNone(failure(narrow, "╭──── Chats  Archived ────────────── ⌕  + ──╮"))
        self.assertIsNotNone(failure(narrow, " + New chat\n     Chats  Archived\n   Settings"))
        before = {**narrow, **narrow["comparison"]["before"]}
        self.assertNotIn("+ New chat", before["absent"])
        self.assertIsNone(failure(before, " + New chat\n     Chats  Archived\n   Settings"))

    def test_markdown_frames_show_the_compact_answer_at_both_sizes_and_colours(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        states = {state["name"]: state for state in scenario["states"]}
        for name in ("markdown", "day-chat", "no-color"):
            with self.subTest(state=name):
                state = states[name]
                self.assertEqual(state["open"], "Markdown retry")
                self.assertEqual(state["sizes"], [(140, 40), (46, 30)])
                for text in ("What I changed", "retry.zig", "pub fn next",
                             "Late request", "waits 30 s", "fails at once", "┼", "retry policy notes"):
                    self.assertIn(text, state["expect"])
        self.assertEqual(states["day-chat"]["theme"], "day")
        self.assertEqual(states["no-color"]["env"]["NO_COLOR"], "1")
        text = states["markdown"]["cast"][0]["messages"][0]
        for mode in ("echo", "realistic"):
            answer = self.helper["fixture_answer"](text, 1, mode)
            for marker in ("## What I changed", "1. `retry.zig`", "```zig", "| Case |",
                           "return null; // expired\n\n", "[retry policy notes](https://"):
                self.assertIn(marker, answer)
        for name in ("chat", "chat-scrolled", "chat-top"):
            self.assertEqual(states[name]["open"], "Fix retry deadline")
            self.assertTrue(states[name]["expect"])

    def test_narrow_markdown_keeps_the_last_word_in_the_same_table_cell(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        states = {state["name"]: state for state in scenario["states"]}
        for name in ("markdown", "markdown-wrapped", "day-chat", "no-color"):
            with self.subTest(state=name):
                state = states[name]
                narrow = self.helper["frame_viewport_state"](state, 46, 30)
                self.assertEqual(narrow["expect"], [text for text in state["expect"] if text != "fails at once"])
                pattern, = narrow["expect_regex"]
                self.assertRegex("fails at    │\n │              │            │ once        │", pattern)
                self.assertNotRegex("fails at    │\n │              │ once       │             │", pattern)

    def test_fixture_summary_reads_current_and_historical_bash_sections(self):
        for label in ("stdout:", "stdout tail:"):
            with self.subTest(label=label):
                result = {"output": f"Bash succeeded. Exit code: 0.\n{label}\nprinted\nstdout:\nstdout tail:\n"}
                before = result.copy()
                self.assertEqual(self.helper["fixture_bash_stdout"](result), "printed\nstdout:\nstdout tail:")
                self.assertEqual(result, before)
        self.assertEqual(self.helper["fixture_bash_stdout"]({}), "")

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
        for key, data in self.helper["KEYS"].items():
            with self.subTest(key=key):
                self.assertEqual(data, sent(key))

    def test_cumulative_cast_and_counted_labels(self):
        data = self.scenario()
        data["states"][1]["cast"].append({"label": "Batch {n}", "count": 3, "workspace": "code/batch",
                                           "mode": "ask", "messages": ["hello"], "settle": "pending"})
        data["states"].append({"name": "later", "open": "Batch 3", "needs": ["chat"], "steps": [
            {"send": {"to": "Fix it", "text": "follow up", "wait": False}}, {"host": "pause"},
            {"host": "start"}, {"sleep": 0}, {"gone": "Working", "timeout": 0.5},
        ], "theme": "day", "sizes": ["100x30"], "env": {"NO_COLOR": "1"}})
        self.helper["validate_scenario"](data)
        entries = list(self.helper["cast_entries"](data["states"][1]["cast"]))
        self.assertEqual([c["label"] for c in entries], ["Fix it", "Batch 1", "Batch 2", "Batch 3"])

    def test_invalid_scenarios(self):
        mutations = [
            lambda d: d.update(states=[]),
            lambda d: d["states"][0].update(open="Fix it"),
            lambda d: d["states"][1].update(open="missing"),
            lambda d: d["states"][1].update(open=[]),
            lambda d: d["states"][1].update(theme=[]),
            lambda d: d["states"][1].update(first_frame="yes"),
            lambda d: d["states"][1].update(expect_last=""),
            lambda d: d["states"][1].update(expect_last=[]),
            lambda d: d["states"][1].update(expect_last="line\nbreak"),
            lambda d: d["states"][1].update(expect_next=[]),
            lambda d: d["states"][1].update(expect_next={"label": 42}),
            lambda d: d["states"][1].update(expect_next={"label": "line\nbreak"}),
            lambda d: d["states"][1].update(expect=None),
            lambda d: d["states"][1].update(expect=["valid", 42]),
            lambda d: d["states"][1].update(expect=""),
            lambda d: d["states"][1].update(name="../escape"),
            lambda d: d["states"][1].update(name="empty"),
            lambda d: d["states"][1].update(steps=[{"unknown": "oops"}]),
            lambda d: d["states"][1].update(steps=[{"text": "x", "keys": ["Enter"]}]),
            lambda d: d["states"][1].update(steps=[{"keys": ["NotAKey"]}]),
            lambda d: d["states"][1].update(steps=[{"wait": "x", "timeout": -1}]),
            lambda d: d["states"][1].update(steps=[{"sleep": float("nan")}]),
            lambda d: d["states"][1].update(steps=[{"send": {"to": "missing", "text": "hi"}}]),
            lambda d: d["states"][1].update(steps=[{"send": {"to": [], "text": "hi"}}]),
            lambda d: d["states"][1].update(steps=[{"send": {"to": "Fix it", "text": "hi", "wait": "false"}}]),
            lambda d: d["states"][1]["cast"][0].update(workspace="../outside"),
            lambda d: d["states"][1]["cast"][0].update(workspace="/outside"),
            lambda d: d["states"][1]["cast"][0].update(mode="unsafe"),
            lambda d: d["states"][1]["cast"][0].update(messages=[]),
            lambda d: d["states"][1]["cast"][0].update(count=2),
            lambda d: d["states"][1]["cast"][0].update(count=True),
            lambda d: d["states"][1]["cast"].append(copy.deepcopy(d["states"][1]["cast"][0])),
        ]
        for i, mutate in enumerate(mutations):
            data = self.scenario()
            mutate(data)
            with self.subTest(mutation=i), self.assertRaises(ValueError):
                self.helper["validate_scenario"](data)

    def test_absent_requires_a_list_of_nonempty_text_markers(self):
        for value in (None, "Stopping", "", 1, {}, [""], ["Stopping", 42], ["bad\0marker"]):
            with self.subTest(absent=value):
                data = self.scenario()
                data["states"][1]["absent"] = value
                with self.assertRaisesRegex(ValueError, "chat: absent"):
                    self.helper["validate_scenario"](data)
        for value in ([], ["Stopping"], ["Stopping", "Loading"]):
            with self.subTest(absent=value):
                data = self.scenario()
                data["states"][1]["absent"] = value
                self.assertEqual(self.helper["validate_scenario"](data)["states"][1]["absent"], value)

    def test_absent_session_marker_resolves_the_actual_cast_id(self):
        data = self.scenario()
        data["states"][1]["absent"] = ["[Archived]", "/unarchive", "{session:Fix it}"]
        state = self.helper["validate_scenario"](data)["states"][1]
        self.assertEqual(self.helper["frame_absences"](state, {"Fix it": "tz05sr"}),
                         ["[Archived]", "/unarchive", "tz05sr"])
        data["states"][1]["absent"] = ["{session:Missing}"]
        with self.assertRaisesRegex(ValueError, "unknown cast label in absent"):
            self.helper["validate_scenario"](data)

    def test_answer_choices_preserve_echo_and_realistic_prose(self):
        answer = self.helper["fixture_answer"]
        self.assertEqual(answer('a "quote"', 7), 'Fixture answer 7: received "a \\"quote\\""'.replace('\\\\', '\\'))
        self.assertEqual(answer("hello", 2, "echo"), 'Fixture answer 2: received "hello"')
        realistic = answer("hello", 2, "realistic")
        self.assertIn("deadline check now runs before", realistic)
        self.assertNotIn("Fixture answer", realistic)
        self.assertIn("Ready. The project", answer("Seed history", 3, "realistic"))
        for text in ("hello", "Seed history", "opened"):
            with self.subTest(text=text):
                self.assertNotEqual(answer(text, 7, "realistic"), answer(text, 8, "realistic"))
                self.assertIn("12345", answer(text, 12345, "realistic"))
        for mode in ("echo", "realistic"):
            rich = answer("rich answer", 1, mode)
            for marker in ("## What I changed", "1. `retry.zig`", "```zig", "| Case |", "https://example.com/"):
                self.assertIn(marker, rich)
            long = answer("long answer", 2, mode)
            self.assertEqual(long.count("Step "), 14)
            self.assertIn("Step 14.", long)
        summary = self.helper["fixture_summary"]
        self.assertEqual(summary("hello", 4, 3), 'Fixture tool summary 4: 3 tool results for "hello".')
        self.assertIn("Two of the three commands failed", summary("hello", 4, 3, "realistic"))
        self.assertEqual(summary("Show long tool output.", 4, 1, "realistic"),
                         "Printed thirty-two numbered lines.")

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

    def test_fake_clipboard_holds_a_valid_screenshot_png(self):
        png = self.helper["clipboard_screenshot"]()
        self.assertTrue(png.startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertEqual(struct.unpack(">II", png[16:24]), (240, 150))
        self.assertEqual(png, self.helper["clipboard_screenshot"]())

    def test_no_screen_guard_is_one_plain_line(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as result:
            self.helper["require_screen"]({"screen_library": None})
        self.assertEqual(result.exception.code, 2)
        self.assertEqual(err.getvalue(), "verify-rui: this build has no screen library\n")
        self.helper["require_screen"]({"screen_library": "/libghostty-vt.so"})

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

    def test_screen_dependent_commands_refuse_before_opening_terminal(self):
        for name, args in (("cmd_term", types.SimpleNamespace(run="unused", no_tap=False)),
                           ("cmd_wait", types.SimpleNamespace(run="unused"))):
            command = self.helper[name]
            err = io.StringIO()
            with self.subTest(command=name), patch.dict(command.__globals__, {
                    "Run": lambda _path: types.SimpleNamespace(meta={"sha": "a" * 40}),
                    "load_build": lambda _sha: {"screen_library": None},
            }), contextlib.redirect_stderr(err), self.assertRaises(SystemExit):
                command(args)
            self.assertEqual(err.getvalue(), "verify-rui: this build has no screen library\n")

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

    @contextlib.contextmanager
    def frame_commands(self, root, hooks):
        replacements = {"CACHE": root, "load_build": lambda _sha: {"screen_library": "/test/library"}, **hooks}
        with patch.dict(self.helper["cmd_frames"].__globals__, replacements), patch.dict(os.environ), \
                patch("time.sleep", side_effect=AssertionError("frames must not sleep to settle")):
            yield

    def run_frames_command(self, root, scenario, hooks, *, out=None, jobs=1, only=None, sizes=None):
        source = root / "scenario.json"
        source.write_text(scenario if isinstance(scenario, str) else json.dumps(scenario))
        args = types.SimpleNamespace(sha="a" * 40, scenario=str(source), only=only, sizes=sizes,
                                     out=out, jobs=jobs, no_png=True, keep=False, record=False)
        with self.frame_commands(root, hooks):
            self.helper["cmd_frames"](args)

    def committed_terminal(self, initial, size):
        class Terminal(self.helper["FrameTerminal"]):
            def __init__(self):
                self.condition = threading.Condition()
                self.condition.wait = unittest.mock.Mock(side_effect=AssertionError("no pending repaint"))
                self.process = types.SimpleNamespace(output=types.SimpleNamespace(complete=False, check=lambda: None))
                self.capture = types.SimpleNamespace(generation=0, reset_generation=0, resize=self.resized)
                self.output_events = io.StringIO()
                self.size = size
                self.paint(initial)

            def paint(self, text):
                with self.condition:
                    self.capture.frame = committed(text, *self.size)
                    self.capture.completed = text
                    self.capture.generation += 1
                    self.capture.frame_reset_generation = self.capture.reset_generation

            def resize(self, size):
                self.master, slave = os.openpty()
                try:
                    return super().resize(size)
                finally:
                    os.close(slave)
                    os.close(self.master)

            def resized(self, columns, rows):
                self.size = tuple(os.get_terminal_size(self.master))
                if self.size != (columns, rows):
                    raise AssertionError("terminal and capture dimensions differ")
                self.capture.reset_generation += 1
                self.paint(f"Resized {columns}x{rows}")

            def close(self):
                pass

        return Terminal()

    def run_frames_scenario(self, scenario, sizes=None, capture_ok=True, only=None, failing_state=None,
                            initial_frames=(COMPOSER,), hooks=None):
        calls = []
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            run = types.SimpleNamespace(root=root, home=root / "home", store=root / "store",
                                        evidence=root / "evidence", project=root, rui=Path("/pinned/rui"),
                                        sock=root / "tmux.sock", meta={"sha": "a" * 40},
                                        env=lambda **extra: extra, own=lambda *_args, **_kw: None)

            def terminal(_run, state, size):
                calls.append(("open", state["name"], size, state.get("theme", "night")))
                screens = iter(initial_frames)
                target = self.committed_terminal(next(screens), size)
                target.state = state
                def next_screen(_timeout):
                    text = next(screens)
                    target.paint(text)
                    if text.endswith("The Host stopped."):
                        target.process.output.complete = True
                        target.process.returncode = 0
                target.condition.wait = next_screen
                target.write = lambda data: calls.append(("write", data, target.frame.text))
                target.close = lambda: calls.append(("close",))
                return target

            def capture(run, frame, out, state, size, reason):
                record = self.helper["frame_capture"](run, frame, out, state, size,
                                                       reason if capture_ok else "state left before capture: Working")
                calls.append(("saved", (out / record["files"]["txt"]).read_text()))
                return record

            def steps(run, target, actions, **kwargs):
                if target.state["name"] == failing_state:
                    raise self.helper["FrameFailure"]("fixture state failed")
                return self.helper["frame_steps"](run, target, actions, **kwargs)

            replacements = {"Run": lambda _path: run, "cmd_new": lambda _args: (calls.append(("new run",)), print(root)),
                            "cmd_cleanup": lambda _args: None,
                            "seed_cast": lambda _run, cast, **_kw: cast and calls.append(
                                ("seed", [entry["label"] for entry in cast])),
                            "FrameTerminal": terminal, "frame_steps": steps, "frame_capture": capture}
            replacements.update(hooks or {})
            with contextlib.redirect_stdout(io.StringIO()):
                self.run_frames_command(root, scenario, replacements, out=str(root / "out"), only=only, sizes=sizes)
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
                self.assertIs(selected.frame, capture.frame)
                self.assertEqual(selected.generation, 1 + len(offsets))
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

    def assert_initial_screen(self, screens, expected, first_wait=None, *, exited=False):
        steps = [{"wait": first_wait}] if first_wait else []
        if not exited:
            steps.append({"text": "draft"})
        state = {"name": "initial", "open": "overview", "steps": steps, "expect": []}
        scenario = {"sizes": ["100x30"], "states": [state]}
        calls, records = self.run_frames_scenario(scenario, initial_frames=screens)
        self.assertEqual([call[1:] for call in calls if call[0] == "write"], [] if exited else [(b"draft", expected)])
        self.assertEqual([call[1] for call in calls if call[0] == "saved"], [expected + "\n"])
        self.assertTrue(records[0]["ok"])

    def test_initial_readiness_waits_for_opening_read_before_driving_steps(self):
        opening = COMPOSER + "\nOpening…"
        for screens in ([opening, COMPOSER], [COMPOSER, opening], ["Overview", "Opening…", opening, COMPOSER]):
            with self.subTest(screens=screens):
                self.assert_initial_screen(screens, COMPOSER)
        ready = COMPOSER + "\nReady"
        self.assert_initial_screen([COMPOSER, ready + " Opening…", ready], ready, "Ready")
        stopped = COMPOSER + "\nThe Host stopped."
        self.assert_initial_screen([opening + " The Host stopped.", stopped], stopped, "The Host stopped.", exited=True)

    def test_initial_readiness_accepts_editorless_list_and_legacy_prompt(self):
        listed = "     Chats  Archived\n   Settings"
        for screen in (listed, COMPOSER, LEGACY_COMPOSER):
            with self.subTest(screen=screen):
                self.assert_initial_screen([screen], screen)
        for incomplete in (listed.replace("Chats  Archived", ""), listed.replace("Settings", ""), listed + " Opening…"):
            with self.subTest(incomplete=incomplete):
                self.assert_initial_screen([incomplete, listed], listed)
        self.assert_initial_screen([listed, listed + " Ready"], listed + " Ready", "Ready")

    def test_initial_readiness_accepts_before_and_after_wording(self):
        def check(predicate, _description, **_kwargs):
            for label in ("Sessions  Archived", "Chats  Archived"):
                with self.subTest(label=label):
                    self.assertTrue(predicate(types.SimpleNamespace(completed=f" {label}\n Settings")))
                    self.assertFalse(predicate(types.SimpleNamespace(completed=f" {label}")))
            for title, close in (("Sign in to Rui", "[ Close ]"), ("Welcome to Rui", "Close")):
                screen = f" {title}\n ChatGPT  subscription\n API key  service\n {close}\n"
                with self.subTest(title=title):
                    self.assertTrue(predicate(types.SimpleNamespace(completed=screen)))
                    self.assertFalse(predicate(types.SimpleNamespace(completed=screen.replace(close, ""))))
                for left, right in (("▕", "▏"), ("|", "|")):
                    carded = "".join(f"  {left}  {row[1:]:<40}{right}\n" for row in screen.splitlines())
                    with self.subTest(title=title, side=left):
                        self.assertTrue(predicate(types.SimpleNamespace(completed=carded)))
                        self.assertFalse(predicate(types.SimpleNamespace(completed=carded.replace(close, " " * len(close)))))
        self.helper["frame_initial_ready"](types.SimpleNamespace(wait=check))

    def test_readiness_wording_domain_uses_one_compatibility_owner(self):
        owner = self.helper["frame_wording"]
        contains = self.helper["frame_wording_contains"]
        groups = [
            ("What shall we work on?", "Type a task"),
            ("+ New chat", "+ New Session"),
            ("○ New chat", "○ New Session"),
            ("Chats  Archived", "Sessions  Archived"),
            ("Welcome to Rui", "Sign in to Rui"),
            ("Sign in to begin.", "Choose an account."),
            ("Close", "[ Close ]"),
            ("No chats yet.", "No unarchived Sessions.", "No Sessions yet."),
            ("No archived chats", "No archived Sessions"),
            ("The model's reply didn't come through", "Model reply unreadable"),
            ("That didn't work", "Something went wrong"),
            ("Your chats keep working while you are away.", "Detached. Host work continues."),
        ]
        for group in groups:
            for expected in group:
                for displayed in group:
                    with self.subTest(expected=expected, displayed=displayed):
                        self.assertIn(displayed, owner(expected))
                        self.assertTrue(contains(expected, f"prefix {displayed} suffix"))
                        self.assertFalse(contains(expected, "unrelated text"))
                        results = []
                        def wait(predicate, _description, *_args, **_kwargs):
                            results.append(bool(predicate(types.SimpleNamespace(completed=displayed))))
                        terminal = types.SimpleNamespace(wait=wait)
                        self.helper["frame_wait"](None, terminal, expected)
                        self.helper["frame_wait"](None, terminal, expected, absent=True)
                        self.assertEqual(results, [True, False])
        self.assertEqual(owner("a user draft"), {"a user draft"})
        self.assertFalse(contains("different user draft", "a user draft"))
        for first, shown in (("+ New chat", "+ New Session"),
                             ("What shall we work on?", "Type a task"),
                             ("Welcome to Rui", "Sign in to Rui")):
            def wait(predicate, _description, **_kwargs):
                self.assertTrue(predicate(types.SimpleNamespace(completed=f" + New Session\n Sessions  Archived\n Settings\n {shown}")))
            self.helper["frame_initial_ready"](types.SimpleNamespace(wait=wait), first)
        for expected, displayed in (("No chats yet.", "No unarchived Sessions."),
                                    ("What shall we work on?", "Type a task")):
            state = {"name": "compat", "steps": [], "expect": [expected], "absent": []}
            self.helper["frame_ready"](types.SimpleNamespace(wait=lambda pred, *_a, **_kw:
                self.assertTrue(pred(types.SimpleNamespace(completed=displayed)))), state)
            self.assertIsNone(self.helper["frame_row_failure"]({"expect_last": expected}, displayed))
            self.assertIsNone(self.helper["frame_row_failure"]({"expect_next": {expected: expected}}, displayed + "\n" + displayed))
            state["expect"], state["absent"] = [], [expected]
            self.helper["frame_ready"](types.SimpleNamespace(wait=lambda pred, *_a, **_kw:
                self.assertFalse(pred(types.SimpleNamespace(completed=displayed)))), state)

    def test_initial_readiness_requires_complete_guided_account_controls(self):
        modal = (
            '                                  ────────────────────────────────────────────────────────────────────────\n'
            '                                   Welcome to Rui\n'
            '                                     Sign in to begin. Your sign-in never enters a chat.\n'
            '                                     ChatGPT         Use your subscription\n'
            '                                     OpenAI API key      Use a key\n'
            '                                     Custom connection   Set a base URL\n'
            '                                     Close           Esc returns\n'
        )
        cases = [("", False), ("Welcome to Rui", False), (modal, True),
                 (modal + "Opening…", False),
                 ("     Chats  Archived\n   Settings", True), (" + New chat\n   Settings", False),
                 (COMPOSER, True), (" › What shall we work on?", False)]
        cases.extend((modal.replace(label, ""), False) for label in
                     ("Welcome to Rui", "ChatGPT", "OpenAI API key", "Custom connection", "Close"))

        def check(predicate, _description, **_kwargs):
            for text, expected in cases:
                with self.subTest(text=text):
                    self.assertEqual(bool(predicate(types.SimpleNamespace(completed=text))), expected)

        self.helper["frame_initial_ready"](types.SimpleNamespace(wait=check))

    def test_initial_readiness_accepts_grouped_choices_buttons_and_wrapped_footer(self):
        modal = ("  Welcome to Rui\n"
                 "    Sign in to begin. Your sign-in never enters\n"
                 "    a chat.\n"
                 "    ChatGPT         Use your subscription\n"
                 "    API key         OpenAI or a custom Responses API\n\n"
                 "    Close\n\n"
)
        cases = [(modal, True), (modal + "Opening…", False)]
        cases.extend((modal.replace(marker, ""), False) for marker in
                     ("Welcome to Rui", "ChatGPT", "API key", "Close"))
        cases.append((modal.replace("Close", "Clos"), False))

        def check(predicate, _description, **_kwargs):
            for text, expected in cases:
                with self.subTest(text=text):
                    self.assertEqual(bool(predicate(types.SimpleNamespace(completed=text))), expected)

        self.helper["frame_initial_ready"](types.SimpleNamespace(wait=check))

    def test_frame_url_wrap_keeps_every_character_in_readiness_and_saved_capture(self):
        url = "https://auth.openai.com/codex/device"
        wrapped = "  Open URL        https://auth.openai.com/cod\n                  ex/device\n  [ Copy code ]\n  ABCD-1234\n"
        cases = [(wrapped, True), (url + "\n[ Copy code ]\nABCD-1234\n", True),
                 (wrapped.replace("ex/device", "ex/devic"), False),
                 (wrapped.replace("ex/device", "xe/device"), False),
                 (wrapped.replace("[ Copy code ]", "[ Copy\n code ]"), False),
                 (wrapped.replace("ABCD-1234", "ABCD-123"), False)]
        state = {"name": "device", "expect": [url, "[ Copy code ]", "ABCD-1234"]}
        run = types.SimpleNamespace(meta={"sha": "a" * 40})
        for text, expected in cases:
            with self.subTest(text=text), tempfile.TemporaryDirectory() as temp:
                terminal = types.SimpleNamespace(frame=committed(text, columns=46, lines=30))

                def wait(predicate, _description, **_kwargs):
                    self.assertEqual(bool(predicate(types.SimpleNamespace(completed=text))), expected)

                terminal.wait = wait
                self.helper["frame_ready"](terminal, state)
                captured = self.helper["frame_capture"](run, terminal.frame, Path(temp), state, (46, 30), None)
                self.assertEqual(captured["ok"], expected)
                self.assertEqual((Path(temp) / captured["files"]["txt"]).read_text(), text)

    def test_frame_terminal_receives_initial_size_and_theme(self):
        scenario = {"sizes": ["100x30"], "states": [{"name": "empty", "open": "overview", "steps": [], "theme": "day"}]}
        calls, _records = self.run_frames_scenario(scenario)
        self.assertEqual([call for call in calls if call[0] == "open"], [("open", "empty", (100, 30), "day")])
        self.assertNotIn("tmux", repr(calls))

    def test_comma_sizes_at_both_levels_execute_two_sizes_and_cli_sizes_pick_among_a_states_own(self):
        scenario = {"sizes": "100x30,46x30", "states": [
            {"name": "default", "open": "overview", "steps": []},
            {"name": "pinned", "open": "overview", "steps": [], "sizes": "46x30,100x30"},
        ]}
        cases = ((None, [(100, 30), (46, 30)], [(46, 30), (100, 30)]),
                 ("90x20,50x15", [(90, 20), (50, 15)], [(46, 30), (100, 30)]),
                 ("100x30,46x30", [(100, 30), (46, 30)], [(46, 30), (100, 30)]),
                 ("100x30,90x20", [(100, 30), (90, 20)], [(100, 30)]))
        for override, default, pinned in cases:
            with self.subTest(override=override):
                calls, records = self.run_frames_scenario(scenario, override)
                self.assertEqual([r["size"] for r in records], [f"{w}x{h}" for w, h in default + pinned])
                expected = []
                for sizes in (default, pinned):
                    expected.append(COMPOSER + "\n")
                    expected.extend(f"Resized {w}x{h}\n" for w, h in sizes[1:])
                self.assertEqual([call[1] for call in calls if call[0] == "saved"], expected)

    def test_failed_capture_makes_the_command_fail(self):
        scenario = {"sizes": ["100x30"], "states": [{"name": "working", "open": "overview", "steps": []}]}
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as result:
            self.run_frames_scenario(scenario, capture_ok=False)
        self.assertEqual(result.exception.code, 1)

    def test_only_leaves_out_states_the_selected_one_does_not_need(self):
        scenario = {"sizes": ["100x30"], "states": [
            {"name": "earlier", "open": "overview", "cast": [
                {"label": "Earlier chat", "workspace": "code/rui", "mode": "bypass", "messages": ["hello"]}],
             "steps": [{"text": "archive"}, {"wait": "archived"}]},
            {"name": "chosen", "open": "overview", "steps": []},
        ]}
        calls, records = self.run_frames_scenario(scenario, only="chosen")
        self.assertEqual([call for call in calls if call[0] in ("seed", "new run", "open")],
                         [("new run",), ("open", "chosen", (100, 30), "night")])
        self.assertEqual([r["name"] for r in records], ["chosen"])

    def test_only_unknown_lists_valid_states(self):
        command = self.helper["cmd_frames"]
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "scenario.json"
            path.write_text(json.dumps({"sizes": ["100x30"], "states": [
                {"name": "valid", "open": "overview", "steps": []}]}))
            args = types.SimpleNamespace(scenario=str(path), sizes=None, only="bad")
            with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                command(args)
            self.assertIn("unknown states: bad; valid states: valid", err.getvalue())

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

    def test_a_state_sees_only_its_own_and_its_needed_states_chats(self):
        data = self.scenario()
        data["states"].append({"name": "later", "open": "Fix it", "steps": []})
        with self.assertRaisesRegex(ValueError, "later: unknown cast label in open: Fix it"):
            self.helper["validate_scenario"](data)
        data["states"][-1].update(open="overview", steps=[{"wait": "Fix it"}])
        with self.assertRaisesRegex(ValueError, "later: waits for chats of states it does not need: Fix it"):
            self.helper["validate_scenario"](data)
        data["states"].insert(2, {"name": "between", "open": "overview", "needs": ["chat"], "steps": []})
        data["states"][-1]["needs"] = ["between"]
        self.helper["validate_scenario"](data)

    def test_frames_preserve_occupied_output_before_starting_a_run_or_worker(self):
        parallel = self.helper["frames_in_parallel"]

        def unexpected(*_args, **_kwargs):
            self.fail("started capture in an occupied output directory")

        for jobs, artifact in ((1, "empty@140x40.png"), (1, "pairs.json"), (1, "scenario.json"),
                               (2, ".shard-0/frames.json"), (2, ".notes")):
            with self.subTest(jobs=jobs, artifact=artifact), tempfile.TemporaryDirectory() as temp:
                out = Path(temp) / "out"
                old = out / artifact
                old.parent.mkdir(parents=True)
                old.write_bytes(b"previous")
                hooks = {"frame_run": unexpected, "frames_in_parallel": lambda *a: parallel(*a, spawn=unexpected)}
                with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as refused:
                    self.run_frames_command(Path(temp), self.scenario(), hooks, out=str(out), jobs=jobs)
                self.assertEqual(refused.exception.code, 2)
                self.assertIn("output must be empty", err.getvalue())
                self.assertEqual({p: p.read_bytes() for p in out.rglob("*") if p.is_file()}, {old: b"previous"})

    def test_default_frame_output_keeps_failed_attempts_separate_when_the_clock_repeats(self):
        parallel = self.helper["frames_in_parallel"]

        def crashed(*_args, **_kwargs):
            return types.SimpleNamespace(wait=lambda: 1)

        with tempfile.TemporaryDirectory() as temp:
            hooks = {"time": types.SimpleNamespace(strftime=lambda _fmt: "same-second"),
                     "frames_in_parallel": lambda *a: parallel(*a, spawn=crashed)}
            outputs = []
            for _ in range(2):
                with contextlib.redirect_stdout(io.StringIO()) as stdout, self.assertRaises(SystemExit) as failed:
                    self.run_frames_command(Path(temp), self.scenario(), hooks, jobs=2)
                self.assertEqual(failed.exception.code, 1)
                outputs.append(Path(stdout.getvalue().strip()))
            self.assertNotEqual(*outputs)
            for out in outputs:
                self.assertTrue((out / "frames.json").is_file())

    def test_parallel_frames_capture_the_saved_recipe_when_the_source_changes(self):
        recipe = r'''{"sizes": "80x24", "states": [
            {"name": "default", "open": "overview", "steps": [], "note": "\u007bdivider}"},
            {"name": "pinned", "open": "overview", "steps": [], "note": "\u007brule}", "sizes": "80x24"}
        ]}'''
        parallel = self.helper["frames_in_parallel"]

        def spawn(argv, **_kwargs):
            (root / "scenario.json").write_text(recipe.replace("80x24", "120x30"))
            self.helper["main"](argv[2:])
            return types.SimpleNamespace(wait=lambda: 0)

        def capture(_args, run, _build, out, state, records, **_kwargs):
            for size in state["sizes"]:
                records.append(self.helper["frame_capture"](run, committed("ready", *size), out, state, size, None))
            return False

        for override, sizes in ((None, ["80x24"]), ("100x30,46x30", ["100x30", "46x30"])):
            with self.subTest(override=override), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                out = root / "out"
                run = types.SimpleNamespace(meta={"sha": "a" * 40}, evidence=root, cleanup_failed=False)
                hooks = {"frame_run": lambda *_: contextlib.nullcontext((run, None)), "frame_state": capture,
                         "frames_in_parallel": lambda *args: parallel(*args, spawn=spawn)}
                with contextlib.redirect_stdout(io.StringIO()):
                    self.run_frames_command(root, recipe, hooks, out=str(out), jobs=2, sizes=override)
                saved = json.loads((out / "scenario.json").read_text())
                records = json.loads((out / "frames.json").read_text())
                expected = [("default", size, "{divider}") for size in sizes] + [("pinned", "80x24", "{rule}")]
                self.assertEqual([(s["name"], size, s["note"]) for s in saved["states"] for size in s["sizes"]], expected)
                self.assertEqual([(r["name"], r["size"], r["note"]) for r in records], expected)
                self.assertTrue(all(r["ok"] for r in records))

    def test_parallel_frames_leave_unrelated_files_alone_when_workers_exit_without_output(self):
        scenario = self.helper["validate_scenario"](self.scenario())
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            args = types.SimpleNamespace(sha="a" * 40, scenario=None, sizes=None, out=temp, no_png=True, keep=False)
            other = out / ".shard-0" / "notes"

            def crashed(*_args, **_kwargs):
                other.parent.mkdir(exist_ok=True)
                other.write_bytes(b"unrelated")
                return types.SimpleNamespace(wait=lambda: 9)

            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as failed:
                self.helper["frames_in_parallel"](args, scenario, {"empty", "chat"}, 2, spawn=crashed)
            self.assertEqual(failed.exception.code, 1)
            self.assertEqual(other.read_bytes(), b"unrelated")
            self.assertEqual(self.helper["load_scenario"](out / "scenario.json"), scenario)

    def capture_retry_and_peers(self, root, out, worker=None, *, after_write=None):
        scenario = {"sizes": ["140x40", "46x30"], "states": [
            {"name": "retry", "upgrade": "failure", "open": "overview", "steps": []},
            {"name": "other", "open": "overview", "steps": []},
            {"name": "last", "upgrade": "current", "open": "overview", "steps": []},
        ]}
        run = types.SimpleNamespace(meta={"sha": "a" * 40, "upgrade_previous_instance": "old"}, evidence=root,
                                    home=root, store=root, cleanup_failed=False, rui_cmd=host_cli({"serving": True}))

        def terminal(_run, _state, size):
            initial = "Chats  Archived\nSettings\nUpdate failed"
            target = self.committed_terminal(initial, size)
            def resize(size):
                target.size = size
                target.paint(initial)
            target.resize = resize
            target.mouse = lambda _: target.paint("Updating…")
            return target

        write = Path.write_text
        def write_and_repaint(path, text, *args, **kwargs):
            result = write(path, text, *args, **kwargs)
            if after_write and path.suffix == ".txt":
                after_write(path, run.terminal)
            return result

        def upgrade(run, state, _build):
            gate = types.SimpleNamespace(entered=types.SimpleNamespace(is_set=lambda: True), release=types.SimpleNamespace(
                set=lambda: run.terminal.paint("╰──── Settings ─── Rui footprint 2 MB╯")))
            releases = types.SimpleNamespace(status={}, gate_archive=lambda: gate)
            return contextlib.nullcontext((run, state, (releases, None, "1.0.0")))

        def steps(run, terminal, actions, **_kwargs):
            run.terminal = terminal
            if actions:
                terminal.paint("Version · up to date")
            return False, None

        def spawn(argv, **_kwargs):
            self.helper["main"](argv[2:])
            shard = Path(argv[argv.index("--out") + 1])
            code = worker(shard)
            return types.SimpleNamespace(wait=lambda: code)

        parallel = self.helper["frames_in_parallel"]
        hooks = {"frame_run": lambda *_: contextlib.nullcontext((run, None)), "FrameTerminal": terminal,
                 "seed_cast": lambda *_a, **_kw: None, "frame_steps": steps, "frame_upgrade_run": upgrade,
                 "require_upgrade_fixture_user": lambda: None, "upgrade_actor": lambda _: None,
                 "frame_pause_owned_host": lambda _: None, "frame_drive_upgrade": lambda *_: None,
                 "frames_in_parallel": lambda *args: parallel(*args, spawn=spawn)}
        with contextlib.redirect_stdout(io.StringIO()), patch.object(Path, "write_text", write_and_repaint):
            self.run_frames_command(root, scenario, hooks, out=str(out), jobs=2 if worker else 1)

    def test_retry_generations_identify_the_saved_cells_even_if_output_triggers_a_repaint(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            def capture(name, repaint=None):
                out = root / name
                def advance(path, terminal):
                    if path.name == repaint:
                        terminal.paint("Update failed after capture")
                self.capture_retry_and_peers(root, out, after_write=advance)
                primary = next(row for row in json.loads((out / "frames.json").read_text()) if "journey" in row["files"])
                path = out / primary["files"]["journey"]
                journey = json.loads(path.read_text())
                def evidence(folder, row):
                    return row["cells_sha256"], [(folder / row["files"][ext]).read_bytes() for ext in ("txt", "ansi", "html")]
                saved = [evidence(out, primary)] + [evidence(path.parent, row) for row in journey["records"]]
                return [step["generation"] for step in journey["steps"]], saved

            generations, control = capture("control")
            self.assertEqual(generations, [2, 3, 4, 5])
            for name, expected in (("retry", [2, 4, 5, 6]), ("retry-updating", [2, 3, 5, 6]),
                                   ("retry-completed", [2, 3, 4, 6]), ("settings-version-up-to-date", [2, 3, 4, 5])):
                with self.subTest(during=name):
                    generations, saved = capture(name, name + "@46x30.txt")
                    self.assertEqual(saved, control)
                    self.assertEqual(generations, expected)

    def test_failed_primary_output_keeps_the_retry_evidence_for_that_selection(self):
        def block_ansi(path, terminal):
            if path.name == "retry@46x30.txt":
                path.with_suffix(".ansi").mkdir(exist_ok=True)
                terminal.paint("Update failed after capture")

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            out = root / "retry"
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failed:
                self.capture_retry_and_peers(root, out, after_write=block_ansi)
            self.assertEqual(failed.exception.code, 1)
            primary = next(r for r in json.loads((out / "frames.json").read_text())
                           if r["name"] == "retry" and r["size"] == "46x30")
            self.assertFalse(primary["ok"])
            self.assertIn("retry@46x30.ansi", primary["reason"])
            self.assertIn("Update failed\n", (out / "retry@46x30.txt").read_text())
            path = out / primary["files"]["journey"]
            journey = json.loads(path.read_text())
            self.assertEqual(journey["steps"][0]["generation"], 2)
            self.assertEqual(len(journey["records"]), 3)
            self.assertTrue(all(row["ok"] for row in journey["records"]))

    def test_retry_evidence_survives_parallel_capture_shot_merge_and_baseline_copy(self):
        def journey(out):
            folder = out / "journeys/retry"
            return {p.name: p.read_bytes() for p in folder.iterdir()}

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            serial, parallel, merged = root / "serial", root / "parallel", root / "merged"
            self.capture_retry_and_peers(root, serial)
            expected = journey(serial)
            data = json.loads(expected["journey.json"])
            self.assertEqual(data["selected"], str((root / ".local/bin/rui").resolve()))
            self.assertEqual([step["generation"] for step in data["steps"]], [2, 3, 4, 5])
            self.assertEqual([expected[r["files"]["txt"]].decode().strip() for r in data["records"]],
                             ["Updating…", "╰──── Settings ─── Rui footprint 2 MB╯", "Version · up to date"])
            self.assertEqual(len(expected), 10)
            self.assertEqual(len({r["cells_sha256"] for r in data["records"]}), 3)
            self.capture_retry_and_peers(root, parallel, lambda _: 0)
            self.assertEqual((parallel / "frames.json").read_bytes(), (serial / "frames.json").read_bytes())
            records = json.loads((serial / "frames.json").read_text())
            self.assertEqual([r["files"]["journey"] for r in records if "journey" in r["files"]],
                             ["journeys/retry/journey.json"])
            (serial / "shots.json").write_text(json.dumps(records))
            with contextlib.redirect_stdout(io.StringIO()):
                self.helper["cmd_shots_merge"](types.SimpleNamespace(directories=[serial], out=merged, baseline=serial))
            for out in (parallel, merged, merged / "baseline"):
                with self.subTest(out=out.name):
                    self.assertEqual(journey(out), expected)
                    for row in records:
                        for path in row["files"].values():
                            self.assertEqual((out / path).read_bytes(), (serial / path).read_bytes())
            diff = json.loads((merged / "diff.json").read_text())
            self.assertEqual([r["before"]["files"]["journey"] for r in diff["changed"] if "journey" in r["before"]["files"]],
                             ["baseline/journeys/retry/journey.json"])
            for record in records:
                record["files"].pop("journey", None)
            legacy = self.helper["copy_shot_files"](records[::-1], serial, root / "legacy")
            self.assertEqual(journey(root / "legacy"), expected)
            self.assertEqual([(r["size"], r["files"]["journey"]) for r in legacy if "journey" in r["files"]],
                             [("46x30", "journeys/retry/journey.json")])
            self.assertTrue(all("journey" not in r["files"] for r in records))

    def test_parallel_frames_require_the_assigned_build_and_consistent_outcome_on_every_frame(self):
        for field, value in (("sha", "b" * 40), ("status", "failed")):
            for retry in (False, True):
                with self.subTest(field=field, retry=retry), tempfile.TemporaryDirectory() as temp:
                    root = Path(temp)
                    out = root / "out"

                    def worker(shard):
                        if (shard / "journeys").exists():
                            path = shard / ("journeys/retry/journey.json" if retry else "frames.json")
                            data = json.loads(path.read_text())
                            rows = data["records"] if retry else data
                            rows[1][field] = value
                            path.write_text(json.dumps(data))
                        return 0

                    with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failed:
                        self.capture_retry_and_peers(root, out, worker)
                    self.assertEqual(failed.exception.code, 1)
                    rows = json.loads((out / "frames.json").read_text())
                    self.assertEqual([r["ok"] for r in rows], [not retry, False, True, True, True, True])
                    if retry:
                        self.assertNotIn("journey", rows[1]["files"])
                        self.assertTrue((out / rows[1]["files"]["txt"]).is_file())

    def test_retry_evidence_uses_the_build_of_each_shot_directory(self):
        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()):
            root = Path(temp)
            head, base = root / "head", root / "base"
            journey = "journeys/retry/journey.json"
            for source, build in ((head, "a" * 40), (base, "tree-" + "b" * 64)):
                self.capture_retry_and_peers(root, source)
                rows = json.loads((source / "frames.json").read_text())
                shots = [{key: r[key] for key in ("name", "size", "files", "ok", "reason")} for r in rows]
                (source / "shots.json").write_text(json.dumps(shots))
                meta = {"build": build, "tree": "tree", "recipe_sha256": "c" * 64}
                (source / "shots-meta.json").write_text(json.dumps(meta))
                data = json.loads((source / journey).read_text())
                for shot in data["records"]:
                    shot["sha"] = build
                (source / journey).write_text(json.dumps(data))

            for source in (head, base):
                with self.subTest(source=source.name):
                    path = source / "shots-meta.json"
                    saved = path.read_bytes()
                    path.write_text(json.dumps({**json.loads(saved), "build": "d" * 40}))
                    args = types.SimpleNamespace(directories=[head], out=root / ("bad-" + source.name), baseline=base)
                    with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failed:
                        self.helper["cmd_shots_merge"](args)
                    self.assertEqual(failed.exception.code, 2)
                path.write_bytes(saved)

            out = root / "merged"
            self.helper["cmd_shots_merge"](types.SimpleNamespace(directories=[head], out=out, baseline=base))
            self.assertEqual((out / journey).read_bytes(), (head / journey).read_bytes())
            self.assertEqual((out / "baseline" / journey).read_bytes(), (base / journey).read_bytes())

    def test_parallel_frames_keep_valid_formats_and_report_each_invalid_reference(self):
        for invalid, missing in (("wrong.html", False), (None, True)):
            with self.subTest(invalid=invalid), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                out = root / "out"

                def worker(shard):
                    path = shard / "frames.json"
                    rows = json.loads(path.read_text())
                    if rows[0]["name"] == "other":
                        row = rows[0]
                        row.update(ok=False, status="failed", reason="timeout")
                        row["files"]["html"] = invalid
                        if missing:
                            (shard / row["files"]["ansi"]).unlink()
                        path.write_text(json.dumps(rows))
                    return 0

                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failed:
                    self.capture_retry_and_peers(root, out, worker)
                self.assertEqual(failed.exception.code, 1)
                rows = json.loads((out / "frames.json").read_text())
                self.assertEqual([r["ok"] for r in rows], [True, True, False, True, True, True])
                row = rows[2]
                self.assertEqual(set(row["files"]), {"txt"} if missing else {"txt", "ansi"})
                self.assertTrue(all((out / path).is_file() for path in row["files"].values()))
                self.assertIn("timeout", row["reason"])
                self.assertIn("html", row["reason"])
                if missing:
                    self.assertIn("ansi", row["reason"])

    def test_parallel_frames_restore_a_complete_journey_link_on_the_last_requested_viewport(self):
        def worker(shard):
            path = shard / "frames.json"
            rows = json.loads(path.read_text())
            for row in rows:
                row["files"].pop("journey", None)
            path.write_text(json.dumps(rows[::-1]))
            return 0

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            out = root / "out"
            self.capture_retry_and_peers(root, out, worker)
            rows = json.loads((out / "frames.json").read_text())
            link = "journeys/retry/journey.json"
            self.assertEqual([(r["name"], r["size"], r["files"]["journey"]) for r in rows if "journey" in r["files"]],
                             [("retry", "46x30", link)])
            self.assertTrue((out / link).is_file())
            self.assertEqual((out / "index.html").read_text().count(f'href="{link}"'), 1)

    def test_parallel_frames_report_every_assigned_size_and_keep_valid_siblings(self):
        expected = [(name, size) for name in ("retry", "other", "last") for size in ("140x40", "46x30")]
        for fault, failures in (("partial", [4, 5]), ("missing file", [1]), ("missing format", [1]),
                                ("duplicate", [1]), ("extra", []), ("malformed", [1]), ("invalid JSON", [0, 1, 4, 5]),
                                ("no terminal", [0, 1]), ("diagnostic", [1]), ("partial retry", [0, 1]),
                                ("missing journey", [0, 1]), ("missing retry file", [0, 1]), ("short retry", [0, 1])):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                out = root / "out"

                def worker(shard):
                    manifest = shard / "frames.json"
                    rows = json.loads(manifest.read_text())
                    if rows[0]["name"] != "retry":
                        return 0
                    journey = shard / "journeys/retry"
                    if fault == "partial":
                        rows = rows[:2]
                    elif fault == "missing file":
                        (shard / rows[1]["files"]["txt"]).unlink()
                    elif fault == "missing format":
                        del rows[1]["files"]["html"]
                    elif fault == "duplicate":
                        rows.append(rows[1])
                    elif fault == "extra":
                        rows.append({**rows[1], "name": "other", "files": {}})
                    elif fault == "malformed":
                        rows[1]["files"] = []
                    elif fault == "invalid JSON":
                        manifest.write_text("[")
                        return 9
                    elif fault == "no terminal":
                        for row in rows[:2]:
                            row.update(ok=False, status="failed", files={}, reason="no terminal")
                        shutil.rmtree(journey)
                    elif fault == "diagnostic":
                        rows[1].update(ok=False, status="failed", reason="capture failed")
                        (shard / rows[1]["files"]["html"]).unlink()
                    elif fault in ("partial retry", "short retry"):
                        data = json.loads((journey / "journey.json").read_text())
                        data.update(steps=data["steps"][:2], records=data["records"][:1])
                        (journey / "journey.json").write_text(json.dumps(data))
                        if fault == "partial retry":
                            for row in rows[:2]:
                                row.update(ok=False, status="failed", reason="retry interrupted")
                    elif fault == "missing journey":
                        shutil.rmtree(journey)
                    elif fault == "missing retry file":
                        (journey / "retry-completed@46x30.txt").unlink()
                    manifest.write_text(json.dumps(rows[::-1]))
                    return 9 if fault == "partial" else 0

                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failed:
                    self.capture_retry_and_peers(root, out, worker)
                self.assertEqual(failed.exception.code, 1)
                rows = json.loads((out / "frames.json").read_text())
                self.assertEqual([(r["name"], r["size"]) for r in rows], expected)
                self.assertEqual([i for i, r in enumerate(rows) if not r["ok"]], failures)
                for i, row in enumerate(rows):
                    self.assertEqual(row["status"], "failed" if i in failures else "ok")
                    self.assertTrue(all((out / f).is_file() for f in row["files"].values()))
                    if i in failures:
                        self.assertTrue(row["reason"])
                    else:
                        self.assertIn("Settings", (out / row["files"]["txt"]).read_text())
                if fault == "no terminal":
                    self.assertEqual([r["reason"] for r in rows[:2]], ["no terminal"] * 2)
                if fault == "diagnostic":
                    self.assertIn("capture failed", rows[1]["reason"])
                    self.assertIn("txt", rows[1]["files"])
                if fault == "partial retry":
                    self.assertEqual([r["reason"] for r in rows[:2]], ["retry interrupted"] * 2)
                    self.assertEqual(len(list((out / "journeys/retry").iterdir())), 4)
                if fault == "missing retry file":
                    self.assertTrue(list(out.glob(".shard-*/**/journeys/retry/journey.json")))

    def test_parallel_rendering_keeps_text_but_requires_requested_png_and_first_size_gif(self):
        scenario = self.helper["validate_scenario"]({"sizes": ["80x24", "46x30"], "states": [
            {"name": "checkpoint", "open": "overview", "steps": []},
            {"name": "recorded", "record": True, "open": "overview", "steps": []},
            {"name": "no-movie", "record": True, "open": "overview", "steps": []},
        ]})
        states = {s["name"]: s for s in scenario["states"]}
        run = types.SimpleNamespace(meta={"sha": "a" * 40})

        def spawn(argv, **_kwargs):
            shard = Path(argv[argv.index("--out") + 1])
            shard.mkdir()
            rows = []
            for name in argv[argv.index("--only") + 1].split(","):
                for size in states[name]["sizes"]:
                    row = self.helper["frame_capture"](run, committed(name, *size), shard, states[name], size, None)
                    if name != "checkpoint":
                        row["files"]["png"] = f"{name}@{row['size']}.png"
                        (shard / row["files"]["png"]).write_bytes(b"png")
                    if name == "recorded" and size == (80, 24):
                        row["files"]["gif"] = "recorded@80x24.gif"
                        (shard / row["files"]["gif"]).write_bytes(b"gif")
                    rows.append(row)
            (shard / "frames.json").write_text(json.dumps(rows))
            return types.SimpleNamespace(wait=lambda: 0)

        with tempfile.TemporaryDirectory() as temp:
            args = types.SimpleNamespace(out=temp, no_png=False, keep=False, sha=run.meta["sha"])
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit) as failed:
                self.helper["frames_in_parallel"](args, scenario, set(states), 2, spawn)
            self.assertEqual(failed.exception.code, 1)
            rows = json.loads((Path(temp) / "frames.json").read_text())
            self.assertEqual([r["ok"] for r in rows], [False, False, True, True, False, True])
            self.assertEqual((Path(temp) / rows[2]["files"]["gif"]).read_bytes(), b"gif")
            for row in rows:
                self.assertEqual((Path(temp) / row["files"]["txt"]).read_text(), row["name"] + "\n")

    def test_parallel_frames_keep_upgrades_together_and_merge_in_scenario_order(self):
        scenario = {"sizes": ["100x30"], "states": [
            {"name": "one", "open": "overview", "steps": []},
            {"name": "up-a", "upgrade": "current", "open": "overview", "steps": []},
            {"name": "two", "open": "overview", "steps": []},
            {"name": "up-b", "upgrade": "available", "open": "overview", "steps": []},
            {"name": "three", "open": "overview", "steps": []},
        ]}
        groups = []
        capture = self.helper["frame_capture"]

        class Child:
            def __init__(self, argv, **_kwargs):
                group = argv[argv.index("--only") + 1].split(",")
                groups.append(group)
                shard = Path(argv[argv.index("--out") + 1])
                shard.mkdir(parents=True)
                (shard / "scenario.json").write_text("{}")
                run = types.SimpleNamespace(meta={"sha": args.sha})
                records = [capture(run, committed(name, 100, 30), shard,
                                   {"name": name, "steps": []}, (100, 30), None) for name in group]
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
            self.assertEqual((out / "two@100x30.txt").read_text(), "two\n")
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

    def test_needs_name_earlier_states(self):
        for needs in (["later"], ["missing"], ["self"], "earlier"):
            data = {"sizes": ["100x30"], "states": [
                {"name": "earlier", "open": "overview", "steps": []},
                {"name": "self", "open": "overview", "needs": needs, "steps": []},
                {"name": "later", "open": "overview", "steps": []},
            ]}
            with self.subTest(needs=needs), self.assertRaisesRegex(ValueError, "needs must name earlier states"):
                self.helper["validate_scenario"](data)

    def test_a_failing_state_fails_the_run_only_when_selected(self):
        scenario = {"sizes": ["100x30"], "states": [
            {"name": "earlier", "open": "overview", "steps": []},
            {"name": "selected", "open": "overview", "steps": []},
        ]}
        calls, records = self.run_frames_scenario(scenario, only="selected", failing_state="earlier")
        self.assertEqual([r["name"] for r in records], ["selected"])
        self.assertTrue(records[0]["ok"])
        self.assertEqual([call[1] for call in calls if call[0] == "open"], ["selected"])
        for only in (None, "earlier,selected", "earlier"):
            with self.subTest(only=only), contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit) as result:
                self.run_frames_scenario(scenario, only=only, failing_state="earlier")
            self.assertEqual(result.exception.code, 1)

    def test_expectation_defaults_to_last_wait_without_a_later_action(self):
        policy = self.helper["frame_expectations"]
        for suffix in ([], [{"sleep": 0.1}], [{"gone": "Loading"}],
                       [{"keys": ["PgDn"]}, {"wait": "After scrolling"}]):
            state = {"name": "default-policy", "steps": [{"wait": "Earlier"}, {"wait": "Before"}, *suffix]}
            expected = ["After scrolling"] if suffix and "wait" in suffix[-1] else ["Before"]
            self.assertEqual(policy(state), expected)
            data = self.scenario()
            data["states"][1] = {**data["states"][1], **state}
            self.assertEqual(self.helper["validate_scenario"](data)["states"][1]["expect"], expected)

    def test_validation_rejects_all_actions_after_last_wait_before_allocating(self):
        actions = [{"mouse": {"at": "Target", "do": "move"}}, {"keys": ["PgDn"]}, {"text": "new draft"},
                   {"send": {"to": "Fix it", "text": "new message"}}, {"host": "pause"}]
        command = self.helper["cmd_frames"]
        for action in actions:
            with self.subTest(action=action), tempfile.TemporaryDirectory() as temp:
                data = self.scenario()
                data["states"][1]["steps"] = [{"wait": "Before"}, action]
                with self.assertRaisesRegex(ValueError, "chat.*expect"):
                    self.helper["frame_expectations"](data["states"][1])
                with self.assertRaisesRegex(ValueError, "chat.*expect"):
                    self.helper["validate_scenario"](data)
                path = Path(temp) / "scenario.json"
                path.write_text(json.dumps(data))
                args = types.SimpleNamespace(scenario=str(path), sizes=None)
                err = io.StringIO()
                with patch.dict(command.__globals__, {"cmd_new": unittest.mock.Mock()}), \
                        contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as result:
                    allocate = command.__globals__["cmd_new"]
                    command(args)
                self.assertEqual(result.exception.code, 2)
                allocate.assert_not_called()
                self.assertIn("chat", err.getvalue())
                self.assertIn("expect", err.getvalue())

    def test_explicit_expectation_after_an_action_overrides_the_old_wait(self):
        for action in ({"keys": ["PgDn"]}, {"text": "new draft"},
                       {"send": {"to": "Fix it", "text": "new message"}}, {"host": "pause"}):
            for expect in ("After", ["After", "Other content"], []):
                with self.subTest(action=action, expect=expect):
                    data = self.scenario()
                    state = data["states"][1]
                    state.update(steps=[{"wait": "Before"}, action], expect=expect)
                    expected = [expect] if isinstance(expect, str) else expect
                    self.assertEqual(self.helper["frame_expectations"](state), expected)
                    self.assertEqual(self.helper["validate_scenario"](data)["states"][1]["expect"], expected)

    def test_capture_after_scrolling_can_pass_without_the_original_wait_heading(self):
        data = self.scenario()
        data["states"][1].update(steps=[{"wait": "This Session"}, {"keys": ["PgDn"]}], expect="New Sessions")
        state = self.helper["validate_scenario"](data)["states"][1]
        for screen, ok in (("New Sessions\n Model: example\n", True), ("This Session\n", False)):
            with self.subTest(screen=screen), tempfile.TemporaryDirectory() as temp:
                run = types.SimpleNamespace(meta={"sha": "a" * 40})
                out = Path(temp)
                record = self.helper["frame_capture"](run, committed(screen), out, state, (100, 20), None)
                self.assertEqual(record["ok"], ok)
                self.assertEqual(record["reason"], None if ok else "state left before capture: New Sessions")
                if ok:
                    self.assertNotIn("This Session", (out / record["files"]["txt"]).read_text())
                    self.assertIn("New Sessions", (out / record["files"]["txt"]).read_text())

    def test_background_expectations_validate_before_launch(self):
        for value in ({"What shall we work on?": "#e6ddc8"}, {"New Session": "#ABCDEF"}, {}):
            data = self.scenario()
            data["states"][0]["expect_background"] = value
            self.assertEqual(self.helper["validate_scenario"](data)["states"][0]["expect_background"], value)
        for value in (None, [], "#ffffff", {"": "#ffffff"}, {"a\nb": "#ffffff"},
                      {"a\rb": "#ffffff"}, {"a\0b": "#ffffff"}, {"x": "ffffff"},
                      {"x": "#fff"}, {"x": "#gggggg"}, {"x": None}):
            data = self.scenario()
            data["states"][0]["expect_background"] = value
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "expect_background"):
                self.helper["validate_scenario"](data)

    def test_background_assertion_checks_committed_marker_cells_at_both_widths(self):
        marker = "What shall we work on?"
        for color, ground in (("e6ddc8", "f3eee2"), ("1a2246", "121933")):
            for width, prefix in ((140, "sidebar │ "), (46, " ")):
                for bad in (None, 0, len(marker) - 1):
                    with self.subTest(color=color, width=width, bad=bad), tempfile.TemporaryDirectory() as temp:
                        cells = tuple(Cell(char, None, False, bg=color if index != bad else ground)
                                      for index, char in enumerate(marker))
                        row = tuple(Cell(char, None, False, bg=ground) for char in prefix) + cells
                        frame = Frame(width, 30, Cursor(2, 3), False, (row,), ground, "d4cebf", "d4cebf")
                        state = {"name": "input", "steps": [], "expect": [marker],
                                 "expect_background": {marker: "#" + color}}
                        terminal = types.SimpleNamespace(frame=frame)
                        run = types.SimpleNamespace(meta={"sha": "a" * 40})
                        captured = self.helper["frame_capture"](run, terminal.frame, Path(temp), state, (width, 30), None)
                        self.assertEqual(captured["ok"], bad is None)
                        self.assertEqual(captured["reason"],
                                         None if bad is None else f"{marker!r} must have background=#{color}")
                        self.assertTrue((Path(temp) / captured["files"]["txt"]).exists())
                        observed = []
                        terminal.wait = lambda check, *_args, **_kw: observed.append(check(
                            types.SimpleNamespace(completed=frame.text, frame=frame)))
                        self.helper["frame_ready"](terminal, state)
                        self.assertEqual(observed, [True])
                        self.assertEqual(self.helper["frame_background_failure"](
                            {"expect_background": {"missing": "#" + color}}, frame),
                            "missing background specimen 'missing'")

    def test_old_and_new_placeholder_capture_checks_real_background_cells(self):
        for expected, displayed in (("What shall we work on?", "Type a task"),
                                    ("Type a task", "What shall we work on?")):
            for bad in (False, True):
                with self.subTest(expected=expected, displayed=displayed, bad=bad), tempfile.TemporaryDirectory() as temp:
                    cells = tuple(Cell(char, None, False, bg="000000" if bad and index == len(displayed) - 1 else "121933")
                                  for index, char in enumerate(displayed))
                    frame = Frame(46, 30, Cursor(2, 3), False, (cells,), "121933", "d4cebf", "d4cebf")
                    state = {"name": "input", "steps": [], "expect": [expected],
                             "expect_background": {expected: "#121933"}}
                    result = self.helper["frame_capture"](types.SimpleNamespace(meta={"sha": "a" * 40}),
                        frame, Path(temp), state, (46, 30), None)
                    self.assertEqual(result["ok"], not bad)
                    if bad:
                        self.assertIn("must have background", result["reason"])

    def test_style_expectations_validate_and_check_only_the_span_inside_its_row(self):
        for value in ([], [{"text": "/new", "bold": True}], [{"text": "new", "within": "/new", "foreground": "#ABCDEF"}],
                      [{"text": "/new", "draft": True, "bold": False}]):
            data = self.scenario()
            data["states"][0]["expect_style"] = value
            self.assertEqual(self.helper["validate_scenario"](data)["states"][0]["expect_style"], value)
        for value in (None, {}, [{"text": "x"}], [{"text": "", "bold": True}], [{"text": "x", "bold": 1}],
                      [{"text": "x", "within": "y", "bold": True}], [{"text": "x", "foreground": "#fff"}],
                      [{"text": "x", "bold": True, "unknown": 1}], [{"text": "a\nb", "bold": True}],
                      [{"text": "x", "draft": 1, "bold": True}]):
            data = self.scenario()
            data["states"][0]["expect_style"] = value
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "expect_style"):
                self.helper["validate_scenario"](data)
        row_text, ink, body = " › /new", "1f2d6b", "2f2b25"
        for bad in (None, 3, 4):
            with self.subTest(bad=bad):
                row = tuple(Cell(char, None, index == 5 or index == 4 and bad != 4,
                                 fg_rgb=ink if index >= 3 and not (bad == 3 and index == 3) else body)
                            for index, char in enumerate(row_text))
                frame = Frame(46, 30, Cursor(0, 0), False, (row,), "f3eee2", body, body)
                state = {"expect_style": [{"text": "/new", "within": "› /new", "foreground": "#" + ink},
                                          {"text": "ne", "within": "› /new", "bold": True}]}
                failure = self.helper["frame_style_failure"](state, frame)
                self.assertEqual(failure, None if bad is None else
                                 "'/new' in '› /new' must have foreground=#1f2d6b" if bad == 3 else
                                 "'ne' in '› /new' must have bold=True")
        self.assertEqual(self.helper["frame_style_failure"](
            {"expect_style": [{"text": "missing", "bold": True}]}, committed("Row")), "missing style specimen 'missing'")
        listed = tuple(Cell(char, None, False, fg_rgb=body) for char in "  /new            start a new chat")
        typed = tuple(Cell(char, None, False, fg_rgb=ink) for char in "/new")
        state = {"expect_style": [{"text": "/new", "draft": True, "foreground": "#" + ink}]}
        for cursor, failure in ((Cursor(4, 1), None), (Cursor(4, 0), "'/new' must have foreground=#1f2d6b"),
                                (Cursor(0, 2), "missing style specimen '/new' in the draft")):
            with self.subTest(cursor=cursor):
                frame = Frame(46, 30, cursor, True, (listed, typed, ()), "f3eee2", body, body)
                self.assertEqual(self.helper["frame_style_failure"](state, frame), failure)
        unscoped = {"expect_style": [{"text": "/new", "foreground": "#" + ink}]}
        self.assertEqual(self.helper["frame_style_failure"](unscoped, Frame(46, 30, Cursor(4, 1), True, (listed, typed),
                                                                            "f3eee2", body, body)),
                         "'/new' must have foreground=#1f2d6b")

    def test_capture_expectations_over_sizes_and_state_transitions(self):
        capture = self.helper["frame_capture"]
        cases = [
            ("stop-clean", {"steps": [{"wait": "▪ Stopped"}], "absent": ["Stopping"]},
             ["▪ Stopped", "▪ Stopped"], [None, None]),
            ("stop-stale", {"steps": [{"wait": "▪ Stopped"}], "absent": ["Stopping"]},
             ["▪ Stopped  Stopping…", "▪ Stopped  Stopping…"],
             ["unexpected on screen: Stopping", "unexpected on screen: Stopping"]),
            ("raw-archive-id", {"steps": [], "absent": ["{session:Archive audit}"]},
             ["Archived tz05sr", "Archived Archive audit"],
             ["unexpected on screen: tz05sr", None]),
            ("stable", {"steps": [{"wait": "earlier"}, {"wait": "Ready"}]},
             ["Ready", "Ready"], [None, None]),
            ("transient", {"steps": [{"wait": "Working"}]},
             ["Working", "Finished"], [None, "state left before capture: Working"]),
            ("empty-expect", {"steps": [{"wait": "Working"}], "expect": []},
             ["Finished", "Finished"], [None, None]),
            ("explicit-list", {"steps": [{"wait": "irrelevant"}], "expect": ["Working", "Docs"]},
             ["Working Docs", "Working"], [None, "state left before capture: Docs"]),
            ("explicit-text", {"steps": [{"wait": "irrelevant"}], "expect": "Working"},
             ["Working", "Working"], [None, None]),
        ]
        for name, policy, screens, reasons in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as temp:
                out = Path(temp)
                state = {"name": name, **policy}
                run = types.SimpleNamespace(meta={"sha": "a" * 40, "sessions": {"Archive audit": "tz05sr"}})
                records = []
                for size, screen, reason in zip(((100, 30), (46, 30)), screens, reasons):
                    frame = committed(screen, *size)
                    record = capture(run, frame, out, state, size, None)
                    records.append(record)
                    self.assertEqual(record["reason"], reason)
                    self.assertEqual(record["ok"], reason is None)
                    self.assertEqual(record["status"], "ok" if reason is None else "failed")
                    self.assertEqual((out / record["files"]["txt"]).read_text(), screen + "\n")
                    self.assertEqual((out / record["files"]["ansi"]).read_text(), self.helper["cells_render"](frame)[1])
                    self.assertIn(screen, (out / record["files"]["html"]).read_text())
                self.helper["frames_index"](out, records, False)
                self.assertEqual([r["ok"] for r in json.loads((out / "frames.json").read_text())],
                                 [reason is None for reason in reasons])

    def test_frame_exit_key_allows_dead_pane_but_text_does_not(self):
        steps = self.helper["frame_steps"]
        terminal = types.SimpleNamespace(status=0, write=lambda _data: None)
        exiting, _ = steps(None, terminal, [{"keys": [steps.__globals__["EXIT_KEY"]]}])
        self.assertTrue(exiting)
        with self.assertRaises(self.helper["FrameFailure"]):
            steps(None, terminal, [{"text": "/exit"}])

    def capture_terminal(self, root, terminal, state, sizes, *, fails):
        run = types.SimpleNamespace(meta={"sha": "a" * 40}, evidence=root, cleanup_failed=False)
        hooks = {"FrameTerminal": lambda *_: terminal, "frame_run": lambda *_: contextlib.nullcontext((run, None))}
        scenario = {"sizes": sizes, "states": [state]}
        out = root / "out"
        status = 0
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            try:
                self.run_frames_command(root, scenario, hooks, out=str(out))
            except SystemExit as error:
                status = error.code
        self.assertEqual(status, 1 if fails else 0)
        return json.loads((out / "frames.json").read_text())

    def test_first_frame_asserts_and_writes_the_commit_that_finished_the_steps(self):
        stale, fresh = "▪ Stopped\n   Stopping", "▪ Stopped\n   Stopped"
        for last in ({"wait": "▪ Stopped"}, {"gone": "Working"}):
            for first in (True, False):
                with self.subTest(last=last, first=first), tempfile.TemporaryDirectory() as temp:
                    root = Path(temp)
                    out = root / "out"
                    size = (140, 40)
                    terminal = self.committed_terminal("Chats  Archived\nSettings\nWorking", size)
                    inputs = []
                    def write(data):
                        inputs.append(data)
                        terminal.paint(stale)
                    terminal.write = write
                    pending = iter([fresh])
                    terminal.condition.wait = lambda _timeout: terminal.paint(next(pending))
                    wait = terminal.wait
                    def wait_and_repaint(*args, **kwargs):
                        result = wait(*args, **kwargs)
                        if terminal.frame.text == stale:
                            terminal.paint(fresh if first else stale + "…")
                        elif terminal.frame.text == fresh:
                            terminal.paint("Later refresh")
                        elif terminal.frame.text == "Resized 46x30":
                            terminal.paint("Ready 46x30")
                        return result
                    terminal.wait = wait_and_repaint
                    state = {"name": "stop", "open": "overview", "first_frame": first,
                             "steps": [{"keys": ["C-x"]}, last], "expect": ["▪ Stopped"], "absent": ["Stopping"],
                             "expect_viewport": {"46x30": {"expect": ["46x30"]}}}
                    records = self.capture_terminal(root, terminal, state, ["140x40", "46x30"], fails=first)
                    self.assertEqual(inputs, [b"\x18"])
                    wide, narrow = records
                    self.assertEqual(wide["reason"], "unexpected on screen: Stopping" if first else None)
                    self.assertEqual((out / wide["files"]["txt"]).read_text(), (stale if first else fresh) + "\n")
                    self.assertTrue(narrow["ok"])
                    self.assertEqual((out / narrow["files"]["txt"]).read_text(), "Resized 46x30\n" if first else "Ready 46x30\n")
                    self.assertIn("width:46ch;height:", (out / narrow["files"]["html"]).read_text())

    def test_first_frame_after_mouse_input_without_a_wait_uses_the_current_commit(self):
        initial = "Chats  Archived\nSettings\nOriginal"
        for repaint in (False, True):
            with self.subTest(repaint=repaint), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                terminal = self.committed_terminal(initial, (80, 24))
                terminal.log = root
                terminal.pressed = None
                terminal.capture.mouse = lambda action, *args, **kwargs: action.encode()
                inputs = []
                terminal.write = lambda data, kind: inputs.append(data)
                mouse = terminal.mouse
                def deliver(*args, **kwargs):
                    result = mouse(*args, **kwargs)
                    if repaint:
                        terminal.paint("Clicked")
                    return result
                terminal.mouse = deliver
                state = {"name": "click", "open": "overview", "first_frame": True, "expect": ["Original"],
                         "steps": [{"mouse": {"at": "Settings", "do": "click"}, "repaint": False}]}
                record, = self.capture_terminal(root, terminal, state, ["80x24"], fails=repaint)
                self.assertEqual(inputs, [b"press", b"release"])
                self.assertEqual(record["reason"], "state left before capture: Original" if repaint else None)
                saved = (root / "out" / record["files"]["txt"]).read_text()
                self.assertEqual(saved, "Clicked\n" if repaint else initial + "\n")

    def test_interrupted_output_keeps_the_selected_frame_and_reports_the_failure(self):
        initial = "Chats  Archived\nSettings\nOriginal"
        timeout = [{"text": "start"}, {"wait": "Finished", "timeout": 0}]
        for steps, selected, reason in (([], initial, "interrupted write"),
                                        (timeout, "Pending", "timeout waiting for 'Finished'")):
            with self.subTest(steps=steps), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                terminal = self.committed_terminal(initial, (80, 24))
                terminal.write = lambda data: terminal.paint("Pending")
                write = Path.write_text
                def interrupt(path, text, *args, **kwargs):
                    result = write(path, text, *args, **kwargs)
                    if path.suffix == ".txt" and terminal.frame.text == selected:
                        terminal.paint("Later repaint")
                        raise OSError("interrupted write")
                    return result

                state = {"name": "first", "open": "overview", "first_frame": True, "steps": steps}
                with patch.object(Path, "write_text", interrupt):
                    record, = self.capture_terminal(root, terminal, state, ["80x24"], fails=True)
                self.assertEqual(record["reason"], reason)
                self.assertEqual((root / "out" / record["files"]["txt"]).read_text(), selected + "\n")
                self.assertIn(selected.splitlines()[-1], (root / "out" / record["files"]["html"]).read_text())

    def test_delayed_stop_ending_with_stale_stopping_fails_saved_captures(self):
        state = next(state for state in self.helper["load_scenario"](SCRIPT.with_name("frames.json"))["states"]
                     if state["name"] == "stop")
        settled = f"│ ▪ {state['open']} │\n▪ Stopped"
        stale = settled + "\n   Stopping…\n"
        run = types.SimpleNamespace(meta={"sha": "a" * 40}, store="/unused/store", sid=lambda _label: "session",
                                    rui_cmd=lambda *_args, **_kw: types.SimpleNamespace(returncode=0))
        terminal = types.SimpleNamespace(frame=committed(stale))
        ready = self.helper["frame_ready"]
        def wait(predicate, *_args, **_kwargs):
            self.assertFalse(predicate(types.SimpleNamespace(completed=stale)))
            self.assertTrue(predicate(types.SimpleNamespace(completed=settled)))
        terminal.wait = wait
        ready(terminal, {**state, "first_frame": False})
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            for size in state["sizes"]:
                with self.subTest(size=size):
                    record = self.helper["frame_capture"](run, terminal.frame, out, state, size, None)
                    self.assertFalse(record["ok"])
                    self.assertEqual(record["reason"], "unexpected on screen: Stopping")
                    self.assertEqual((out / record["files"]["txt"]).read_text(), stale)

    def test_first_settled_frame_asserts_its_own_row_not_another_stopped_session(self):
        state = next(state for state in self.helper["load_scenario"](SCRIPT.with_name("frames.json"))["states"]
                     if state["name"] == "stop")
        failure = self.helper["frame_row_failure"]
        row = f"│ ▪ {state['open']} │"
        settled = f"{row}\n│ ▪ Another Session │\n▪ Stopped"
        terminal = self.committed_terminal(settled.replace("▪", "◝", 1), state["sizes"][0])
        observed = self.helper["frame_ready"](terminal, state)
        self.assertIsNotNone(failure(state, observed.frame.text))
        self.assertIsNone(failure(state, settled))
        answer = self.helper["fixture_answer"](state["cast"][0]["messages"][0], 1, "realistic")
        self.assertIsNotNone(failure(state, settled.replace(row, f"{row}\n│   {answer[:30]}… │")))

    def test_chat_frames_require_loaded_sidebar_rows_and_a_footer_on_the_last_row(self):
        states = {state["name"]: state for state in self.helper["load_scenario"](SCRIPT.with_name("frames.json"))["states"]}
        for name in ("chat-no-new-session", "chat-sidebar-rows"):
            state = states[name]
            self.assertIn("+ New chat", state["absent"])
            self.assertIn("alt+i info", state["absent"])
        self.assertEqual(states["chat-no-new-session"]["sizes"][0], (140, 40))
        self.assertIn({"wait": "Schema migration"}, states["chat-no-new-session"]["steps"])
        self.assertEqual(states["chat-sidebar-rows"]["sizes"], [(140, 40)])
        required = self.helper["needed_states"](list(states.values()), {"chat-sidebar-rows"})
        seeded = {entry["label"] for name in required for entry in states[name].get("cast", [])}
        for label in ("Schema migration", "Sidebar chat", "Batch job"):
            self.assertIn(label, states["chat-sidebar-rows"]["expect"])
            self.assertTrue(any(label in title for title in seeded), label)
        failure = self.helper["frame_row_failure"]
        for name in ("chat-no-new-session", "chat-sidebar-rows", "chat-footer-below-half"):
            state = states[name]
            for _, height in state["sizes"]:
                with self.subTest(state=name, height=height):
                    footer = "\n" * (height - 1) + "gpt-6.1-sol · high"
                    self.assertIsNone(failure(state, footer))
                    self.assertIsNotNone(failure(state, footer[1:] + "\n   Settings  │"))
                    self.assertIsNotNone(failure(state, footer[1:] + "\n "))

    def test_panels_chat_info_requires_numeric_context_at_both_sizes(self):
        states = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))["states"]
        state = next(state for state in states if state["name"] == "panels-chat-info")
        self.assertEqual(state["sizes"], [(140, 40), (46, 30)])
        self.assertIn("Context", state["expect"])
        self.assertNotIn("Context", state["absent"])
        self.assertIn("unknown of", state["absent"])
        for text in ("Allowed tools", "Copy last answer", "The retry draft is ready.", "keep this retry draft"):
            self.assertIn(text, state["expect"])
        failure = self.helper["frame_row_failure"]
        self.assertIsNone(failure(state, "Context         18 of 244,800"))
        self.assertIsNotNone(failure(state, "Context         unknown of 244,800"))
        self.assertIsNotNone(failure(state, "Model           gpt-6.1-sol"))

    def test_stop_waits_for_a_running_tool_not_an_approval(self):
        running = self.helper["frame_tool_running"]
        for kind, count, expected in (("tool", "0", False), ("tool", "1", True),
                                      ("tool", "2", True), ("model", "1", False), ("finished", "0", False)):
            with self.subTest(kind=kind, running=count):
                self.assertEqual(running({"work": {"state": {"kind": kind, "running": count}}}), expected)
        self.assertFalse(running({}))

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
            hashes = [capture(run, f, Path(directory), state, (100, 20), None)["cells_sha256"]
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

    def test_frames_before_reuses_both_runs_checks_builds_first_and_keeps_failure(self):
        command = self.helper["cmd_frames"]
        scope = command.__globals__
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "pairs"
            calls = []
            def run(args, scenario, selected):
                calls.append((args.sha, selected, scenario["sizes"], args.record))
                target = Path(args.out)
                record = self.capture(target, sha=args.sha)
                (target / "frames.json").write_text(json.dumps([record]))
                if args.sha == self.base:
                    raise SystemExit(1)
            scenario = Path(directory) / "explicit.json"
            scenario.write_text(json.dumps({"sizes": "140x40,46x30", "states": [
                {"name": "overview", "open": "overview", "steps": []}]}))
            args = types.SimpleNamespace(sha=self.head, before=self.base, out=str(out), only="overview",
                                         sizes="140x40,46x30", record=True, scenario=str(scenario), no_png=False, keep=False)
            with (patch.dict(scope, capture_scenario=run, load_build=lambda sha: calls.append(("build", sha)),
                             require_screen=lambda _: None),
                  patch("subprocess.check_output", side_effect=[self.head + "\n", self.base + "\n"]),
                  contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as result):
                command(args)
            self.assertEqual(result.exception.code, 1)
            self.assertEqual(calls[:2], [("build", self.head), ("build", self.base)])
            self.assertEqual(calls[2:], [(sha, {"overview"}, [(140, 40), (46, 30)], True) for sha in (self.base, self.head)])
            self.assertTrue((out / "pairs.json").is_file())
        with patch.dict(scope, run_frames=lambda args: "single"):
            self.assertEqual(command(types.SimpleNamespace(before=None)), "single")
        def missing(sha):
            self.assertEqual(sha, self.head)
            raise SystemExit(2)
        with (patch.dict(scope, load_build=missing, capture_scenario=lambda *_: self.fail("allocated run")),
              patch("subprocess.check_output", side_effect=[self.head, self.base]), self.assertRaises(SystemExit)):
            command(args)

    def compare_recipes(self, head_recipe, base_recipe, *, selected="overview", explicit=False, fail_before=False, checkout_recipe=None):
        command = self.helper["cmd_frames"]
        scope = command.__globals__
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fake_script = root / "a/b/c/d/verify-rui"
            fake_script.parent.mkdir(parents=True)
            head_path = fake_script.with_name("frames.json")
            head_path.write_text(json.dumps(head_recipe if checkout_recipe is None else checkout_recipe))
            calls = []
            shown = []
            def run(args, recipe, chosen):
                self.assertTrue(chosen <= {state["name"] for state in recipe["states"]})
                records = []
                for state in recipe["states"]:
                    if state["name"] not in chosen:
                        continue
                    calls.append((args.sha, state["name"], state["steps"], state["expect"]))
                    self.assertEqual(state["expect"], head_recipe["states"][-1]["expect"] if args.sha == self.head
                                     else (head_recipe if explicit else base_recipe)["states"][0]["expect"])
                    for size in state["sizes"]:
                        record = self.capture(Path(args.out), name=state["name"], size=self.helper["size_name"](size),
                                              cells=state["expect"][0], sha=args.sha)
                        if args.sha == self.base and fail_before:
                            record.update(ok=False, reason="base readiness failed", status="failed")
                        records.append(record)
                (Path(args.out) / "frames.json").write_text(json.dumps(records))
                if args.sha == self.base and fail_before:
                    raise SystemExit(1)
            args = types.SimpleNamespace(sha=self.head, before=self.base, out=str(root / "out"),
                                         only=selected, sizes=None, scenario=str(head_path) if explicit else None,
                                         record=False, no_png=False, keep=False)
            def output(argv, **_kwargs):
                if argv[1] == "rev-parse":
                    return self.head if argv[-1].startswith(self.head) else self.base
                self.assertIn("show", argv)
                revision, path = argv[-1].split(":", 1)
                self.assertEqual(path, ".claude/skills/verify-rui/scripts/frames.json")
                self.assertIn(revision, (self.head, self.base))
                shown.append(revision)
                return json.dumps(head_recipe if revision == self.head else base_recipe).encode()
            with (patch.dict(scope, HERE=fake_script, capture_scenario=run, load_build=lambda sha: {}, require_screen=lambda _: None),
                  patch("subprocess.check_output", side_effect=output), contextlib.redirect_stdout(io.StringIO())):
                if fail_before:
                    with self.assertRaises(SystemExit) as failure:
                        command(args)
                    self.assertEqual(failure.exception.code, 1)
                else:
                    command(args)
            self.assertEqual(shown, [] if explicit else [self.head, self.base])
            out = root / "out"
            data = json.loads((out / "pairs.json").read_text())
            if fail_before:
                with self.assertRaisesRegex(ValueError, "base readiness failed"):
                    self.helper["publication_frames"](out)
            else:
                _head, _base, _rows, files = self.helper["publication_frames"](out, include_same=True)
                self.assertTrue(files)
                screens, _attachments = self.helper["screens_markdown"](self.head, self.base, data["pairs"])
                if data["pairs"][0]["new"]:
                    self.assertIn("New screen", screens)
                    self.assertEqual(set(files), {"after/overview@140x40.png", "after/overview@140x40.gif"})
                    self.assertNotIn("before", data["pairs"][0])
            return calls, data

    def recipe(self, text="Same screen", name="overview"):
        return {"sizes": "140x40", "states": [{"name": name, "open": "overview", "steps": [{"wait": text}], "expect": [text]}]}

    def test_comparison_unchanged_screen_uses_base_recipe(self):
        calls, data = self.compare_recipes(self.recipe(), self.recipe())
        self.assertEqual([call[0] for call in calls], [self.base, self.head])
        self.assertTrue(data["pairs"][0]["same"])
        self.assertFalse(data["pairs"][0]["new"])

    def test_comparison_changed_expectation_uses_each_revisions_own_recipe(self):
        calls, data = self.compare_recipes(self.recipe("New label"), self.recipe("Old label"))
        self.assertEqual([call[-1] for call in calls], [["Old label"], ["New label"]])
        self.assertEqual([call[2] for call in calls], [[{"wait": "Old label"}], [{"wait": "New label"}]])
        self.assertFalse(data["pairs"][0]["same"])
        self.assertFalse(data["pairs"][0]["new"])

    def test_comparison_new_screen_has_only_an_after_capture(self):
        calls, data = self.compare_recipes(self.recipe("New screen"), self.recipe("Existing", "older"))
        self.assertEqual([call[0] for call in calls], [self.head])
        self.assertTrue(data["pairs"][0]["new"])

    def test_comparison_matching_checkout_reads_both_pinned_recipes(self):
        self.compare_recipes(self.recipe("HEAD"), self.recipe("BASE"), checkout_recipe=self.recipe("HEAD"))

    def test_comparison_historical_head_ignores_current_checkout_recipe(self):
        calls, _data = self.compare_recipes(self.recipe("Historical HEAD"), self.recipe("Older BASE"),
                                          checkout_recipe=self.recipe("Current checkout"))
        self.assertEqual([call[-1] for call in calls], [["Older BASE"], ["Historical HEAD"]])

    def test_comparison_dirty_working_tree_recipe_is_not_implicit_override(self):
        calls, _data = self.compare_recipes(self.recipe("Committed HEAD"), self.recipe("BASE"),
                                          checkout_recipe=self.recipe("Uncommitted edit"))
        self.assertEqual(calls[-1][-1], ["Committed HEAD"])

    def test_comparison_state_introduced_after_head_is_refused(self):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as result:
            self.compare_recipes(self.recipe(), self.recipe(), selected="future-screen",
                                 checkout_recipe=self.recipe("Future", "future-screen"))
        self.assertEqual(result.exception.code, 2)
        self.assertIn("unknown states: future-screen", stderr.getvalue())

    def test_comparison_explicit_scenario_is_used_for_both_builds(self):
        calls, _data = self.compare_recipes(self.recipe("Explicit"), self.recipe("Old"), explicit=True)
        self.assertEqual([call[-1] for call in calls], [["Explicit"], ["Explicit"]])

    def test_comparison_failure_under_the_base_recipe_still_fails(self):
        self.compare_recipes(self.recipe("New"), self.recipe("Old"), fail_before=True)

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
                                 capture_scenario=lambda *_: self.fail("allocated a run before checking builds")),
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
if args[:1] == ['api'] and args[1] == 'repos/DivyanshGolyan/rui/pulls/1549':
    print(json.dumps({'state': os.environ.get('PUBLISH_STATE', 'open'), 'head': {'sha': os.environ['PUBLISH_HEAD']}}))
elif args[:4] != ['api', '--method', 'POST', 'repos/DivyanshGolyan/rui/actions/workflows/screens-comment.yml/dispatches']:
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

    def _publish_refuses_closed_pr(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            remote, log, env = self.publish_fixture(root)
            env["PUBLISH_STATE"] = "closed"
            result = self.publish_run(out, env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("PR that is not open", result.stderr)
            self.assertEqual(subprocess.run(["git", "-C", str(remote), "show-ref"], capture_output=True, text=True).stdout, "")

    def _publish_selected_media_and_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            pairs_file = out / "pairs.json"
            pairs = json.loads(pairs_file.read_text())
            pairs["pairs"][0]["after"]["files"]["html"] = "after/unpublished.html"
            pairs_file.write_text(json.dumps(pairs))
            remote, log, env = self.publish_fixture(root)
            result = self.publish_run(out, env)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            gen = calls[-1][-1].removeprefix("inputs[gen]=")
            self.assertRegex(gen, r"^[0-9]{1,20}$")
            prefix = f"pr-1549/{self.head}/{gen}"
            def show(name):
                return subprocess.check_output(["git", "--git-dir", str(remote), "show", f"pr-screens:{prefix}/{name}"], text=True)
            files = subprocess.check_output(["git", "--git-dir", str(remote), "ls-tree", "-r", "--name-only", "pr-screens"], text=True)
            self.assertIn(prefix + "/before/changed@140x40.png", files)
            self.assertNotIn("same@", files)
            shots = json.loads(show("shots.json"))
            self.assertEqual([r["name"] for r in shots], ["changed"])
            self.assertNotIn("html", shots[0]["files"])
            self.assertNotIn("html", json.loads(show("diff.json"))["changed"][0]["after"]["files"])
            self.assertEqual([r["name"] for r in json.loads(show("diff.json"))["changed"]], ["changed"])
            self.assertEqual(json.loads(show("shots-meta.json")), {"head": self.head, "base": self.base})
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertEqual(calls[-1], ["api", "--method", "POST", "repos/DivyanshGolyan/rui/actions/workflows/screens-comment.yml/dispatches", "-f", "ref=main", "-f", "inputs[pr]=1549", "-f", f"inputs[head]={self.head}", "-f", f"inputs[gen]={gen}"])
            self.assertIn("actions/workflows/screens-comment.yml", result.stdout)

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
            gen = calls[-1][-1].removeprefix("inputs[gen]=")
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
            first_gen = json.loads(log.read_text().splitlines()[-1])[-1].removeprefix("inputs[gen]=")
            first_tree = subprocess.check_output(["git", "--git-dir", str(remote), "rev-parse",
                                                  f"pr-screens:pr-1549/{self.head}/{first_gen}"])
            result = self.publish_run(out, env, "--all")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(first_tree, subprocess.check_output(["git", "--git-dir", str(remote), "rev-parse",
                                                  f"pr-screens:pr-1549/{self.head}/{first_gen}"]))
            dispatches = [json.loads(line) for line in log.read_text().splitlines() if "--method" in line]
            gens = [call[-1].removeprefix("inputs[gen]=") for call in dispatches]
            self.assertEqual(len(set(gens)), 2)
            self.assertLess(int(gens[0]), int(gens[1]))
            for gen, count in zip(gens, (0, 1)):
                prefix = f"pr-screens:pr-1549/{self.head}/{gen}"
                data = subprocess.check_output(["git", "--git-dir", str(remote), "show", prefix + "/diff.json"], text=True)
                self.assertEqual(json.loads(data)["same_count"], count)
                subprocess.check_output(["git", "--git-dir", str(remote), "show", prefix + "/after/changed@140x40.png"])

    def _publish_all_includes_unchanged_pairs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            remote, log, env = self.publish_fixture(root)
            result = self.publish_run(out, env, "--all")
            self.assertEqual(result.returncode, 0, result.stderr)
            gen = json.loads(log.read_text().splitlines()[-1])[-1].removeprefix("inputs[gen]=")
            name = f"pr-screens:pr-1549/{self.head}/{gen}/diff.json"
            diff = json.loads(subprocess.check_output(["git", "--git-dir", str(remote), "show", name], text=True))
            self.assertEqual(diff["same_count"], 1)
            self.assertEqual([row["name"] for row in diff["same"]], ["same"])
            self.assertEqual(diff["same"][0]["before"]["files"]["png"], "before/same@140x40.png")
            self.assertEqual(diff["same"][0]["after"]["files"]["png"], "after/same@140x40.png")

    def _publish_refuses_combined_media_over_limit(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "frames"
            self.comparison(out)
            remote, log, env = self.publish_fixture(root)
            for side in ("before", "after"):
                with (out / side / "changed@140x40.png").open("wb") as f:
                    f.truncate(11 * 1024 * 1024)
            result = self.publish_run(out, env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("exceeds 20 MB in total", result.stderr)
            self.assertFalse(log.exists())
            self.assertEqual(subprocess.check_output(["git", "--git-dir", str(remote), "branch", "--list"], text=True), "")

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
            gen = json.loads(log.read_text().splitlines()[-1])[-1].removeprefix("inputs[gen]=")
            self.assertIn(f"pr-1549/{self.head}/{gen}/diff.json", files)
            self.assertTrue((root / "raced").exists())

    def _publish_refuses_mismatched_head_or_oversize(self, cases):
        for mismatch in cases:
            with self.subTest(mismatch=mismatch), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                out = root / "frames"
                self.comparison(out)
                remote, log, env = self.publish_fixture(root, head=self.base if mismatch else self.head)
                if not mismatch:
                    with (out / "after/changed@140x40.png").open("wb") as f:
                        f.truncate(20 * 1024 * 1024 + 1)
                result = self.publish_run(out, env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("does not match" if mismatch else "exceeds 20 MB", result.stderr)
                refs = subprocess.check_output(["git", "--git-dir", str(remote), "branch", "--list"], text=True)
                self.assertEqual(refs, "")
                if log.exists():
                    self.assertNotIn("dispatches", log.read_text())

    def test_publish_refuses_closed_or_stale_pr_scr_6(self):
        self._publish_refuses_closed_pr()
        self._publish_refuses_mismatched_head_or_oversize((True,))

    def test_publish_refuses_oversized_media_scr_10(self):
        self._publish_refuses_mismatched_head_or_oversize((False,))
        self._publish_refuses_combined_media_over_limit()

    def test_publish_selected_media_scr_7(self):
        self._publish_selected_media_and_dispatch()
        self._publish_all_includes_unchanged_pairs()

    def test_publish_uses_explicit_fixture_with_any_origin_scr_9(self):
        for origin in (None, "git@github.com:someone/rui.git", "https://github.com/fork/rui.git"):
            with self.subTest(origin=origin), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                checkout = root / "checkout"
                script = checkout / ".claude/skills/verify-rui/scripts/verify-rui"
                script.parent.mkdir(parents=True)
                shutil.copyfile(SCRIPT, script)
                subprocess.run(["git", "init", "-q", str(checkout)], check=True)
                if origin:
                    subprocess.run(["git", "-C", str(checkout), "remote", "add", "origin", origin], check=True)
                out = root / "frames"
                self.comparison(out)
                remote, log, env = self.publish_fixture(root)
                result = self.publish_run(out, env, script=script)
                self.assertEqual(result.returncode, 0, result.stderr)
                files = subprocess.check_output(["git", "--git-dir", str(remote), "ls-tree", "-r", "--name-only", "pr-screens"], text=True)
                self.assertIn("diff.json", files)
                calls = [json.loads(line) for line in log.read_text().splitlines()]
                self.assertEqual(len(calls), 2)
                self.assertEqual(calls[0], ["api", "repos/DivyanshGolyan/rui/pulls/1549"])
                self.assertEqual(calls[1][3], "repos/DivyanshGolyan/rui/actions/workflows/screens-comment.yml/dispatches")

    def test_screens_parts_preserves_fenced_example_and_other_sections(self):
        body = "## Summary\n```md\n## Screens\nfake\n```\n\n## Screens\nold\n\n## Evidence\nproof\n"
        prefix, screens, suffix = self.helper["screens_parts"](body)
        self.assertIn("fake", prefix)
        self.assertEqual(screens, "## Screens\nold\n\n")
        self.assertEqual(suffix, "## Evidence\nproof\n")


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
            with patch("os.getuid", return_value=0), patch("os.geteuid", return_value=0), \
                    patch.dict(frames.__globals__, {"load_build": lambda *_args: self.fail("loaded build before root refusal"),
                                                   "cmd_new": lambda *_args: self.fail("launched run as root")}), \
                    contextlib.redirect_stderr(io.StringIO()) as error, self.assertRaises(SystemExit):
                frames(args)
            self.assertIn("UID-global", error.getvalue())

    def test_upgrade_fixture_identity_requires_explicit_matching_dedicated_account(self):
        import pwd
        guard = self.helper["require_upgrade_fixture_user"]
        with patch("os.getuid", return_value=1234), patch("os.geteuid", return_value=1234), \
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

    def test_comparison_oracles_have_full_schema_validation(self):
        validate = self.helper["validate_scenario"]
        for override in ({"expect": 17}, {"absent": {}}, {"expect_regex": ["["]},
                         {"expect_next": {"Settings": 1}}, {"expect_last": []},
                         {"expect_dim": [{"text": "version", "dim": "yes"}]}):
            scenario = {"sizes": ["140x40"], "states": [{"name": "current", "open": "overview", "steps": [],
                         "comparison": {"before": override}}]}
            with self.subTest(override=override), self.assertRaises((ValueError, __import__("re").error)):
                validate(scenario)

    def test_failure_frames_wait_for_public_chat_readiness_without_open_hints(self):
        settle = self.helper["frame_failure_settled"]
        reason = "Update failed"
        for before in (False, True):
            marker = "! Couldn't reach GitHub; nothing changed" if before else reason
            chat = "  ──────────────\n  › What shall we work on?\n  ──────────────\n gpt-6.1-sol · low · ~/code/rui"
            screens = [marker + "\nReading this chat…\n" + chat,
                       marker + "\nHost paused\n" + chat,
                       marker + "\nSettings\n gpt-6.1-sol · low",
                       marker + "\n" + chat.replace("What shall we work on?", "wrong chat draft"),
                       marker + "\n" + chat]
            observed = []
            def wait(predicate, _description):
                for index, plain in enumerate(screens):
                    observed.append(index)
                    if predicate(types.SimpleNamespace(completed=plain)):
                        return
                self.fail("settled failure conversation was not accepted")
            with self.subTest(before=before):
                settle(types.SimpleNamespace(wait=wait), before)
                self.assertEqual(observed, [0, 1, 2, 3, 4])
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        for state in (entry for entry in scenario["states"] if entry.get("upgrade") == "failure"):
            self.assertNotIn("expect_last", state)
            self.assertIn("Host paused", state["absent"])
            self.assertIn("Reading this chat", state["absent"])
            self.assertIn("enter open", state["absent"])
            self.assertIn("enter open", state["comparison"]["before"]["absent"])
            self.assertIn(reason, state["expect"])
            self.assertEqual(state["expect_next"], {})
            self.assertIn("Update failed:", state["absent"])
            for size in state["sizes"]:
                layout = "chat" if size[0] == 140 else "overview"
                suffix = "│ actual chat" if size[0] == 140 else ""
                rows = sidebar_card(reason, layout) + "\n"
                screens = [rows + "Reading this chat…", rows + "Host paused", rows]
                observed = []
                def wait(predicate, _description, **_kwargs):
                    for index, plain in enumerate(screens):
                        observed.append(index)
                        if predicate(types.SimpleNamespace(completed=plain)):
                            return
                    self.fail("settled failure frame was not accepted")
                with self.subTest(theme=state["theme"], size=size):
                    self.helper["frame_ready"](types.SimpleNamespace(wait=wait), state)
                    self.assertEqual(observed, [0, 1, 2])
                    self.assertIsNotNone(self.helper["frame_row_failure"](state, "Settings\nrui 7 MB " + reason))
                    self.assertIsNotNone(self.helper["frame_row_failure"](state, "Settings\nUpdate failed" + suffix))
                    self.assertIsNone(self.helper["frame_row_failure"](state, rows))
                    self.assertIsNotNone(self.helper["frame_row_failure"](state, rows.replace(reason, "7 MB  " + reason)))
                    self.assertIsNotNone(self.helper["frame_row_failure"](state, rows.replace(reason, reason + ": Couldn't reach GitHub")))
                    self.assertIsNotNone(self.helper["frame_row_failure"](state, rows.replace("╰", " ", 1)))

    def test_chat_readiness_requires_settled_composer_and_footer_in_chat_pane(self):
        ready = self.helper["frame_chat_ready"]
        for split in (False, True):
            for rule in ("─", "-", "┄"):
                for model in ("gpt-6.1-sol", "gpt-5.5", "vendor/model-v2"):
                    with self.subTest(split=split, rule=rule, model=model):
                        prefix = " Upgrade witness".ljust(40) + ("|" if rule == "-" else "│") if split else ""

                        def chat(witness="Upgrade witness", rows=("retained draft",), footer=f"{model} · low"):
                            return "\n".join(prefix + line for line in [" " + witness,
                                              *(" " + row for row in drawn_composer(list(rows), footer, rule=rule))])

                        self.assertTrue(ready(chat()))
                        self.assertFalse(ready(chat(), empty=True))
                        self.assertTrue(ready(chat(rows=("What shall we work on?",)), empty=True))
                        self.assertTrue(ready(chat(), "Upgrade witness"))
                        self.assertFalse(ready(chat(), "Different witness"))
                        for stale in ("Opening…", "Reading this chat…", "Host paused", "Notifications"):
                            self.assertFalse(ready(chat() + "\n" + stale))
                        self.assertTrue(ready(chat(footer="low")))
                        self.assertTrue(ready(chat(footer="Update failed")))
                        self.assertFalse(ready(chat(footer="")))
                        multiline = chat(rows=("retained draft", "another line"))
                        self.assertTrue(ready(multiline, "Upgrade witness"))
                        self.assertFalse(ready(multiline, empty=True))
                        self.assertFalse(ready(chat("Other chat", ("Upgrade witness",)), "Upgrade witness"))
                        if rule != "┄":
                            broken = re.sub("retained draft +" + re.escape("|" if rule == "-" else "│"), "no composer", chat())
                            self.assertNotEqual(broken, chat())
                            self.assertFalse(ready(broken))
                        if split:
                            self.assertTrue(ready(chat("Another chat")))
                            self.assertFalse(ready(chat("Another chat"), "Upgrade witness"))
        self.assertFalse(ready("Upgrade witness\nSettings\ngpt-6.1-sol · low"))
        box = drawn_composer(["draft"], "model · low")
        self.assertTrue(ready("\n".join([" Upgrade witness │ details"] + [" " + row for row in box]), "Upgrade witness"))
        self.assertTrue(ready("\n".join([" 界".ljust(39) + "│ Upgrade witness │ detail"]
                                        + [" " * 40 + "│ " + row for row in box]), "Upgrade witness"))

    def test_rendered_junctions_and_content_in_chat_readiness(self):
        split = self.helper["frame_split_row"]
        ready = self.helper["frame_chat_ready"]
        settle = self.helper["frame_failure_settled"]
        self.assertEqual(split("draft │ content | more + text"), ("", "", "draft │ content | more + text"))
        for rule, junction, bar in (("─", "┼", "│"), ("-", "+", "|")):
            boundary = rule * 12 + junction + rule * 20
            self.assertEqual(split(boundary), (rule * 12, junction, rule * 20))
            for draft in ("What shall we work on?", "Type a task", "retained │ draft | content + more"):
                top, *rows = drawn_composer([draft], width=40, rule=rule)
                lines = [" witness".ljust(40) + bar + " witness │ content", rule * 40 + junction + " " + top,
                         *("".ljust(40) + bar + " " + row for row in rows)]
                screen = "\n".join(lines)
                with self.subTest(junction=junction, draft=draft):
                    self.assertTrue(ready(screen, "witness"))
                    self.assertEqual(ready(screen, empty=True), draft in ("What shall we work on?", "Type a task"))
                    self.assertFalse(ready(screen, "missing witness"))
                    for before in (False, True):
                        marker = "! Couldn't reach GitHub; nothing changed" if before else "Update failed"
                        accepted = []
                        def wait(predicate, _description):
                            accepted.append(predicate(types.SimpleNamespace(completed=marker + "\n" + screen)))
                        settle(types.SimpleNamespace(wait=wait), before)
                        self.assertEqual(accepted, [draft in ("What shall we work on?", "Type a task")])
        self.assertTrue(ready("witness | content\n ───────\n › retained | draft\n ───────\n model · low", "witness"))

    def test_sidebar_rule_junctions_and_legacy_vertical_endings(self):
        split = self.helper["frame_split_row"]
        failure = self.helper["frame_row_failure"]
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
                result = failure({"expect_sidebar_regex": [r" *Settings +0\.78\.10000 *"],
                                  "expect_sidebar_rule": True}, screen)
                self.assertEqual(result is None, separator in "┤+")

    def test_before_upgrade_regex_accepts_ascii_sidebar_divider(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        failure = self.helper["frame_row_failure"]
        for state in (entry for entry in scenario["states"] if entry.get("upgrade") not in (None, "chat") and entry["name"] != "settings-available"):
            patterns = [pattern.replace("{upgrade_version}", r"0\.78\.10000") for pattern in state["comparison"]["before"]["expect_sidebar_regex"]]
            for divider in self.helper["DIVIDER_GLYPHS"]:
                with self.subTest(state=state["name"], divider=divider):
                    self.assertIsNone(failure({"expect_sidebar_regex": patterns}, "─" * 35 + ("┼" if divider == "│" else "+") + "─" * 20 + "\n" + " Settings rui 7 MB 0.78.10000".ljust(35) + divider + " What shall we work on?"))
                    self.assertIsNotNone(failure({"expect_sidebar_regex": patterns}, "─" * 35 + ("┼" if divider == "│" else "+") + "─" * 20 + "\n" + " Settings 0.77.10000".ljust(35) + divider + " 0.78.10000"))

    def test_sidebar_absence_regex_rejects_ascii_divider(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        pattern = next(pattern for state in scenario["states"] for pattern in state.get("absent_sidebar_regex", [])
                       if "[0123456789abcdefghjkmnpqrstvwxyz]{6}" in pattern)
        for divider in self.helper["DIVIDER_GLYPHS"]:
            with self.subTest(divider=divider):
                self.assertIsNotNone(self.helper["frame_row_failure"](
                    {"name": "test", "absent_sidebar_regex": [pattern]}, "─" * 20 + "┼" + "─" * 20 + "\n" + " ○ abcdef  now".ljust(20) + divider + " chat"))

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

    def test_upgrade_and_failure_predicates_cover_layouts_and_drafts(self):
        drive = self.helper["frame_drive_upgrade"]
        settle = self.helper["frame_failure_settled"]
        for split in (False, True):
            for rule, bar, junction in (("─", "│", "┼"), ("-", "|", "+"), ("┄", "│", "┼")):
                for draft in ("What shall we work on?", "Type a task", "retained draft"):
                    prefix = " ".ljust(40) + bar if split else ""
                    witness, top, *rows = [" Upgrade witness", *(" " + row for row in drawn_composer([draft], rule=rule))]
                    top = rule * 40 + junction + top if split else top
                    screen = "\n".join([prefix + witness, top, *(prefix + row for row in rows)])
                    for before in (False, True):
                        with self.subTest(split=split, rule=rule, draft=draft, before=before), tempfile.TemporaryDirectory() as directory:
                            marker = "! Couldn't reach GitHub; nothing changed" if before else "Update failed"
                            results = []
                            settle(types.SimpleNamespace(wait=lambda pred, _description: results.append(
                                pred(types.SimpleNamespace(completed=marker + "\n" + screen)))), before)
                            self.assertEqual(results, [draft in ("What shall we work on?", "Type a task")])
                            root = Path(directory)
                            selected = root / ".local/bin/rui"
                            notice = "\nUpgraded to 0.78.10000" if before else ""
                            terminal = types.SimpleNamespace(process=types.SimpleNamespace(pid=42),
                                wait=lambda pred, _description, **_kw: results.append(pred(types.SimpleNamespace(completed=screen + notice))))
                            run = types.SimpleNamespace(home=root, store=root / "store", meta={"upgrade_previous_instance": "old"},
                                rui_cmd=lambda *_args: types.SimpleNamespace(returncode=0, stderr="", stdout='{"instance":"new"}'))
                            state = {"upgrade": "chat", "open": "Upgrade witness", "comparison_side": "before" if before else "after"}
                            with patch.dict(sys.modules, {"os_semantics": types.SimpleNamespace(process_executable=lambda _pid: selected.resolve())}), \
                                 patch.dict(drive.__globals__, {"frame_wait": lambda *_a, **_k: None}):
                                drive(run, terminal, state, (None, None, "0.78.10000"), steps=lambda *_a, **_k: None)
                            self.assertTrue(results[-1])

    def test_upgrade_driving_accepts_old_and_new_empty_composers_on_both_sides(self):
        drive = self.helper["frame_drive_upgrade"]
        for side in ("before", "after"):
            for placeholder in ("Type a task", "What shall we work on?"):
                for upgrade in ("current", "available", "updating", "failure"):
                    with self.subTest(side=side, placeholder=placeholder, upgrade=upgrade), tempfile.TemporaryDirectory() as directory:
                        chat = ("! Couldn't reach GitHub; nothing changed\n"
                                "couldn't reach GitHub\nUpdate failed\n · publishing\nUpdating…\n"
                                f"  ─────────\n  › {placeholder}\n  ─────────\n model · low")
                        seen = []
                        def wait(predicate, description, *_args, **_kwargs):
                            seen.append(description)
                            self.assertTrue(predicate(types.SimpleNamespace(completed=chat)), description)
                        terminal = types.SimpleNamespace(wait=wait)
                        run = types.SimpleNamespace(home=Path(directory))
                        releases = types.SimpleNamespace(version="0.78.10000", requests=["/releases/latest", "/releases/redirect"])
                        state = {"upgrade": upgrade, "comparison_side": side}
                        gate = object() if upgrade == "updating" else None
                        drive(run, terminal, state, (releases, gate, "0.78.10000"), steps=lambda *_a, **_kw: (False, None))
                        self.assertTrue(any("What shall we work on?" in name for name in seen))
                        if upgrade == "failure":
                            self.assertTrue(any("failed Upgrade" in name for name in seen))

    def test_narrow_upgrade_resize_reveals_the_list_without_closing_chat_specimens(self):
        reveal = self.helper["frame_upgrade_viewport"]
        calls = []
        terminal = types.SimpleNamespace(frame=committed("What shall we work on?", columns=46))
        def steps(_run, _terminal, actions):
            calls.extend(actions)
            return False, None
        with patch.dict(reveal.__globals__, {"frame_steps": steps}):
            reveal(None, terminal, {"upgrade": "updating"})
            self.assertEqual(calls, [{"keys": ["Esc"]}, {"wait": "Settings"}])
            calls.clear()
            reveal(None, terminal, {"upgrade": "chat"})
            terminal.frame = committed("Settings", columns=46)
            reveal(None, terminal, {"upgrade": "failure"})
            terminal.frame = committed("What shall we work on?", columns=140)
            reveal(None, terminal, {"upgrade": "available"})
            self.assertEqual(calls, [])

    def test_wide_upgrade_viewport_moves_visible_cursor_to_native_list_focus(self):
        reveal = self.helper["frame_upgrade_viewport"]
        events = []
        frame = types.SimpleNamespace(columns=140, visible=True)
        terminal = types.SimpleNamespace(frame=frame)
        def steps(_run, _terminal, actions):
            self.assertEqual(actions, [{"keys": ["Left"]}])
            events.append("Left")
            frame.visible = False
        def wait(predicate, description):
            self.assertTrue(predicate(types.SimpleNamespace(frame=frame)))
            self.assertIn("input cursor", description)
            events.append("committed hidden cursor")
        terminal.wait = wait
        with patch.dict(reveal.__globals__, {"frame_steps": steps}):
            reveal(None, terminal, {"upgrade": "updating", "comparison_side": "before"})
            self.assertEqual(events, ["Left", "committed hidden cursor"])
            events.clear()
            reveal(None, terminal, {"upgrade": "updating"})
            frame.visible = True
            reveal(None, terminal, {"upgrade": "chat"})
            self.assertEqual(events, [])

    def test_sidebar_settings_row_sits_in_the_card_border_with_only_its_value(self):
        scenario = self.helper["load_scenario"](SCRIPT.with_name("frames.json"))
        row_failure = self.helper["frame_row_failure"]
        for state in (entry for entry in scenario["states"] if entry.get("upgrade") not in (None, "chat") and entry["name"] != "settings-available"):
            oracle = {"expect_sidebar_regex": [pattern.replace("{available_version}", r"0\.99\.99999") for pattern in state["expect_sidebar_regex"]],
                      "expect_sidebar_rule": state["expect_sidebar_rule"]}
            label = {"current": "Rui footprint 8.3 MB", "available": "Update to 0.99.99999", "updating": "Updating…", "failure": "Update failed"}[state["upgrade"]]
            for layout in ("chat", "ascii-chat", "overview", "ascii-overview"):
                rendered = "Updating..." if layout.startswith("ascii") and label == "Updating…" else label
                screen = sidebar_card(rendered, layout)
                with self.subTest(theme=state["theme"], kind=state["upgrade"], layout=layout):
                    self.assertIn("{upgrade_version}", state["absent"])
                    self.assertIsNone(row_failure(oracle, screen))
                    for wrong in (screen.replace("Settings", "Settings rui", 1), screen.replace(" Settings ", " ", 1),
                                  screen.replace(rendered, "0.78.10000", 1),
                                  screen.replace("\n+", "\n|", 1).replace("\n╰", "\n│", 1)):
                        self.assertIsNotNone(row_failure(oracle, wrong))
                    if state["upgrade"] == "current":
                        self.assertIsNotNone(row_failure(oracle, screen.replace("Rui footprint ", "")))
                    else:
                        self.assertIsNotNone(row_failure(oracle, screen.replace(rendered, "7 MB " + rendered, 1)))
                    if state["upgrade"] == "available":
                        self.assertIsNotNone(row_failure(oracle, screen.replace("0.99.99999", "0x99x99999")))
        current = next(state for state in scenario["states"] if state["name"] == "sidebar-current")
        before = {"expect_sidebar_regex": [pattern.replace("{upgrade_version}", r"0\.78\.10000") for pattern in current["comparison"]["before"]["expect_sidebar_regex"]]}
        self.assertIsNone(row_failure(before, "─" * 35 + "┼" + "─" * 20 + "\n" + " Settings rui 7 MB 0.78.10000".ljust(35) + "│ What shall we work on?"))
        self.assertIsNotNone(row_failure(before, "─" * 35 + "┼" + "─" * 20 + "\n" + " Settings 0.77.10000".ljust(35) + "│ 0.78.10000"))

    def test_held_upgrade_after_readiness_uses_publication_and_control_not_chat_status(self):
        drive = self.helper["frame_drive_upgrade"]
        events = []
        def wait(predicate, description, **_kwargs):
            self.assertTrue(predicate(types.SimpleNamespace(completed="Updating…")))
            events.append(description)
        terminal = types.SimpleNamespace(wait=wait, mouse=lambda event: events.append(event["at"]))
        def steps(_run, _terminal, actions):
            events.append(actions)
            return False, None
        with tempfile.TemporaryDirectory() as directory, patch.dict(drive.__globals__, {
                "frame_wait": lambda _run, _terminal, marker, **_kwargs: events.append(marker), "frame_steps": steps}):
            run = types.SimpleNamespace(home=Path(directory))
            drive(run, terminal, {"upgrade": "updating", "comparison_side": "after"}, (None, object(), "0.78.10000"))
        self.assertEqual(events, ["What shall we work on?",
                                 [{"mouse": {"at": "Settings", "do": "click"}}, {"wait": "Notifications"},
                                  {"keys": ["Down"] * 4 + ["Enter"]}],
                                 " · publishing", [{"keys": ["Esc"]}, {"gone": "Notifications"}],
                                 "published release held before Host activation"])

    def test_failure_row_oracle_rejects_expanded_reason_and_split_row(self):
        state = next(state for state in self.helper["load_scenario"](SCRIPT.with_name("frames.json"))["states"]
                     if state["name"] == "sidebar-failure")
        row_failure = self.helper["frame_row_failure"]
        self.assertIsNone(row_failure(state, sidebar_card("Update failed", "overview")))
        for row in ("╰─ Settings\n38 MB Update failed", "╰─ Settings ─ 38 MB Update failed", "╰─ Settings ─ Update failed: Couldn't reach GitHub",
                    "╰─ Settings ─ 38 MB │ Update failed"):
            with self.subTest(row=row):
                self.assertIsNotNone(row_failure(state, row))

    def test_native_retry_journey_waits_for_archive_gate_before_release_and_settings(self):
        journey = self.helper["frame_upgrade_journey"]
        events = []
        class Release:
            def set(self):
                events.append("release archive")
        gate = types.SimpleNamespace(entered=types.SimpleNamespace(is_set=lambda: True), release=Release())
        releases = types.SimpleNamespace(status={"/releases/latest": 403}, gate_archive=lambda: gate)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run = types.SimpleNamespace(home=root, store=root / "store", meta={"upgrade_previous_instance": "old"},
                                        rui_cmd=lambda *_args: types.SimpleNamespace(returncode=0, stderr="", stdout='{"status":"ready","instance":"new"}'))
            terminal = types.SimpleNamespace(mouse=lambda event: events.append(event["at"]),
                                            wait=lambda _predicate, description, **_kwargs: events.append(description))
            def capture(_run, _terminal, _out, specimen, _size, _reason):
                events.append(specimen["name"])
                if specimen["name"] == "retry-completed":
                    self.assertEqual(specimen["expect"], ["Settings"])
                    self.assertIn("0.70.10000", specimen["absent"])
                    for layout in ("chat", "ascii-chat", "overview", "ascii-overview"):
                        with self.subTest(retry_completed=layout):
                            rows = sidebar_card("Rui footprint 7 MB", layout)
                            self.assertIsNone(self.helper["frame_row_failure"](specimen, rows))
                            self.assertIsNotNone(self.helper["frame_row_failure"](specimen, rows.replace("7 MB", "0.70.10000")))
                    self.assertIsNotNone(self.helper["frame_row_failure"](specimen, "Settings\n7 MB 0.70.10000"))
                return {"ok": True}
            observed = self.helper["FrameObservation"](committed("Settings", 46, 30), 3)
            with patch.dict(journey.__globals__, {"frame_ready": lambda *_args: observed, "frame_capture": capture,
                                                 "frame_steps": lambda *_args: events.append("Settings Version")}):
                journey(run, terminal, {"name": "failure", "upgrade": "failure", "comparison_side": "after"},
                        (releases, None, "0.70.10000"), root, (46, 30), 2)
            self.assertNotIn("/releases/latest", releases.status)
            self.assertLess(events.index("Update failed"), events.index("retry archive HTTP gate"))
            self.assertLess(events.index("retry-updating"), events.index("release archive"))
            self.assertLess(events.index("retry-completed"), events.index("Settings Version"))
            self.assertIn("settings-version-up-to-date", events)
            evidence = json.loads((root / "journeys/failure/journey.json").read_text())
            self.assertEqual(evidence["steps"][0]["name"], "failed-both-viewports-captured")
            self.assertEqual(len(evidence["records"]), 3)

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

    def test_shots_upgrade_stages_cast_before_clean_restartable_host(self):
        import upgrade_fixture
        frame_run = self.helper["frame_upgrade_run"]
        class Releases:
            origin = "http://127.0.0.1:1"
            def __init__(self, _payload):
                self.status = {}
                self.requests = []
            def close(self):
                pass
        for has_cast, refused in ((False, False), (True, False), (True, True)):
            with self.subTest(has_cast=has_cast, refused=refused), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "evidence").mkdir()
                (root / "home/.config/rui").mkdir(parents=True)
                project = root / "home/code/rui"
                project.mkdir(parents=True)
                (root / "scratch").mkdir()
                actor = root / "actor"
                actor.write_bytes(b"actor")
                meta = {"scratch": str(root / "scratch"), "home": str(root / "home"),
                        "store": str(root / "store"), "binary": str(actor), "project": str(project),
                        "sessions": {}, "frame_env": {"LD_PRELOAD": "/fixture.so"}}
                (root / "run.json").write_text(json.dumps(meta))
                run = self.helper["Run"](root)
                events = []
                run._shot_clock = types.SimpleNamespace(reset=lambda: events.append("reset"))
                build = {"sha": "a" * 40, "tree": "tree", "upgrade_actor": {
                    "binary": str(actor), "sha256": self.helper["sha256"](actor),
                    "sha": "a" * 40, "tree": "tree"}}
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
                with patch.object(upgrade_fixture, "Releases", Releases), \
                     patch("subprocess.check_output", return_value="rui 0.70.10000 (fixture)"), \
                     patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
                     patch.dict(frame_run.__wrapped__.__globals__, {"launch_host": launch, "seed_cast": seed,
                                                                    "frame_pause_owned_host": pause}):
                    expectation = self.assertRaises(self.helper["FrameFailure"]) if refused else contextlib.nullcontext()
                    with expectation:
                        with frame_run(run, {"name": "chat", "upgrade": "chat", "cast": cast}, build) as (isolated, _, _fixture):
                            self.assertFalse(refused)
                            self.assertEqual(isolated.meta["upgrade_previous_instance"], "clean")
                            self.assertEqual(getattr(isolated, "_upgrade_seeded", False), has_cast)
                expected = [("launch", False), "seed", "reset", "retire"] if has_cast else []
                self.assertEqual(events, expected + ([] if refused else [("launch", True)]))

    def test_upgrade_host_launch_removes_preload_only_from_host_environment(self):
        launch = self.helper["launch_host"]
        for clean in (False, True):
            with self.subTest(clean=clean), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                env = {"LD_PRELOAD": "/fixture.so", "FAKETIME_TIMESTAMP_FILE": "/clock"}
                state = {"serving": False}
                run = types.SimpleNamespace(meta={"host_options": {"active_capacity": 2, "host_setenv": []},
                                                  "fixture_url": "http://fixture"},
                    rui=root / "rui", store=root / "store", project=root, evidence=root,
                    env=lambda: env.copy(), own=lambda *_a, **_k: None, owned=lambda: [],
                    rui_cmd=host_cli(state))
                seen = []
                def spawn(_argv, **kwargs):
                    seen.append(kwargs["env"])
                    kwargs["stdout"].close()
                    kwargs["stderr"].close()
                    state["serving"] = True
                    return types.SimpleNamespace(pid=123, poll=lambda: None)
                with patch("subprocess.Popen", side_effect=spawn):
                    launch(run, restartable=True, without_preload=clean, processes=host_processes(real_spawn))
                self.assertEqual("LD_PRELOAD" in seen[0], not clean)
                self.assertEqual(seen[0]["FAKETIME_TIMESTAMP_FILE"], "/clock")
                self.assertEqual(env["LD_PRELOAD"], "/fixture.so")

    def test_upgrade_host_uses_a_populated_isolated_project(self):
        import upgrade_fixture
        frame_run = self.helper["frame_upgrade_run"]
        class Releases:
            origin = "http://127.0.0.1:1"
            def __init__(self, _payload):
                self.status = {}
                self.requests = []
                self.closed = False
            def close(self):
                self.closed = True
        for mode in ("current", "available", "updating", "failure", "chat"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "evidence").mkdir()
                (root / "home/.config/rui").mkdir(parents=True)
                project = root / "home/code/rui"
                (project / "src").mkdir(parents=True)
                (project / "README.md").write_text("parent readme\n")
                (project / "src/example.txt").write_text("parent source\n")
                (root / "scratch").mkdir()
                actor = root / "actor"
                actor.write_bytes(b"actor")
                meta = {"scratch": str(root / "scratch"), "home": str(root / "home"),
                        "store": str(root / "store"), "binary": str(actor), "project": str(project),
                        "sessions": {"original": "abc123"}}
                (root / "run.json").write_text(json.dumps(meta))
                run = self.helper["Run"](root)
                build = {"sha": "a" * 40, "tree": "tree", "upgrade_actor": {
                    "binary": str(actor), "sha256": self.helper["sha256"](actor),
                    "sha": "a" * 40, "tree": "tree"}}
                launched = []
                def launch(isolated, *, restartable):
                    self.assertTrue(restartable)
                    self.assertEqual(isolated.project, isolated.home / "code/rui")
                    self.assertEqual(isolated.meta["project"], str(isolated.project))
                    self.assertEqual((isolated.project / "README.md").read_text(), "parent readme\n")
                    self.assertEqual((isolated.project / "src/example.txt").read_text(), "parent source\n")
                    (isolated.project / "src/example.txt").write_text("isolated source\n")
                    self.assertEqual((project / "src/example.txt").read_text(), "parent source\n")
                    launched.append(isolated.project)
                    return types.SimpleNamespace(stdout='{"instance":"fixture-host"}')
                with patch.object(upgrade_fixture, "Releases", Releases), \
                     patch("subprocess.check_output", return_value="rui 0.70.10000 (fixture)"), \
                     patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
                     patch.dict(frame_run.__wrapped__.__globals__, {"launch_host": launch}):
                    with frame_run(run, {"name": mode, "upgrade": mode}, build) as (isolated, _state, fixture):
                        self.assertEqual(launched, [isolated.home / "code/rui"])
                        self.assertEqual(isolated.project, Path(isolated.meta["project"]))
                        self.assertNotEqual(isolated.project, run.project)
                        releases = fixture[0]
                    self.assertTrue(releases.closed)
                self.assertEqual(json.loads((root / "run.json").read_text()), meta)

    def test_upgrade_setup_failure_retires_server_and_preserves_primary(self):
        self.upgrade_cleanup_case(setup_failure=True)

    def test_upgrade_body_failure_retires_host_and_server_and_restores_parent(self):
        self.upgrade_cleanup_case(setup_failure=False)

    def upgrade_cleanup_case(self, setup_failure):
        import upgrade_fixture
        frame_run = self.helper["frame_upgrade_run"]
        events = []
        class Releases:
            origin = "http://127.0.0.1:1"
            status = {}
            requests = []
            def __init__(self, payload):
                self.version = payload.version
            def close(self):
                events.append("server closed")
                raise RuntimeError("cleanup failed")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "evidence").mkdir()
            (root / "home/.config/rui").mkdir(parents=True)
            project = root / "home/code/rui"
            (project / "src").mkdir(parents=True)
            (project / "README.md").write_text("project fixture\n")
            (project / "src/example.txt").write_text("source fixture\n")
            (root / "scratch").mkdir()
            actor = root / "actor"
            actor.write_bytes(b"actor")
            meta = {"scratch": str(root / "scratch"), "home": str(root / "home"),
                    "store": str(root / "store"), "binary": str(actor), "project": str(project),
                    "sessions": {"original": "abc123"}}
            (root / "run.json").write_text(json.dumps(meta))
            run = self.helper["Run"](root)
            build = {"sha": "a" * 40, "tree": "tree", "upgrade_actor": {
                "binary": str(actor), "sha256": self.helper["sha256"](actor), "sha": "a" * 40, "tree": "tree"}}
            def launch(isolated, *, restartable=False):
                self.assertTrue(restartable)
                self.assertEqual(isolated.project, isolated.home / "code/rui")
                self.assertEqual(Path(isolated.meta["project"]), isolated.project)
                self.assertEqual((isolated.project / "README.md").read_text(), "project fixture\n")
                self.assertEqual((isolated.project / "src/example.txt").read_text(), "source fixture\n")
                (isolated.project / "src/example.txt").write_text("isolated change\n")
                self.assertEqual((project / "src/example.txt").read_text(), "source fixture\n")
                isolated.store.mkdir()
                events.append("host started")
                return types.SimpleNamespace(stdout='{"instance":"old-instance"}')
            def command(_run, *args, **_kwargs):
                events.append(tuple(args[:2]))
                if args[:2] == ("host", "pause"):
                    body = {"status": "acknowledged", "instance": "replacement", "retirement": "confirmed"}
                else:
                    body = {"status": "unavailable"} if ("host", "pause") in events else {"status": "ready", "instance": "replacement"}
                return types.SimpleNamespace(returncode=0, stdout=json.dumps(body), stderr="")
            failure = OSError("setup failed") if setup_failure else RuntimeError("body failed")
            with patch.object(upgrade_fixture, "Releases", Releases), \
                    patch("subprocess.check_output", return_value="rui 0.70.10000 (fixture)"), \
                    patch("subprocess.run", return_value=types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
                    patch.object(type(run), "rui_cmd", command), \
                    patch.dict(frame_run.__wrapped__.__globals__, {"launch_host": launch}):
                with contextlib.ExitStack() as patches:
                    if setup_failure:
                        patches.enter_context(patch("shutil.copytree", side_effect=failure))
                    with self.assertRaises(type(failure)) as caught:
                        with frame_run(run, {"name": "failure", "upgrade": "failure"}, build) as (isolated, _state, fixture):
                            self.assertNotEqual(isolated.home, run.home)
                            self.assertNotEqual(isolated.store, run.store)
                            self.assertEqual(isolated.env()["HOME"], str(isolated.home))
                            self.assertEqual(fixture[0].status["/releases/latest"], 403)
                            (root / "run.json").write_text(json.dumps(isolated.meta))
                            raise failure
                self.assertIs(caught.exception, failure)
                self.assertTrue(any("cleanup failed" in note for note in failure.__notes__))
            self.assertIn("server closed", events)
            self.assertEqual(json.loads((root / "run.json").read_text()), meta)
            if setup_failure:
                self.assertNotIn("host started", events)
                self.assertNotIn(("host", "pause"), events)
            else:
                self.assertIn(("host", "pause"), events)


if __name__ == "__main__":
    unittest.main()
