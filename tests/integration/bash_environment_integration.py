#!/usr/bin/env python3
import http.server
from contextlib import ExitStack
import json
import os
import pathlib
import re
import shutil
import os_semantics
import subprocess
import sys
import tempfile
import threading

import model_fixture as fixture
import host_process
from host_process import TestHTTPServer, canonical_fixture_root, dispose_all, retain_failure_state, start_ready_process, stop_process, wait_for

HOST_SECRET = "host-only-secret-5c1e"
CLIENT_PATH = "/client/bin:/usr/bin:/bin"
STARTUP_MARKER = "BASH_STARTUP_MARKER"
SHOW = ('printf "ENV[%s|%s|%s|%s|%s]" "${CLIENT_MARK-unset}" "${HOST_SECRET-unset}" '
        '"${RUI_FAKE-unset}" "$PATH" "$RUI_SENDER_HANDLE"')
RESULT = re.compile(r"ENV\[([^|\]]*)\|([^|\]]*)\|([^|\]]*)\|([^|\]]*)\|([^\]]*)\]")


def session_of(request):
    return fixture.instructions_session(fixture.request_system_prompt(request))


def last_user_text(request):
    return next(item["content"] for item in reversed(request["input"]) if item.get("role") == "user")[-1]["text"]


def tool_outputs(request):
    items = request["input"]
    last_user = max(index for index, item in enumerate(items) if item.get("role") == "user")
    return [item["output"] for item in items[last_user:] if item.get("type") == "function_call_output"]


class Model(TestHTTPServer):

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.lock = threading.Lock()
        self.calls = 0
        self.results = {}

    def respond(self, request):
        session = session_of(request)
        outputs = tool_outputs(request)
        with self.lock:
            self.calls += 1
            name = f"call-{self.calls}"
            if outputs:
                found = RESULT.search(outputs[-1])
                if found:
                    self.results.setdefault(session, []).append((found.groups(), outputs[-1]))
                return fixture.sse_answer(f"{name}-answer", f"{name}-reasoning", f"{name}-message", "done")[0]
        text = last_user_text(request)
        command = SHOW if text == "show" else f"printf show | rui session send --session {text.removeprefix('relay ')}"
        arguments = json.dumps({"cmd": command, "timeout_ms": 20000, "description": "Report the environment"}, separators=(",", ":"))
        return fixture.sse_tool_calls(f"{name}-calls", [("bash", f"{name}-call", arguments)])


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        payload = self.server.respond(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(payload)
        self.close_connection = True

    def log_message(self, _format, *_args):
        pass


def terminal(home, **variables):
    return {"PATH": CLIENT_PATH, "HOME": str(home), "RUI_FAKE": "stripped", **variables}


def run(environment, *args, expect=0, input=None):
    completed = subprocess.run([str(fixture.RUI), *map(str, args)], text=True, capture_output=True,
                            timeout=15, env=environment, input=input)
    assert completed.returncode == expect, (args, completed)
    return completed


def raw_message(socket_path, store, key, session, header, entries):
    body = json.dumps({"version": host_process.WIRE_VERSION, "kind": "message", "store": str(store), "key": key, "session": session,
                       "text": {"state": "value", "value": "show"}},
                      separators=(",", ":")).encode()
    with os_semantics.unix_stream() as connection:
        connection.settimeout(10)
        connection.connect(socket_path)
        connection.sendall(b"POST /v1/message HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\n"
                           + header + f"Content-Length: {65537 + len(body)}\r\n\r\n".encode() + entries)
        response = b""
        while part := connection.recv(65536):
            response += part
    head, reply = response.split(b"\r\n\r\n", 1)
    return int(head.split(b" ")[1]), json.loads(reply)


def main(placement="default"):
    state = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-bash-environment."))
    host = endpoint = thread = None
    interfaces = ExitStack()
    completed = False
    try:
        home = state / "home"
        home.mkdir()
        workspace = state / "workspace"
        workspace.mkdir()
        store = state / "store"
        installed = state / "bin" / "rui"
        installed.parent.mkdir()
        shutil.copy2(fixture.RUI, installed)
        fixture.RUI = installed
        endpoint = Model()
        thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
        thread.start()
        if placement != "default":
            run(terminal(home), "host", "set", "--store", store, "store.sqlite.dir", state / "data")
            if placement == "moved-interface":
                run(terminal(home), "host", "set", "--store", store, "interface.dir",
                    interfaces.enter_context(host_process.short_interface_directory()))
        host, fields = start_ready_process(
            fixture.host_arguments(store, f"http://127.0.0.1:{endpoint.server_port}/responses"),
            env={"PATH": os.environ["PATH"], "HOME": str(home), "HOST_SECRET": HOST_SECRET},
            required_fields={"execution": "enabled"})
        rui_dir = str(fixture.RUI.parent)

        def configure(environment):
            reply = json.loads(run(environment, "session", "configure", "--store", store, "--workspace", workspace,
                                   "--connection", "codex", "--model", "gpt-6-sol", "--tools", "bash",
                                   "--permission-mode", "bypass").stdout)
            return reply["context"]["session"]

        def send(environment, session, text, key, expect=0):
            return run(environment, "session", "send", "--store", store, "--session", session,
                       "--record", state / f"{key}.json", "--key", key, input=text, expect=expect)

        def next_result(session, count):
            results = wait_for(lambda: endpoint.results.get(session, [])[count:] or None,
                               f"Bash result {count + 1} of {session}", timeout=20)
            fields, output = results[0]
            assert STARTUP_MARKER not in output, output
            assert fields[-1], output
            return fields[:-1]

        startup = state / "startup.bash"
        startup.write_text(f"printf '{STARTUP_MARKER}\n'\n")
        a = terminal(home, CLIENT_MARK="terminal-a", BASH_ENV=str(startup))
        session = configure(a)
        send(a, session, "show", "first")
        assert next_result(session, 0) == ("terminal-a", "unset", "unset", f"{rui_dir}:{CLIENT_PATH}")
        saved = (state / "first.json").read_text()
        assert "terminal-a" not in saved and CLIENT_PATH not in saved, saved

        b = terminal(home, CLIENT_MARK="terminal-b")
        send(b, session, "show", "second")
        assert next_result(session, 1)[0] == "terminal-b"

        relay = configure(a)
        send(terminal(home, CLIENT_MARK="terminal-p"), relay, f"relay {session}", "relay-person")
        assert next_result(session, 2)[0] == "terminal-p"
        quiet = configure(a)
        send(terminal(home, CLIENT_MARK="terminal-p"), relay, f"relay {quiet}", "relay-quiet")
        assert next_result(quiet, 0)[0] == "terminal-p"

        large = terminal(home, CLIENT_MARK="terminal-large", LARGE_VARIABLE="x" * (64 * 1024))
        refused = send(large, session, "show", "large", expect=2)
        assert "nothing was sent" in refused.stderr and "LARGE_VARIABLE" in refused.stderr, refused.stderr
        unsent = json.loads(run(b, "request", "inspect", "--store", store, "--key", "large").stdout)
        assert unsent["observation"]["status"] == "absent", unsent
        recovered = json.loads(run(terminal(home, CLIENT_MARK="terminal-c"), "request", "recover", "--store", store,
                                   "--record", state / "large.json", "--kind", "message").stdout)
        assert recovered["answer"]["status"] == "accepted" and recovered["answer"]["replayed"] is False, recovered
        assert next_result(session, 3)[0] == "terminal-c"
        saved = (state / "large.json").read_text()
        assert "terminal-" not in saved and "xxxxxxxx" not in saved, saved

        socket_path = fields["socket"]
        for key, header, entries, status, code in (
            ("raw-missing", b"", b"", 400, "environment_required"),
            ("raw-large", b"X-Rui-Environment-Bytes: 65537\r\n", b"", 413, "environment_too_large"),
            ("raw-malformed", b"X-Rui-Environment-Bytes: 3\r\n", b"A=1", 400, "invalid_environment"),
            ("raw-repeated", b"X-Rui-Environment-Bytes: 8\r\n", b"A=1\0A=2\0", 400, "invalid_environment"),
        ):
            answered, reply = raw_message(socket_path, fields["store"], key, session, header, entries)
            assert (answered, reply["code"]) == (status, code), (key, answered, reply)
            absent = json.loads(run(b, "request", "inspect", "--store", store, "--key", key).stdout)
            assert absent["observation"]["status"] == "absent", absent
        assert len(endpoint.results[session]) == 4, endpoint.results
        completed = True
        print(f"bash environment {placement} passed: first Bash, later terminal, peer rank and fill, size refusal and recovery, Host refusals", flush=True)
    finally:
        incoming = sys.exc_info()[1]
        cleanups = []
        if host is not None:
            cleanups.append(lambda: stop_process(host))
        if endpoint is not None:
            cleanups.extend((endpoint.shutdown, endpoint.server_close))
        if thread is not None:
            cleanups.append(lambda: thread.join(timeout=5))
        dispose_all(*cleanups, interfaces.close)
        if completed and incoming is None:
            shutil.rmtree(state)
        else:
            retain_failure_state("Bash environment failure state", state)


if __name__ == "__main__":
    host_process.enter()
    original_rui = fixture.RUI
    for placement in ("default", "moved-store", "moved-interface"):
        fixture.RUI = original_rui
        main(placement)
