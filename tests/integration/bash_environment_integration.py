#!/usr/bin/env python3
import http.server
from contextlib import ExitStack
import json
import os
import shlex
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
SHOW = ('test -n "$RUI_SENDER_HANDLE" && printf "%s\\n" "$PWD" "${CLIENT_MARK-unset}" '
        '"${HOST_SECRET-unset}" "${RUI_FAKE-unset}" "${LARGE_VARIABLE-unset}" "${LOCAL_MARK-unset}" "$PATH"')
LOST = "Shell unavailable. Open a new shell."


def tool_outputs(request):
    items = request["input"]
    last_user = max(index for index, item in enumerate(items) if item.get("role") == "user")
    return [item for item in items[last_user:] if item.get("type") == "function_call_output"]


class Model(TestHTTPServer):

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.lock = threading.Lock()
        self.proposals = {}
        self.requests = []
        self.results = {}

    def propose(self, session, key, calls):
        with self.lock:
            assert session not in self.proposals and key not in self.results
            self.proposals[session] = key, calls

    def respond(self, request):
        session = fixture.instructions_session(fixture.request_system_prompt(request))
        with self.lock:
            self.requests.append(request)
            key, calls = self.proposals[session]
            if not tool_outputs(request):
                return fixture.sse_tool_calls(f"{key}-calls", calls)
            del self.proposals[session]
            self.results[key] = request
        return fixture.sse_answer(f"{key}-answer", f"{key}-reasoning", f"{key}-message", "done")[0]

    def outputs(self, key, calls):
        request = wait_for(lambda: self.results.get(key), f"{key} continuation", timeout=20)
        outputs = tool_outputs(request)
        assert [item["call_id"] for item in outputs] == [call[1] for call in calls], outputs
        return [item["output"] for item in outputs]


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


def run(environment, *args, input=None, cwd=None):
    completed = subprocess.run([str(fixture.RUI), *map(str, args)], text=True, capture_output=True,
                               timeout=15, env=environment, input=input, cwd=cwd)
    assert completed.returncode == 0, (args, completed)
    return completed


def raw_message(socket_path, store, key, session, header=b"", entries=b""):
    body = entries + json.dumps({"version": host_process.WIRE_VERSION, "kind": "message", "store": str(store),
                                 "key": key, "session": session, "text": {"state": "value", "value": "show"}},
                                separators=(",", ":")).encode()
    with os_semantics.unix_stream() as connection:
        connection.settimeout(10)
        connection.connect(socket_path)
        connection.sendall(b"POST /v1/message HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\n"
                           + header + f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        response = b""
        while part := connection.recv(65536):
            response += part
    head, reply = response.split(b"\r\n\r\n", 1)
    return int(head.split(b" ")[1]), json.loads(reply)


def change(call_id, identity, directory):
    return "shell", call_id, json.dumps({"operation": "configure", "id": identity, "directory": str(directory)})


def main(placement="default"):
    state = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-bash-environment."))
    host = endpoint = None
    interfaces = ExitStack()
    completed = False
    try:
        home = state / "home"
        home.mkdir()
        alpha, beta, other = (state / name for name in ("alpha", "beta", "unrelated"))
        for directory in (alpha, beta, other):
            directory.mkdir()
            (directory / "AGENTS.md").write_text(f"guidance-{directory.name}-only")
        store = state / "store"
        installed = state / "bin" / "rui"
        installed.parent.mkdir()
        shutil.copy2(fixture.RUI, installed)
        fixture.RUI = installed
        endpoint = Model()
        endpoint.start()
        if placement != "default":
            run(terminal(home), "host", "set", "--store", store, "store.sqlite.dir", state / "data")
            if placement == "moved-interface":
                run(terminal(home), "host", "set", "--store", store, "interface.dir",
                    interfaces.enter_context(host_process.short_interface_directory()))
        host, fields = start_ready_process(
            fixture.host_arguments(store, f"http://127.0.0.1:{endpoint.server_port}/responses"),
            env={"PATH": os.environ["PATH"], "HOME": str(home), "HOST_SECRET": HOST_SECRET},
            required_fields={"execution": "enabled"})

        def configure(environment):
            reply = json.loads(run(environment, "session", "configure", "--store", store,
                                   "--connection", "codex", "--model", "gpt-6-sol", "--tools", "shell",
                                   "--permission-mode", "bypass", cwd=other).stdout)
            return reply["context"]["session"]

        def send(environment, session, key, calls, *, cwd=home):
            endpoint.propose(session, key, calls)
            record = state / f"{key}.json"
            run(environment, "session", "send", "--store", store, "--session", session,
                "--record", record, "--key", key, input=key, cwd=cwd)
            saved = record.read_text()
            assert all(part not in saved for part in ("terminal-", CLIENT_PATH, "xxxxxxxx", str(other))), saved
            return endpoint.outputs(key, calls)

        def check(output, directory):
            status, stream, cwd, *values, path = output.splitlines()
            assert status == "Bash succeeded. Exit code: 0." and stream == "stdout:", output
            assert cwd == str(directory) and values == ["unset"] * 5, output
            assert path.split(":")[0] == str(installed.parent) and "/client/bin" not in path, path
            return path

        startup = state / "startup.bash"
        startup.write_text(f"printf '{STARTUP_MARKER}\\n'\n")
        a = terminal(home, CLIENT_MARK="terminal-a", BASH_ENV=str(startup))
        b = terminal(home, CLIENT_MARK="terminal-b", PATH="/different-client/bin:/bin")
        session = configure(a)
        opened = send(a, session, "first", [fixture.shell_open("open-a", alpha), fixture.shell_open("open-b", beta)], cwd=other)
        for result, directory in zip(opened, (alpha, beta), strict=True):
            setup = json.loads(result)
            assert setup["directory"] == str(directory) and f"guidance-{directory.name}-only" in setup["guidance"], setup
        left = fixture.shell_id(endpoint.results["first"], "open-a")
        right = fixture.shell_id(endpoint.results["first"], "open-b")
        assert left != right
        first, second = send(a, session, "show", [
            fixture.shell_run("show-a", left, SHOW + f"; export LOCAL_MARK=dirty; cd {shlex.quote(str(other))}"),
            fixture.shell_run("show-b", right, SHOW),
        ], cwd=other)
        path = check(first, alpha)
        assert check(second, beta) == path
        again, unchanged = send(b, session, "second", [fixture.shell_run("again-a", left, SHOW),
                                                       fixture.shell_run("again-b", right, SHOW)])
        assert check(again, alpha) == check(unchanged, beta) == path

        large = terminal(home, CLIENT_MARK="terminal-large", LARGE_VARIABLE="x" * (64 * 1024))
        output, = send(large, session, "large", [fixture.shell_run("large-call", left, SHOW)])
        assert check(output, alpha) == path
        recovered = json.loads(run(b, "request", "recover", "--store", store,
                                   "--record", state / "large.json", "--kind", "message").stdout)
        assert recovered["answer"]["status"] == "accepted" and recovered["answer"]["replayed"] is True, recovered

        relay = configure(a)
        send(b, relay, "relay-open", [fixture.shell_open("peer-open", beta)])
        peer = fixture.shell_id(endpoint.results["relay-open"], "peer-open")
        forbidden = state / "cross-session"
        foreign, = send(a, relay, "foreign", [fixture.shell_run("peer-invalid", left, f"touch {shlex.quote(str(forbidden))}")])
        assert foreign == LOST and not forbidden.exists(), foreign
        quiet = configure(a)
        for target, key, calls in ((session, "peer-existing", [fixture.shell_run("peer-show", left, SHOW)]),
                                   (quiet, "peer-first", [fixture.shell_open("quiet-open", alpha)])):
            endpoint.propose(target, key, calls)
            command = f"printf show | rui session send --session {target}"
            sent, = send(b, relay, f"relay-{key}", [fixture.shell_run(f"send-{key}", peer, command, timeout_ms=20000)])
            assert sent.startswith("Bash succeeded. Exit code: 0."), sent
            result, = endpoint.outputs(key, calls)
            if target == session:
                assert check(result, alpha) == path
        quiet_id = fixture.shell_id(endpoint.results["peer-first"], "quiet-open")
        output, = send(a, quiet, "quiet-show", [fixture.shell_run("quiet-call", quiet_id, SHOW)])
        assert check(output, alpha) == path

        broken = state / "broken"
        broken.mkdir()
        (broken / "AGENTS.md").symlink_to("AGENTS.md")
        dangling = state / "dangling"
        dangling.mkdir()
        link = dangling / "AGENTS.md"
        link.symlink_to("missing")
        for key, directory in (("bad-directory", state / "absent"), ("bad-rules", broken), ("missing-target", dangling)):
            failed, = send(b, session, key, [change(key, left, directory)])
            assert "Shell setup failed" in failed and str(directory) not in failed, failed
        output, = send(b, session, "unchanged", [fixture.shell_run("still-a", left, SHOW)])
        assert check(output, alpha) == path
        link.unlink()
        empty, = send(b, session, "missing-entry", [change("no-rules", left, dangling)])
        assert json.loads(empty) == {"id": left, "directory": str(dangling), "guidance": ""}, empty
        output, = send(b, session, "without-rules", [fixture.shell_run("no-rules-pwd", left, SHOW)])
        assert check(output, dangling) == path
        moved, = send(b, session, "change", [change("change-a", left, beta)])
        changed = json.loads(moved)
        assert changed["id"] == left and changed["directory"] == str(beta) and "guidance-beta-only" in changed["guidance"], moved
        send(b, session, "close", [("shell", "close-b", json.dumps({"operation": "close", "id": right}))])
        closed, = send(b, session, "closed", [fixture.shell_run("closed-b", right, f"touch {shlex.quote(str(forbidden))}")])
        assert closed == LOST and not forbidden.exists(), closed
        calls = [fixture.shell_run("raw-show", left, SHOW)]
        endpoint.propose(session, "raw", calls)
        status, reply = raw_message(fields["socket"], fields["store"], "raw", session)
        assert status == 200 and reply["answer"]["status"] == "accepted", reply
        output, = endpoint.outputs("raw", calls)
        assert check(output, beta) == path

        for key, header, entries in (
            ("raw-zero", b"X-Rui-Environment-Bytes: 0\r\n", b""),
            ("raw-large", b"X-Rui-Environment-Bytes: 65537\r\n", b""),
            ("raw-malformed", b"X-Rui-Environment-Bytes: 3\r\n", b"A=1"),
            ("raw-repeated", b"X-Rui-Environment-Bytes: 8\r\n", b"A=1\0A=2\0"),
        ):
            answered, reply = raw_message(fields["socket"], fields["store"], key, session, header, entries)
            assert (answered, reply["code"]) == (400, "invalid_environment"), (key, answered, reply)
            absent = json.loads(run(b, "request", "inspect", "--store", store, "--key", key).stdout)
            assert absent["observation"]["status"] == "absent", absent
        assert len(endpoint.requests) == 2 * len(endpoint.results) and not endpoint.proposals
        for request in endpoint.requests:
            text = json.dumps(request)
            assert all(token not in text for token in (HOST_SECRET, "terminal-", STARTUP_MARKER, "guidance-unrelated-only"))
            for item in request["input"]:
                if "guidance-" in json.dumps(item):
                    assert item.get("type") == "function_call_output" and item["call_id"] in {
                        "open-a", "open-b", "peer-open", "quiet-open", "change-a",
                    }, item
        completed = True
        print(f"shell isolation {placement} passed with explicit directories, guidance, peer sends and header refusals", flush=True)
    finally:
        incoming = sys.exc_info()[1]
        cleanups = []
        if host is not None:
            cleanups.append(lambda: stop_process(host))
        if endpoint is not None:
            cleanups.append(endpoint.retire)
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
