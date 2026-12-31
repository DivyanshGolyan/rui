import http.server
import json
import pathlib
import re
import sqlite3
import subprocess
import threading

from canonical_fixture import announced
import host_process
import model_fixture
from product_defaults import compaction_trigger


TASK = "attached CLI environment\n雪\n"
SHOW = 'printf "ATTACHED_ENV[%s|%s]" "${ATTACHED_MARK-unset}" "$(pwd -P)"'
ENVIRONMENT = re.compile(r"ATTACHED_ENV\[([^|\]]*)\|([^\]]*)\]")


class AttachedModel(host_process.TestHTTPServer):
    def __init__(self, directory):
        super().__init__(("127.0.0.1", 0), AttachedHandler)
        self.directory = directory
        self.release = threading.Event()
        self.requested = threading.Event()
        self.requests = []
        self.lock = threading.Lock()

    def respond(self, request):
        session = model_fixture.instructions_session(model_fixture.request_system_prompt(request))
        inputs = request["input"]
        last_user = max(index for index, item in enumerate(inputs) if item.get("role") == "user")
        text = inputs[last_user]["content"][-1]["text"]
        outputs = [item["output"] for item in inputs[last_user:] if item.get("type") == "function_call_output"]
        with self.lock:
            self.requests.append((session, request))
            name = f"attached-{len(self.requests)}"
        if text == TASK and not outputs:
            self.requested.set()
            assert self.release.wait(30), "the attached CLI caller did not release its first model reply"
            return model_fixture.sse_tool_calls(name, [model_fixture.shell_open("attached-open", self.directory)])
        if text == TASK and len(outputs) == 1:
            identity = model_fixture.shell_id(request, "attached-open")
            return model_fixture.sse_tool_calls(name, [model_fixture.shell_run("attached-run", identity, SHOW,
                timeout_ms=10000, description="Report the shell environment and directory")])
        return model_fixture.sse_answer(name, name + "-reason", name + "-message", "attached CLI done")[0]


class AttachedHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        payload = self.server.respond(request)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(payload)
        self.close_connection = True

    def log_message(self, *_args):
        pass


def attached_creation(binary, directory, root, env, *, scalar=None):
    root, directory = pathlib.Path(root), pathlib.Path(directory)
    home, workspace, elsewhere = (root / name for name in ("attached-home", "attached-workspace", "attached-cwd"))
    for path in (home, workspace, elsewhere):
        path.mkdir(mode=0o700)
    clean = dict(env, HOME=str(home), ATTACHED_MARK="caller")
    for name in ("RUI_STORE", "RUI_ADDRESS", "RUI_SENDER_HANDLE", "RUI_RUNTIME_DIR"):
        clean.pop(name, None)

    def invoke(*args, input=None, mark="caller", expect=0, without_home=False):
        environment = dict(clean, ATTACHED_MARK=mark)
        if without_home:
            environment.pop("HOME", None)
        result = subprocess.run([str(binary), *map(str, args)], cwd=elsewhere,
                                env=environment, input=input,
                                text=True, capture_output=True, timeout=40)
        assert result.returncode == expect, (args, result)
        return result

    def value(*args, **kwargs):
        return json.loads(invoke(*args, **kwargs).stdout)

    def inspect(session):
        return value("session", "inspect", "--store", directory, "--session", session)

    def configuration(session):
        settings = inspect(session)["session"]
        assert "workspace" not in settings, settings
        return {name: settings[name] for name in ("parent", "connection", "model", "revision",
                                                 "tools", "loaded_tools", "permission_mode")}

    def wait(handle):
        result = value("request", "wait", handle, "--timeout-seconds", "25")
        assert result["observation"]["state"] == "completed", result
        return result

    def sqlite_scalar(statement):
        with sqlite3.connect((directory / "rui.sqlite3").as_uri() + "?mode=ro", uri=True) as database:
            return database.execute(statement).fetchone()[0]

    sql_expectations = {}

    def expect_count(statement, expected):
        sql_expectations[statement] = expected
        if scalar is not None:
            assert scalar(statement) == expected, (statement, expected)

    def audit():
        read = scalar or sqlite_scalar
        for statement, expected in sql_expectations.items():
            actual = read(statement)
            assert actual == expected, (statement, expected, actual)

    def session_refs():
        return {row["reference"] for row in value("session", "list", "--store", directory)["sessions"]}

    def child_spec(*, tools="shell", loaded="shell", permission="ask"):
        return ["--connection", "codex", "--model", "gpt-6-sol", "--tools", tools, "--loaded-tools", loaded,
                "--permission-mode", permission, "--reasoning-effort", "low", "--compaction-trigger", "100000"]

    spec = child_spec(permission="bypass")
    endpoint = AttachedModel(workspace.resolve())
    endpoint.start()
    host = None
    args = [str(binary), "host", "serve", "--store", str(directory), "--set", "providers={}",
            "--set", f"providers.codex.endpoint=http://127.0.0.1:{endpoint.server_port}/responses",
            "--set", f"providers.openai.endpoint=http://127.0.0.1:{endpoint.server_port}/responses",
            "--set", "providers.openai.unauthenticated=true", "--set", "providers.codex.unauthenticated=true",
            "--test-call-ceiling", "2"]
    try:
        host, _ = host_process.start_ready_process(args, env=dict(clean, ATTACHED_MARK="host"),
                                                  required_fields={"execution": "enabled"})
        invoke("defaults", "configure", "--store", directory, "--connection", "openai", "--model", "gpt-6.1-sol")
        parent = value("session", "configure", "--store", directory, *spec)["context"]["session"]
        seed = invoke("session", "send", "--store", directory, "--session", parent,
                      input="send from the original parent client", mark="parent-original")
        wait(announced(seed))
        invoke("session", "configure", "--store", directory, "--session", parent,
               "--tools", "find_tools,shell", "--loaded-tools", "find_tools")
        saved_parent = configuration(parent)
        assert saved_parent["tools"] == ["find_tools", "shell"], saved_parent
        assert saved_parent["loaded_tools"] == ["find_tools"], saved_parent
        for saved_provider, door, explicit in (("openai", "configure", False), ("openai", "start", True),
                                               ("codex", "configure", True), ("codex", "start", False)):
            invoke("defaults", "configure", "--connection", saved_provider, "--model", "gpt-6.1-sol")
            key = f"parent-compaction-{saved_provider}-{door}-{explicit}"
            record = root / (key + ".json")
            options = ["--compaction-trigger", "2000"] if explicit else []
            created = value("session", door, "--store", directory, "--parent", parent,
                            "--model", "gpt-6.1-sol", "--tools", "shell", "--loaded-tools", "shell",
                            "--permission-mode", "bypass", "--record", record, "--key", key, *options,
                            input="attached compaction evidence" if door == "start" else None)
            captured = json.loads(record.read_bytes())["configuration"]
            assert captured["connection"] == saved_provider and "workspace" not in captured, captured
            if explicit:
                assert captured["compactAt"] == 2000, captured
            else:
                assert "compactAt" not in captured, captured
            child = created["context"]["session"]
            saved = inspect(child)["session"]
            assert saved["parent"] == parent and saved["connection"] == saved_provider, saved
            assert "workspace" not in saved and saved["model"] == "gpt-6.1-sol", saved
            owner = "openai" if saved_provider == "codex" else None
            expected = "2000" if explicit else str(compaction_trigger(
                saved_provider, "gpt-6.1-sol", catalog_provider=owner))
            assert saved["compaction_trigger"] == expected, saved
            assert saved["compaction_trigger_override"] == expected, saved
            if door == "start":
                ended = value("request", "wait", "--store", directory, "--key", created["context"]["key"],
                              "--timeout-seconds", "25")
                assert ended["observation"]["state"] == "completed", ended
            replay = value("request", "recover", "--store", directory, "--record", record,
                           "--kind", "message" if door == "start" else "configure")
            assert replay["answer"]["replayed"] is True and replay["context"]["session"] == child, replay
            switched = value("session", "configure", "--store", directory, "--session", child,
                             "--connection", "openai", "--model", "gpt-6.2-astra")
            assert switched["answer"]["status"] == "accepted", switched
            expected_switch = "2000" if explicit else str(compaction_trigger("openai", "gpt-6.2-astra", catalog_provider=None))
            assert inspect(child)["session"]["compaction_trigger"] == expected_switch
        invoke("defaults", "configure", "--connection", "openai", "--model", "gpt-6.1-sol")
        assert configuration(parent) == saved_parent
        print("attached CLI: OpenAI/Codex saved bindings set child compaction and explicit overrides", flush=True)
        records = []
        for door in ("configure", "start"):
            dropped = invoke("session", door, "--store", directory, "--parent", parent, *spec,
                             "--test-drop-reply", "after-commit", input=TASK if door == "start" else None, expect=4)
            assert "[reply_unconfirmed]" in dropped.stderr, dropped
            handle = announced(dropped)
            record = home / ".config/rui/requests" / (handle + ".json")
            routing = record.with_name(record.name + ".routing")
            original, route = record.read_bytes(), routing.read_bytes()
            captured = json.loads(original)
            assert captured["session"] == "" and captured["configuration"]["parent"] == parent, captured
            assert captured["kind"] == ("message" if door == "start" else "configure"), captured
            assert captured["configuration"]["connection"] == "codex" and "workspace" not in captured["configuration"], captured
            assert captured["configuration"]["tools"] == ["shell"], captured
            if door == "start":
                assert captured["text"] == {"state": "value", "value": TASK}, captured
                assert endpoint.requested.wait(15), "the atomic child did not reach the provider"
                newer = invoke("session", "send", "--store", directory, "--session", parent,
                               input="send from a different parent client during child creation", mark="parent-newer")
                wait(announced(newer))
            replay = value("request", "recover", handle, mark="recover-caller")
            child = replay["context"]["session"]
            assert replay["answer"]["replayed"] is True, replay
            assert replay["context"]["key"] == handle, replay
            current = inspect(child)
            settings = current["session"]
            assert settings["parent"] == parent and settings["connection"] == "codex", settings
            assert "workspace" not in settings and settings["tools"] == ["shell"], settings
            assert settings["loaded_tools"] == ["shell"] and settings["permission_mode"] == "bypass", settings
            expect_count(f"SELECT count(*) FROM session WHERE session_ref='{child}' AND parent_ref='{parent}'", 1)
            expected_messages = int(door == "start")
            expect_count(f"SELECT count(*) FROM admission WHERE session_ref='{child}' AND source_kind IS NOT NULL", expected_messages)
            expect_count(f"SELECT count(*) FROM command WHERE target='{child}'", 1)
            if door == "configure":
                assert current["first_message"] is None and current["pending_messages"] == "0", current
            else:
                endpoint.release.set()
                wait(handle)
                assert invoke("request", "read-result", handle).stdout == "attached CLI done"
                child_requests = [request for session, request in endpoint.requests if session == child]
                assert len(child_requests) == 3, child_requests
                output, = [item["output"] for item in child_requests[-1]["input"]
                           if item.get("type") == "function_call_output" and item["call_id"] == "attached-run"]
                found = ENVIRONMENT.search(output)
                assert found and found.groups() == ("unset", str(workspace.resolve())), output
                offered = {tool["name"] for item in child_requests[0]["input"]
                           if item.get("type") == "additional_tools" for tool in item["tools"]}
                assert offered == {"shell"}, child_requests[0]
                expect_count(f"SELECT count(*) FROM admission WHERE session_ref='{child}' AND source_kind IS NOT NULL", 1)
            assert record.read_bytes() == original and routing.read_bytes() == route
            records.append((handle, child, original, route, record, routing, expected_messages))

        for handle, child, _original, _route, _record, _routing, messages in records:
            door = "start" if messages else "configure"
            before = session_refs()
            changed = value("session", door, "--store", directory, "--parent", child, *spec,
                            "--record", home / (handle + "-changed-parent.json"), "--key", handle,
                            input=TASK if messages else None, expect=3)
            assert changed["answer"]["status"] == "conflict", changed
            if messages:
                changed = value("session", "start", "--store", directory, "--parent", parent, *spec,
                                "--record", home / (handle + "-changed-task.json"), "--key", handle,
                                input=TASK + "changed", expect=3)
                assert changed["answer"]["status"] == "conflict", changed
            assert session_refs() == before
            expect_count(f"SELECT count(*) FROM admission WHERE session_ref='{child}' AND source_kind IS NOT NULL", messages)

        direct = value("session", "start", "--store", directory, "--parent", parent,
                       *spec, input="attached start receipt evidence")
        assert direct["configuration"]["connection"] == "codex" and direct["configuration"]["parent"] == parent, direct
        direct_child = direct["context"]["session"]
        wait(direct["context"]["key"])
        assert configuration(direct_child)["parent"] == parent
        expect_count(f"SELECT count(*) FROM admission WHERE session_ref='{direct_child}' AND source_kind IS NOT NULL", 1)
        narrow = value("session", "configure", "--store", directory, "--parent", parent, *child_spec())
        omitted = value("session", "configure", "--store", directory, "--parent", parent,
                        "--connection", "openai", "--model", "gpt-6-sol")
        defaults = configuration(omitted["context"]["session"])
        assert defaults["parent"] == parent and defaults["connection"] == "openai", defaults
        assert defaults["permission_mode"] == "ask" and set(defaults["tools"]) <= set(saved_parent["tools"]), defaults
        limited = narrow["context"]["session"]
        grant = configuration(limited)
        assert grant["permission_mode"] == "ask" and grant["tools"] == ["shell"], grant
        for flag, setting, code in (("--tools", "shell,find_tools", "tools_not_in_parent"),
                                    ("--permission-mode", "bypass", "permission_mode_wider_than_parent")):
            refused = invoke("session", "configure", "--store", directory, "--session", limited, flag, setting, expect=3)
            handle = announced(refused)
            for result in (refused, invoke("request", "recover", handle, expect=3)):
                assert json.loads(result.stdout)["answer"]["code"] == code, result
                assert "initial" in result.stderr and "Nothing was changed." in result.stderr, result
                assert "parent" not in result.stderr.split("[")[0] and "created" not in result.stderr, result
            assert configuration(limited) == grant
        assert configuration(parent) == saved_parent
        invoke("session", "configure", "--store", directory, "--session", parent, "--permission-mode", "ask")
        archived = value("session", "configure", "--store", directory, *spec)["context"]["session"]
        invoke("session", "archive", "--store", directory, "--session", archived)
        known = session_refs()
        unknown = next(f"{number:06d}" for number in range(len(known) + 1) if f"{number:06d}" not in known)
        rejected_records = []
        cases = [
            ("loaded", parent, child_spec(loaded="find_tools"), "loaded_tools_not_in_tools"),
            ("unreachable", parent, child_spec(loaded="none"), "loaded_tools_unreachable"),
            ("tools", parent, child_spec(tools="shell,web_search"), "tools_not_in_parent"),
            ("permission", parent, child_spec(permission="bypass"), "permission_mode_wider_than_parent"),
            ("unknown", unknown, child_spec(), "unknown_session"),
            ("archived", archived, child_spec(), "unknown_session"),
        ]
        for ordinal, (name, selected, options, code) in enumerate(cases):
            door = ("configure", "start")[ordinal % 2]
            before = session_refs()
            rejected = invoke("session", door, "--store", directory, "--parent", selected, *options,
                              input=TASK if door == "start" else None, expect=3)
            handle = announced(rejected)
            answer = json.loads(rejected.stdout)["answer"]
            assert answer["status"] == "rejected" and answer["code"] == code and not answer["replayed"], (name, rejected)
            replay = value("request", "recover", handle, expect=3)["answer"]
            assert replay["status"] == "rejected" and replay["code"] == code and replay["replayed"], replay
            if name in ("tools", "permission"):
                assert "parent" in rejected.stderr and "Nothing was created." in rejected.stderr, rejected
            assert session_refs() == before
            expect_count(f"SELECT count(*) FROM admission WHERE command_key='{handle}'", 0)
            rejected_records.append((handle, code))
        refused_update = invoke("session", "configure", "--store", directory, "--session", parent,
                                "--parent", parent, "--permission-mode", "ask", expect=3)
        update_handle = announced(refused_update)
        assert json.loads(refused_update.stdout)["answer"]["code"] == "parent_on_update", refused_update
        rejected_records.append((update_handle, "parent_on_update"))
        parent_after_refusals = configuration(parent)
        assert parent_after_refusals["tools"] == saved_parent["tools"]
        assert parent_after_refusals["loaded_tools"] == saved_parent["loaded_tools"]

        preferences = home / ".config/rui/preferences"
        saved_preferences = preferences.read_bytes()
        assert b"connection=openai\n" in saved_preferences, saved_preferences
        try:
            for mode, door in (("no-home", "configure"), ("stale-provider", "start")):
                if mode == "stale-provider":
                    preferences.write_bytes(saved_preferences.replace(b"connection=openai\n", b"connection=retired-provider\n"))
                for name, selected, options, code in (cases[0], cases[1], cases[4], cases[5]):
                    key = f"attached-{mode}-{door}-{name}"
                    record = home / (key + ".json")
                    before = session_refs()
                    rejected = value("session", door, "--store", directory, "--parent", selected,
                                     *options, "--record", record, "--key", key,
                                     input=TASK if door == "start" else None,
                                     without_home=mode == "no-home", expect=3)
                    assert rejected["answer"]["code"] == code, rejected
                    captured = json.loads(record.read_bytes())
                    assert captured["configuration"]["parent"] == selected, captured
                    assert captured["configuration"]["connection"] == "codex", captured
                    replay = value("request", "recover", "--store", directory, "--record", record,
                                   "--kind", "message" if door == "start" else "configure",
                                   without_home=mode == "no-home", expect=3)["answer"]
                    assert replay["code"] == code and replay["replayed"], replay
                    assert session_refs() == before
                    expect_count(f"SELECT count(*) FROM admission WHERE command_key='{key}'", 0)
        finally:
            preferences.write_bytes(saved_preferences)

        host_process.stop_process(host)
        host = None
        audit()
        host, _ = host_process.start_ready_process(args, env=clean, required_fields={"execution": "enabled"})
        for handle, child, original, route, record, routing, messages in records:
            replay = value("request", "recover", handle)
            assert replay["context"]["session"] == child and replay["answer"]["replayed"], replay
            settings = inspect(child)["session"]
            assert settings["parent"] == parent and settings["tools"] == ["shell"], settings
            expect_count(f"SELECT count(*) FROM admission WHERE session_ref='{child}' AND source_kind IS NOT NULL", messages)
            assert record.read_bytes() == original and routing.read_bytes() == route
        for handle, code in rejected_records:
            replay = value("request", "recover", handle, expect=3)["answer"]
            assert replay["code"] == code and replay["replayed"], replay
        assert configuration(parent) == parent_after_refusals
        host_process.stop_process(host)
        host = None
        audit()
        print("attached CLI: explicit child binding, atomic start, isolated shell, refusal and reopen replay passed", flush=True)
    finally:
        host_process.dispose_all(endpoint.release.set,
                                 lambda: host_process.stop_process(host) if host is not None else None,
                                 endpoint.retire)
