import errno
import json
import os
from terminal_process import close_pty, COLUMNS, ROWS, open_pty, spawn
from terminal_screen import BOX_TOP_RIGHT, ScreenCapture, shown
import re
import select
import shutil
import socketserver
import sqlite3
import subprocess
import sys
import tempfile
import termios
import threading
import time

import model_fixture as fixture
import host_process
from host_process import canonical_fixture_root, preserve_failure_metadata, retain_failure_state
import os_semantics
from canonical_fixture import ERROR, ERROR_BYTES, ReplyProxy, announced, invoke
from host_fixture import request

def content_failure(result):
    assert result.returncode == 1 and result.stdout == "", result
    return json.loads(result.stderr.splitlines()[0])


def expect_unconfirmed(result):
    assert result.returncode == 4 and "[internal_unexpected]" in result.stderr, result
    assert "[reply_unconfirmed]" in result.stderr, result
    assert "admitted:" not in result.stdout and "replayed:" not in result.stdout, result
    assert "no work was admitted" not in result.stdout, result


def expect_mutation_error(result, saved, *, human=False, status=500,
        reason="CanonicalStoreFailure", diagnostic=ERROR):
    context = {field: saved[field] for field in ("store", "key", "kind")}
    context["session"] = saved["target"]["session"] if "target" in saved else saved["session"]
    if human:
        for label, field in (("Store", "store"), ("Session", "session"), ("key", "key")):
            escaped = json.dumps(context[field], ensure_ascii=False)[1:-1]
            assert shown(f"{label}: {escaped}\n", result.stdout), result
        assert f"invocation: {reason} (HTTP {status}); outcome unconfirmed\n" in result.stdout, result
        if diagnostic:
            assert f"type: {diagnostic['type']}\ncode: {diagnostic['code']}\n" in result.stdout, result
        assert '"version"' not in result.stdout and '"answer"' not in result.stdout, result
        return
    observed = json.loads(result.stdout)
    expected = {"context": context, "error": {
        "status": str(status), "reason": reason, "certainty": "unconfirmed",
        "type": diagnostic["type"] if diagnostic else None,
        "code": diagnostic["code"] if diagnostic else None,
    }}
    if "target" in saved:
        expected["request_target"] = {field: saved["target"][field] for field in ("turn", "operation")}
    elif saved["kind"] == "permission_decision":
        expected["request_target"] = {field: saved[field] for field in ("action", "decision")}
    assert observed == expected, observed


def producer_cases(state):
    commands = {
        "configure": ["session", "configure", "--connection", "codex", "--model", "gpt-6-sol"],
        "message": ["session", "send"],
        "permission-decision": ["action", "allow", "--action", "7"],
        "permission-denial": ["action", "deny", "--action", "7"],
        "session-stop": ["session", "stop"],
        "model-interruption": ["session", "interrupt-model", "--turn", "3", "--operation", "5"],
    }
    for name, command in commands.items():
        kind = "permission-decision" if name == "permission-denial" else name
        for mode in ("raw", "generated"):
            home = state / f"{name}-{mode}"
            home.mkdir(mode=0o700)
            store = home / "store"
            record = home / "record.json"
            key = f"{kind}-{mode}"
            host = fixture.start_host(store, None, "--fault", "before-commit")
            try:
                address = (["--store", store, "--session", "k7m2qx"] if name == "message" else
                    ["--store", store] if name == "configure" else ["--store", store, "--session", "k7m2qx"])
                args = [*command, *address]
                if mode == "raw":
                    args += ["--record", record, "--key", key]
                result = invoke(home, *args, input="original mutation bytes" if kind == "message" else None)
                expect_unconfirmed(result)
                if mode != "raw":
                    key = announced(result)
                    record = home / ".config/rui/requests" / f"{key}.json"
                original = record.read_bytes()
                assert json.loads(original)["key"] == key, original
                expect_mutation_error(result, json.loads(original))
                assert host.wait(timeout=10) != 0, "Store fault did not fence the Host"
            finally:
                fixture.stop_host(host)
            if mode != "raw":
                host = fixture.start_host(store, None, "--fault", "before-commit")
                try:
                    recovered = invoke(home, "request", "recover", key)
                    expect_unconfirmed(recovered)
                    expect_mutation_error(recovered, json.loads(original))
                    assert record.read_bytes() == original, recovered
                finally:
                    fixture.stop_host(host)
            host = fixture.start_host(store, None, "--fault", "before-commit")
            try:
                retried = invoke(home, "request", "recover", "--store", store, "--record", record, "--kind", kind)
                expect_unconfirmed(retried)
                expect_mutation_error(retried, json.loads(original))
                assert record.read_bytes() == original, retried
            finally:
                fixture.stop_host(host)
    print("canonical producers: all five fenced HTTP mutation owners; typed explicit/generated JSON diagnostics and five retry kinds passed", flush=True)


def wrong_target(response, null_code=False):
    head, body = response.split(b"\r\n\r\n", 1)
    value = json.loads(body)
    answer = value["answer"]
    if null_code:
        value["code"] = None
    elif "target" in answer:
        answer["target"]["operation"] = str(int(answer["target"]["operation"]) + 1)
    elif "action" in answer:
        answer["decision"] = "allow_once" if answer["decision"] == "deny" else "deny"
    elif "input" in value:
        value["input"]["sha256"] = "00" * 32
    else:
        answer["session"] = ("other/session" if answer.get("created") is True else
            "000000" if answer.get("session") != "000000" else "111111")
    encoded = json.dumps(value, separators=(",", ":")).encode()
    return (head.split(b"\r\n", 1)[0] + b"\r\nContent-Type: application/json\r\n"
        b"X-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\nConnection: close\r\nContent-Length: "
        + str(len(encoded)).encode() + b"\r\n\r\n" + encoded)


def binding_cases(state):
    home = state / "binding"
    reason = "RequestBindingMismatch"
    rewrite = wrong_target
    home.mkdir(mode=0o700)
    store = home / "store"
    host = fixture.start_host(store, None)
    route = "/v1/message"
    try:
        session = fixture.configure(home, store, "binding-session", None, "gpt-6-sol")
        proxy = ReplyProxy(host, route, rewrite)
        try:
            result = invoke(home, "session", "send", "--store", store, "--session", session, input="a\nµ")
            assert result.returncode == 4 and "[reply_unconfirmed]" in result.stderr, result
            assert "(internal_unexpected)" in result.stderr, result
            assert "admitted:" not in result.stdout and "replayed:" not in result.stdout, result
        finally:
            proxy.close()
        request, original_reply = proxy.exchanges[0]
        saved = json.loads(request)
        key = saved["key"]
        assert announced(result) == key, result
        record = home / ".config/rui/requests" / f"{key}.json"
        assert record.read_bytes() == request
        expect_mutation_error(result, saved, status=200, reason=reason, diagnostic=None)
        for recovery in (["request", "recover", "--store", store, "--record", record, "--kind", "message"],
                         ["request", "recover", key]):
            proxy = ReplyProxy(host, route, rewrite)
            try:
                failed = invoke(home, *recovery)
                assert failed.returncode == 4 and "[reply_unconfirmed]" in failed.stderr, failed
                assert "(internal_unexpected)" in failed.stderr, failed
            finally:
                proxy.close()
            expect_mutation_error(failed, saved, status=200, reason=reason, diagnostic=None)
            assert record.read_bytes() == request
        original_answer = json.loads(original_reply.split(b"\r\n\r\n", 1)[1])["answer"]
        for recovery in (["request", "recover", "--store", store, "--record", record, "--kind", "message"],
                         ["request", "recover", key]):
            recovered = invoke(home, *recovery)
            replayed = json.loads(recovered.stdout)["answer"]
            assert recovered.returncode == (0 if original_answer["status"] == "accepted" else 3), recovered
            assert replayed["replayed"] is True and replayed["status"] == original_answer["status"], recovered
        assert record.read_bytes() == request
    finally:
        fixture.stop_host(host)
    print("mutation binding: generated Message rejects wrong digest; original-key replay preserved", flush=True)


def committed_cases(state):
    home = state / "committed"
    home.mkdir()
    store = home / "store"
    host = fixture.start_host(store, None)
    try:
        configured = invoke(home, "session", "configure", "--store", store,
            "--connection", "codex", "--model", "gpt-6-sol")
        assert configured.returncode == 0, configured
        session = json.loads(configured.stdout)["answer"]["session"]
        proxy = ReplyProxy(host, "/v1/message")
        try:
            result = invoke(home, "session", "send", "--store", store, "--session", session,
                input="original committed bytes")
            expect_unconfirmed(result)
        finally:
            proxy.close()
        request, reply = proxy.exchanges[0]
        assert reply.startswith(b"HTTP/1.1 200"), reply
        answer = json.loads(reply.split(b"\r\n\r\n", 1)[1])["answer"]
        assert answer["status"] == "accepted" and answer["replayed"] is False, answer
        key = json.loads(request)["key"]
        assert announced(result) == key, result
        record = home / ".config/rui/requests" / f"{key}.json"
        original = record.read_bytes()
        assert request == original, "transmission changed the captured inputs"
        saved = json.loads(original)
        assert saved["key"] == key and saved["store"] == str(store.resolve()) and saved["session"] == session, saved
        expect_mutation_error(result, saved)
        for _ in range(2):
            recovered = invoke(home, "request", "recover", key)
            assert recovered.returncode == 0, recovered
            assert json.loads(recovered.stdout)["answer"] == {**answer, "replayed": True}, recovered
            assert record.read_bytes() == original, "fatal diagnosis replaced original recovery inputs"
        for route, args in (
            ("/v1/observe-command", ["request", "inspect", "--key", key]),
            ("/v1/read-result", ["request", "read-result", "--key", key]),
            ("/v1/inspect-session", ["session", "inspect", "--session", session]),
        ):
            proxy = ReplyProxy(host, route)
            try:
                result = invoke(home, *args, "--store", store)
                assert result.returncode == 1, result
                expected = ERROR if route == "/v1/inspect-session" else {
                    "key": key, "error": {"status": 500, "type": ERROR["type"], "code": ERROR["code"]}}
                line = json.dumps(expected, separators=(",", ":")) + "\n"
                streams = ("", line) if route == "/v1/read-result" else (line, "")
                assert (result.stdout, result.stderr) == streams, result
                assert len(proxy.exchanges) == 1, (route, proxy.exchanges)
            finally:
                proxy.close()
        for status, diagnostic in (
                (500, ERROR),
                (507, {"version": host_process.WIRE_VERSION, "type": "observation_error", "code": "ReportScratchExhausted"})):
            body = json.dumps(diagnostic, separators=(",", ":"))
            response = (f"HTTP/1.1 {status} Rejected\r\nContent-Type: application/json\r\n"
                f"X-Rui-Wire-Version: {host_process.WIRE_VERSION}\r\nConnection: close\r\nContent-Length: {len(body)}\r\n\r\n{body}").encode()
            proxy = ReplyProxy(host, "/v1/inspect-session", lambda reply: response)
            try:
                result = invoke(home, "session", "inspect", "--store", store, "--session", session,
                    "--operation", "1", "--attempt", "1", "--failed-response", "body")
                assert (result.returncode, result.stdout, result.stderr) == (1, "", body + "\n"), result
                assert len(proxy.exchanges) == 1, proxy.exchanges
            finally:
                proxy.close()
        proxy = ReplyProxy(host, "/v1/observe-command")
        try:
            result = invoke(home, "request", "inspect", key)
            assert result.returncode == 1 and result.stderr == "", result
            assert json.loads(result.stdout) == {
                "key": key, "error": {"status": 500, "type": ERROR["type"], "code": ERROR["code"]}}, result
            assert len(proxy.exchanges) == 1, proxy.exchanges
        finally:
            proxy.close()
        fixture.stop_host(host)
        with sqlite3.connect(store / "rui.sqlite3") as database:
            assert database.execute("SELECT count(*) FROM command WHERE command_key=?", (key,)).fetchone() == (1,)
    finally:
        fixture.stop_host(host)
    print("canonical callers: committed-then-fatal retains original key/bytes, replay not resubmit; observation/read errors passed", flush=True)


def interactive_cases(state, binding=False, null_code=False):
    import human_cli_fixture as human
    import codex_fixture as codex
    binding = binding or null_code
    reason = "InvalidResponse" if null_code else "RequestBindingMismatch"
    rewrite = (lambda response: wrong_target(response, null_code=null_code)) if binding else None
    home = state / ("null-interactive" if null_code else "binding-interactive" if binding else "interactive")
    home.mkdir()
    store = home / "store"
    arguments = json.dumps({"cmd": "true", "operation": "run", "id": "0" * 32,
                            "description": "Check successful shell exit"}, separators=(",", ":"))
    tool = fixture.sse_tool_calls("canonical-tool", [("shell", "canonical-call", arguments)])
    release_tool = threading.Event()
    endpoint = fixture.SuccessEndpoint([(tool, release_tool) if binding else tool,
        fixture.sse_answer("canonical-answer", "canonical-reason", "canonical-message", "denied tool saved")[0],
        fixture.sse_answer("confirmed-answer", "confirmed-reason", "confirmed-message", "accepted work remains accepted")[0],
        fixture.sse_answer("first-answer", "first-reason", "first-message", "created work remains accepted")[0]])
    endpoint.start()
    host = fixture.start_host(store, f"http://127.0.0.1:{endpoint.server_port}/responses")
    try:
        configured = invoke(home, "session", "configure", "--store", store,
            "--connection", "codex", "--model", "gpt-6-sol")
        assert configured.returncode == 0, configured
        session = json.loads(configured.stdout)["answer"]["session"]
        codex.credentials(home / ".config/rui/codex.json")
        for route, line in (("/v1/configure", "panel Permissions"),
                ("/v1/message", "original terminal bytes"), ("/v1/control/permission-decision", ""),
                ("/v1/activity-page", "confirmed terminal bytes"), ("/v1/message", None)):
            if binding and route == "/v1/activity-page":
                continue
            master, slave = open_pty()
            original_terminal = termios.tcgetattr(slave)
            ready_read, ready_write = os.pipe()
            args = (["session", "resume", "--store", str(store), session] if line is not None
                else ["--store", str(store), "--connection", "codex", "--model", "gpt-6-luna"])
            proxy = None
            caller = None
            before_messages = {
                path.name: path.read_bytes()
                for path in (home / ".config/rui/requests").glob("*.json")
                if json.loads(path.read_bytes())["kind"] == "message"
            }
            try:
                if line is None or route == "/v1/control/permission-decision":
                    proxy = ReplyProxy(host, route, rewrite)
                caller = spawn([str(fixture.RUI), *args],
                    env={**os.environ, "HOME": str(home), "RUI_TEST_ACTION_READY_FD": str(ready_write)},
                    pass_fds=(ready_write,), stdin=slave, stdout=slave, stderr=subprocess.PIPE)
                if line is None:
                    requested = len(endpoint.requests)
                    human.overview_frame(master, human.overview_title)
                    human.open_new_chat(master)
                    assert proxy.exchanges == [] and proxy.mutations == [], "opening the composer sent a mutation"
                    assert len(endpoint.requests) == requested, "opening the composer sent work to the provider"
                    os.write(master, b"first terminal bytes\r")
                    if binding:
                        human.read_terminal(master, "ctrl+r retries", composer=True)
                        os.write(master, b"\x03")
                else:
                    if route == "/v1/control/permission-decision":
                        title = "● Check successful shell exit"
                        proposal = human.keyed_frame(master, b"",
                            lambda frame, x, y: human.CHOICE in frame and title in frame)
                        rows = [row.strip() for row in proposal.splitlines()]
                        assert rows.count(title) == 1 and "Tool: shell" in rows and "Arguments:" in rows, proposal
                        assert '"operation":"run"' in proposal and '"cmd":"true"' in proposal, proposal
                        proposal += human.action_ready(ready_read, master)
                        proposal += human.pick_deny(master)
                    else:
                        human.read_terminal(master)
                        if route == "/v1/activity-page":
                            proxy = ReplyProxy(host, "/v1/message", lambda response: response)
                        else:
                            proxy = ReplyProxy(host, route, rewrite)
                    if route == "/v1/configure":
                        human.chat_info_open(master)
                        human.panel_frame(master, lambda frame: "run without asking" in frame and "ask first" in frame,
                                          b"\x1b[B\r")
                        os.write(master, b"\x1b[B\r")
                    else:
                        os.write(master, (line + "\r").encode())
                output = ""
                if route == "/v1/activity-page":
                    fixture.wait_for(lambda: proxy.exchanges, "healthy Message reply")
                    accepted_request = proxy.exchanges[0][0]
                    accepted_key = json.loads(accepted_request)["key"]
                    deadline = time.monotonic() + 10
                    human.read_terminal(master, "accepted work remains accepted",
                        timeout=deadline - time.monotonic(), composer=True)
                    def settled_info():
                        status = human.chat_info_frame(master, timeout=deadline - time.monotonic())
                        assert "Original reserved request:" not in status, status
                        assert "Publication/admission may be incomplete" not in status, status
                        return status if "details" not in status else None
                    fixture.wait_for(settled_info, "frontend releases joined Admission", deadline=deadline)
                    message_records = {
                        path.name: path.read_bytes()
                        for path in (home / ".config/rui/requests").glob("*.json")
                        if json.loads(path.read_bytes())["kind"] == "message"
                    }
                    assert message_records == {**before_messages, f"{accepted_key}.json": accepted_request}
                    assert set(message_records) - set(before_messages) == {f"{accepted_key}.json"}
                    assert message_records[f"{accepted_key}.json"] == accepted_request
                    assert len(proxy.exchanges) == 1 and proxy.mutations == [("/v1/message", accepted_request)]
                    proxy.retarget(route)
                    relabeled = invoke(home, "session", "configure", "--store", store, "--session", session, "--label", "fatal read")
                    assert relabeled.returncode == 0, relabeled
                if binding and line is not None:
                    marker = reason if route == "/v1/configure" else "Decision not confirmed" if route == "/v1/control/permission-decision" else "Not confirmed"
                    deadline = time.monotonic() + 15
                    if route == "/v1/configure":
                        human.panel_frame(master, lambda frame: "not confirmed · /requests" in frame,
                                          timeout=deadline - time.monotonic())
                        output = human.panel_frame(master, lambda frame: marker in frame and "Copy last answer" not in frame,
                                                   b"\x1b", timeout=deadline - time.monotonic())
                    else:
                        output = human.read_terminal(master, marker, timeout=deadline - time.monotonic(),
                            composer=True)
                    assert "other/session" not in output and " Status · 000000" not in output and " Status · 111111" not in output and '"answer"' not in output, output
                    original = proxy.exchanges[0][0]
                    key = json.loads(original)["key"]
                    record = home / ".config/rui/requests" / f"{key}.json"
                    assert record.read_bytes() == original, "unconfirmed reply replaced captured authority"
                    if route == "/v1/configure":
                        expect_mutation_error(subprocess.CompletedProcess(caller.args, None,
                            stdout=output.replace("\r\n", "\n")), json.loads(original),
                            human=True, status=200, reason=reason, diagnostic=None)
                        assert len(proxy.exchanges) == 1, "unconfirmed Configure automatically retried"
                    else:
                        if route == "/v1/control/permission-decision":
                            if "denied tool saved" not in output:
                                output += human.read_terminal(master, "denied tool saved",
                                    timeout=deadline - time.monotonic(), composer=True)
                            else:
                                output += human.read_terminal(master, timeout=deadline - time.monotonic())
                        control = human.settled_frame(master)
                        assert "details" in control, control
                        os.write(master, human.footer_click(control, marker="details"))
                        diagnostic = human.read_terminal(master, f"Last submission error: {reason}", composer=True)
                        assert key in diagnostic and "ctrl+r retries this exact original" in diagnostic, diagnostic
                        human.return_to_live(master, lambda screen: "Last submission error" not in screen)
                        human.settled_frame(master, b"\r")
                        assert len(proxy.exchanges) == 1, "empty input retried unconfirmed intent"
                        proxy.retarget(proxy.rule().route, lambda response: response)
                        if route == "/v1/control/permission-decision":
                            os.write(master, b"\x12")
                            output += human.read_terminal(master, "Decision confirmed.")
                        else:
                            recovered = human.keyed_frame(master, b"\x12", lambda frame, x, y:
                                [re.sub(r" +[0-9]{2}:[0-9]{2}$", "", row.strip()) for row in human.conversation_text(frame).splitlines()].count(line) == 1
                                and "Not confirmed" not in frame
                                and "ctrl+r retries original" not in frame
                                and len(proxy.exchanges) == 2)
                            assert "Original confirmed." not in recovered and "Sending" not in recovered, recovered
                            output += recovered
                        assert len(proxy.exchanges) == 2 and proxy.exchanges[1][0] == original
                        assert record.read_bytes() == original, "recovery changed captured authority"
                        recovered = json.loads(proxy.exchanges[1][1].split(b"\r\n\r\n", 1)[1])["answer"]
                        assert recovered["status"] == "accepted" and recovered["replayed"] is True, recovered
                        assert record.read_bytes() == original
                        if route == "/v1/message":
                            release_tool.set()
                            output += human.await_screen(master, human.CHOICE)
                            output += human.action_ready(ready_read, master)
                    card = binding and route == "/v1/message"
                    os.write(master, b"\x04" if card else b"\x03")
                try:
                    transcript, errors = human.terminal_exit(caller, master, timeout=10)
                except AssertionError as error:
                    if isinstance(error.args[0], tuple) and error.args[0][0] == "terminal exit timeout":
                        raise subprocess.TimeoutExpired(caller.args, 10,
                            output=error.args[0][1], stderr=error.args[0][2]) from error
                    raise
                output += transcript.decode(errors="replace")
                if binding:
                    assert caller.returncode == 0, "explicit detachment failed"
                else:
                    assert caller.returncode != 0, "fatal mutation resumed the Session prompt"
                errors = errors.decode()
                if line is None:
                    started = json.loads(proxy.exchanges[0][0])["key"]
                    assert f"Use rui request recover {started} to retry the exact original" in errors, errors
                if route == "/v1/activity-page":
                    assert caller.returncode == 1, caller.returncode
                    assert errors == (
                        "\nrui: Read failed: HTTP 500; type: invocation_error; code: canonical_store_failure\n"
                        f"\nrui: Message accepted; do not resubmit it. Use rui request read-result {accepted_key} for the same Message's answer.\n"
                    ), errors
                elif not binding:
                    assert "[internal_unexpected]" in errors, errors
                elif route == "/v1/configure" and line is not None:
                    assert reason in output and reason not in errors, (output, errors)
                else:
                    assert "CanonicalStoreFailure" not in errors, errors
                if route == "/v1/activity-page":
                    assert "Original reserved request:" not in output and "Not confirmed" not in output, output
                    assert BOX_TOP_RIGHT not in output, "fatal Activity read resumed the composer"
                    assert proxy.mutations == [("/v1/message", accepted_request)], "fatal read retransmitted Message"
                    assert {
                        path.name: path.read_bytes()
                        for path in (home / ".config/rui/requests").glob("*.json")
                        if json.loads(path.read_bytes())["kind"] == "message"
                    } == message_records, "fatal observation captured replacement intent"
                    assert proxy.exchanges[0][0] == accepted_request
                assert "admitted:" not in output and "Configured." not in output, output
                assert "You: " not in output, output
                if not binding:
                    assert "Detached." not in output and "Your chats keep working while you are away." not in output, output
                actual = termios.tcgetattr(slave)
                assert os_semantics.user_termios(actual) == os_semantics.user_termios(original_terminal), "fatal invocation did not restore the terminal"
                request, reply = proxy.exchanges[0]
                decoded = json.loads(reply.split(b"\r\n\r\n", 1)[1])
                assert decoded["answer"]["status"] == "accepted"
                key = json.loads(request)["key"]
                record = home / ".config/rui/requests" / f"{key}.json"
                assert json.loads(record.read_bytes())["key"] == key
                if line is None:
                    saved = json.loads(request)
                    assert saved["kind"] == "message" and saved["session"] == "", saved
                    assert saved["text"] == {"state": "value", "value": "first terminal bytes"}, saved
                    assert proxy.mutations == [("/v1/message", request)], proxy.mutations
                    assert {
                        path.name: path.read_bytes()
                        for path in (home / ".config/rui/requests").glob("*.json")
                        if json.loads(path.read_bytes())["kind"] == "message"
                    } == {**before_messages, record.name: request}, "first-send failure replaced its only capture"
            finally:
                if sys.exc_info()[0] is not None:
                    preserve_failure_metadata(state / "pty-failure.json", lambda: {
                        "route": route, "bare_entry": line is None,
                        "error": sys.exc_info()[0].__name__,
                        "terminal": getattr(sys.exc_info()[1], "terminal_metadata", None),
                        "terminal_canonical": bool(termios.tcgetattr(slave)[3] & termios.ICANON),
                        "caller_returncode": caller.poll() if caller is not None else None,
                        "caller_stderr": caller.stderr.read().decode(errors="replace")
                            if caller is not None and caller.poll() is not None else None,
                        "ready_pending": bool(select.select([ready_read], [], [], 0)[0]),
                        "terminal_pending": bool(select.select([master], [], [], 0)[0]),
                        "exchanges": len(proxy.exchanges) if proxy is not None else 0,
                        "mutation_routes": [route for route, _ in proxy.mutations] if proxy is not None else [],
                    })
                if proxy is not None:
                    proxy.close()
                if caller is not None and caller.poll() is None:
                    caller.kill()
                    caller.wait(timeout=5)
                if caller is not None:
                    caller.stderr.close()
                close_pty(master)
                close_pty(slave)
                os.close(ready_read)
                os.close(ready_write)
    finally:
        release_tool.set()
        fixture.stop_host(host)
        endpoint.retire()
    print(f"{'null' if null_code else 'binding' if binding else 'canonical'} PTY: Configure/Message/Permission/first send fail before outcome interpretation, restore terminal and retain original capture", flush=True)


def permission_read_cases(state):
    import human_cli_fixture as human
    home = state / "permission-read"
    home.mkdir()
    store = home / "store"
    endpoint = fixture.SuccessEndpoint([fixture.sse_tool_calls("permission-read", [
        fixture.shell_open("permission-call", state)])])
    endpoint.start()
    host = None
    try:
        host = fixture.start_host(store, f"http://127.0.0.1:{endpoint.server_port}/responses")
        configured = invoke(home, "session", "configure", "--store", store,
            "--connection", "codex", "--model", "gpt-6-sol",
            "--permission-mode", "ask")
        assert configured.returncode == 0, configured
        session = json.loads(configured.stdout)["answer"]["session"]
        assert invoke(home, "session", "send", "--store", store, "--session", session,
            input="inspect exact permission").returncode == 0
        records = home / ".config/rui/requests"
        before = {path.name: path.read_bytes() for path in records.glob("*.json")}
        for status, body, expected in (
                (500, ERROR_BYTES, "CanonicalStoreFailure"),
                (503, b'{"version":"' + host_process.WIRE_VERSION.encode() + b'","type":"busy","code":"host_busy"}', "ActionReadFailed"),
                (500, ERROR_BYTES[:-1], "InvalidResponse"),
                (409, ERROR_BYTES, "InvalidResponse")):
            response = (f"HTTP/1.1 {status} Rejected\r\nContent-Type: application/json\r\n"
                f"X-Rui-Wire-Version: {host_process.WIRE_VERSION}\r\nConnection: close\r\nContent-Length: {len(body)}\r\n\r\n").encode() + body
            proxy = ReplyProxy(host, "/v1/read-action-arguments", lambda reply: response)
            master, slave = open_pty()
            original = termios.tcgetattr(slave)
            caller = None
            try:
                caller = spawn([str(fixture.RUI), "session", "resume", "--store", str(store), session],
                    env={**os.environ, "HOME": str(home)}, stdin=slave, stdout=slave, stderr=subprocess.PIPE)
                try:
                    output, errors = human.terminal_exit(caller, master, timeout=10)
                except AssertionError as error:
                    if isinstance(error.args[0], tuple) and error.args[0][0] == "terminal exit timeout":
                        raise AssertionError("failed permission read did not exit") from error
                    raise
                errors = errors.decode()
                assert caller.returncode == 1, (expected, errors)
                assert ("[internal_unexpected]" in errors) == (expected != "CanonicalStoreFailure"), errors
                if expected == "CanonicalStoreFailure":
                    assert "rui: Read failed: HTTP 500; type: invocation_error; code: canonical_store_failure\n" in errors, errors
                elif expected == "ActionReadFailed":
                    assert "rui: Read failed: HTTP 503; type: busy; code: host_busy\n" in errors, errors
                else:
                    assert "rui: Read failed:" not in errors and "type:" not in errors and "code:" not in errors, errors
                frames = []
                screen = ScreenCapture(COLUMNS, ROWS)
                screen.listener = lambda shown, x, y: frames.append(shown)
                screen.feed(output)
                assert not any("Allow once" in frame or '"operation":"open"' in frame for frame in frames), frames
                assert len(proxy.exchanges) == 1 and proxy.mutations == [], proxy.mutations
                assert {path.name: path.read_bytes() for path in records.glob("*.json")} == before
                actual = termios.tcgetattr(slave)
                assert os_semantics.user_termios(actual) == os_semantics.user_termios(original), "failed permission read did not restore terminal"
            finally:
                if sys.exc_info()[0] is not None:
                    preserve_failure_metadata(state / "pty-failure.json", lambda: {
                        "case": "permission_read", "response_status": status,
                        "error": sys.exc_info()[0].__name__,
                        "caller_returncode": caller.poll() if caller is not None else None,
                        "terminal_pending": bool(select.select([master], [], [], 0)[0]),
                        "exchanges": len(proxy.exchanges), "mutations": len(proxy.mutations),
                    })
                proxy.close()
                if caller is not None and caller.poll() is None:
                    caller.kill()
                    caller.wait(timeout=5)
                if caller is not None:
                    caller.stderr.close()
                close_pty(master)
                close_pty(slave)
        configured = invoke(home, "session", "configure", "--store", store,
            "--connection", "codex", "--model", "gpt-6-sol")
        assert configured.returncode == 0, configured
        fold_session = json.loads(configured.stdout)["answer"]["session"]
        with endpoint.lock:
            endpoint.responses.extend([
                fixture.sse_tool_calls("fold-setup", [fixture.shell_open("fold-open", state)]),
                lambda request: fixture.sse_tool_calls("fold-read", [fixture.shell_run("fold-read-call",
                    fixture.shell_id(request, "fold-open"), "printf saved-output", description="Read saved fold output")]),
                fixture.sse_answer("fold-answer", "fold-reason", "fold-message", "saved fold ready")[0],
            ])
        sent = invoke(home, "session", "send", "--store", store, "--session", fold_session,
            input="produce saved output")
        assert sent.returncode == 0, sent
        settled = invoke(home, "request", "wait", announced(sent))
        assert settled.returncode == 0, settled
        before = {path.name: path.read_bytes() for path in records.glob("*.json")}
        body = b'{"version":"' + host_process.WIRE_VERSION.encode() + b'","type":"busy","code":"host_busy"}'
        response = (b"HTTP/1.1 503 Rejected\r\nContent-Type: application/json\r\n"
            b"X-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\nConnection: close\r\nContent-Length: "
            + str(len(body)).encode() + b"\r\n\r\n" + body)
        head, page = request(host.rui_ready_fields["socket"], store,
            "/v1/activity-page", "activity_page", fold_session, end=None,
            position="0", ordinal=None, direction="forward", kinds=["tool_result"], limit="2")
        assert head.startswith(b"HTTP/1.1 200 "), (head, page)
        items = json.loads(page)["items"]
        assert len(items) == 2, items
        fold_content = {"session": fold_session,
            **{field: items[1][field] for field in ("position", "ordinal")}}
        armed = threading.Event()
        proxy = ReplyProxy(host, "/v1/activity-content", lambda reply: response if armed.is_set() else reply,
            match_record=fold_content)
        master, slave = open_pty()
        original = termios.tcgetattr(slave)
        caller = None
        try:
            caller = spawn([str(fixture.RUI), "session", "resume", "--store", str(store), fold_session],
                env={**os.environ, "HOME": str(home)}, stdin=slave, stdout=slave, stderr=subprocess.PIPE)
            human.read_terminal(master, "saved fold ready")
            before_fold = len(proxy.exchanges)
            armed.set()
            os.write(master, b"\x1b[Z\x1b[A\r")
            human.read_terminal(master, "Read saved fold output")
            rows = human.current_screen(master).splitlines()
            row, line = next((i, line) for i, line in enumerate(rows, 1) if "Read saved fold output" in line)
            column = line.index("Read saved fold output") + 1
            os.write(master, f"\x1b[<0;{column};{row}M\x1b[<0;{column};{row}m".encode())
            human.read_terminal(master, "host_busy", timeout=10)
            output = human.current_screen(master)
            from terminal_screen import footer_text
            notice = "! Tool output unavailable. HTTP 503; type: busy; code: host_busy"
            assert footer_text(output).endswith(notice), output
            assert output.count(notice) == 1, output
            assert caller.poll() is None, output
            os.write(master, b"\x03")
            _, errors = human.terminal_exit(caller, master, timeout=10)
            assert caller.returncode == 0 and b"rui: Read failed:" not in errors, errors
            assert len(proxy.exchanges) == before_fold + 1 and proxy.mutations == [], proxy.mutations
            assert {path.name: path.read_bytes() for path in records.glob("*.json")} == before
            actual = termios.tcgetattr(slave)
            assert os_semantics.user_termios(actual) == os_semantics.user_termios(original), "recoverable tool-output failure did not restore terminal"
        finally:
            proxy.close()
            if caller is not None and caller.poll() is None:
                caller.kill()
                caller.wait(timeout=5)
            if caller is not None:
                caller.stderr.close()
            close_pty(master)
            close_pty(slave)
    finally:
        if host is not None:
            fixture.stop_host(host)
        endpoint.retire()
    print("automatic permission read: canonical/ordinary/invalid failures retain classification, restore terminal and never consent or mutate", flush=True)


def store_read_cases(state):
    home = state / "store-read"
    home.mkdir(mode=0o700)
    store = home / "store"
    host = fixture.start_host(store, None)
    try:
        session = fixture.configure(home, store, "store-read-configure", None, "gpt-6-sol")
        fixture.message(home, store, "store-read-message", session, "queued work")
        before = invoke(home, "request", "read-result", "--store", store, "--key", "store-read-message")
        assert before.returncode == 5 and before.stdout == "", before
        assert json.loads(before.stderr.splitlines()[0])["error"]["code"] == "result_not_ready", before

        def search_indexed():
            page = fixture.command("session", "search", "queued", "--store", store, "--json")
            return page["status"] == "ready" and not page["catching_up"]

        fixture.wait_for(search_indexed, "queued message indexed for search")
        fixture.stop_host(host)
        with sqlite3.connect(store / "rui.sqlite3") as database:
            database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            page_size = database.execute("PRAGMA page_size").fetchone()[0]
            root = database.execute("SELECT rootpage FROM sqlite_schema WHERE name='sqlite_autoindex_command_1'").fetchone()[0]
        assert not (store / "rui.sqlite3-wal").exists()
        with open(store / "rui.sqlite3", "r+b") as file:
            file.seek((root - 1) * page_size)
            file.write(b"\xff")
        host = fixture.start_host(store, None)
        result = invoke(home, "request", "read-result", "--store", store, "--key", "store-read-message")
        assert result.returncode == 1 and result.stdout == "", result
        assert json.loads(result.stderr) == {"key": "store-read-message",
            "error": {"status": 500, "type": ERROR["type"], "code": ERROR["code"]}}, result
        fixture.wait_for(lambda: host.poll() is not None, "canonical read fault fences the Host")
        assert host.returncode == 1, host.returncode
        failure = host.stderr.read()
        assert b"dispatch fenced after result observation failure: ResultReadFailed" in failure, failure
    finally:
        fixture.stop_host(host)
    print("canonical Store read: step fault fences the Host instead of reporting result_not_found", flush=True)


def keyed_observation_cases(state, only="keyed"):
    home = state / only
    home.mkdir(mode=0o700)
    store = home / "store"
    endpoint = fixture.SuccessEndpoint([fixture.ResponseSpec(b"permanent failure", {}, 422)])
    endpoint.start()
    host = None
    try:
        host = fixture.start_host(store, f"http://127.0.0.1:{endpoint.server_port}/responses")
        kinds = ("configure", "message", "session_stop", "model_interruption", "permission_decision")
        commands = (["session", "configure", "--connection", "codex", "--model", "gpt-6-sol"],
            ["session", "send"], ["session", "stop"],
            ["session", "interrupt-model", "--turn", "733", "--operation", "911"], ["action", "allow", "--action", "721"])
        keys = {}
        session = None
        for kind, command in zip(kinds, commands):
            address = (["--store", store, "--session", session] if kind == "message" else ["--store", store] if kind == "configure"
                else ["--store", store, "--session", session])
            args = [*command, *address]
            args += [] if kind == "message" else ["--record", home / f"{kind}.json", "--key", kind]
            submitted = invoke(home, *args, input="submitted bytes" if kind == "message" else None)
            rejected = kind in ("model_interruption", "permission_decision")
            assert submitted.returncode == (3 if rejected else 0), submitted
            if kind == "configure":
                session = json.loads(submitted.stdout)["answer"]["session"]
            key = announced(submitted) if kind == "message" else kind
            assert json.loads(submitted.stdout)["context"]["key"] == key, submitted
            keys[kind] = key
            observed = json.loads(invoke(home, "request", "inspect", "--store", store, "--key", key).stdout)["observation"]
            assert observed["kind"] == kind and observed["target"] == session, observed
            assert observed["status"] == ("rejected" if kind in ("model_interruption", "permission_decision") else "accepted"), observed
            if kind == "message":
                fixture.wait_for(lambda: fixture.observe(store, key).get("result"), "accepted Message's terminal outcome")
        key = keys["message"]
        def rewrite(response, omitted=False):
            head, body = response.split(b"\r\n\r\n", 1)
            value = json.loads(body)
            observation = value["observation"]
            if omitted:
                assert observation["status"] == "accepted" and "binding" in observation and "result" in observation, observation
                del observation["binding"]
            else:
                observation["wire_only"] = "must-not-be-presented"
            encoded = json.dumps(value, indent=2, ensure_ascii=True).encode()
            return (head.split(b"\r\n", 1)[0] + b"\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\nContent-Length: "
                + str(len(encoded)).encode() + b"\r\n\r\n" + encoded)
        for omitted in (False, True):
            if only == "keyed-bindings" and not omitted or only == "keyed-output" and omitted:
                continue
            proxy = ReplyProxy(host, "/v1/observe-command", lambda response: rewrite(response, omitted))
            try:
                for args in (["request", "inspect", "--store", store, "--key", key], ["request", "inspect", key]):
                    result = invoke(home, *args)
                    if omitted:
                        assert result.returncode == 1 and "[internal_unexpected]" in result.stderr, ("omitted Message binding was confirmed", result)
                        assert not result.stdout, result
                    else:
                        assert result.returncode == 0 and "must-not-be-presented" not in result.stdout, ("unknown DOM leaked", result)
                        rendered = json.loads(result.stdout)["observation"]
                        assert rendered["status"] == "accepted" and rendered["result"]["status"] == "failed", ("accepted request confused with failed work", rendered)
                        assert all(field in rendered for field in ("input", "queue", "binding")), rendered
            finally:
                proxy.close()
        failed = invoke(home, "request", "read-result", key)
        assert content_failure(failed) == {
            "key": key, "error": {"status": 409, "type": "result_unavailable", "code": "result_failed"}}, failed
        unavailable = invoke(home, "request", "read-result", "--store", store, "--key", "never-submitted")
        assert content_failure(unavailable) == {
            "key": "never-submitted", "error": {"status": 409, "type": "result_unavailable", "code": "result_not_found"}}, unavailable
    finally:
        if host is not None:
            fixture.stop_host(host)
        endpoint.retire()
    print(f"{only}: five actual operation observations, accepted request vs failed work; typed keyed/handle inspection, handle read-result and diagnostics passed", flush=True)


def proxy_swap_cases(state):
    import stat
    from types import SimpleNamespace
    from unittest import mock
    path = state / "proxy-swap.sock"
    host = os_semantics.UnixStreamServer(str(path), socketserver.BaseRequestHandler)
    live = {os.stat(path).st_ino}
    missing = []
    def probe(step):
        try:
            entry = os.stat(path)
        except FileNotFoundError:
            missing.append(step)
            return
        if not stat.S_ISSOCK(entry.st_mode) or entry.st_ino not in live:
            missing.append(step)
    def probed(name, real):
        def call(*args, **kwargs):
            result = real(*args, **kwargs)
            probe(name)
            return result
        return call
    activate, close_listener = ReplyProxy.server_activate, ReplyProxy.server_close
    def server_activate(self):
        activate(self)
        self.listener_inode = os.stat(self.server_address).st_ino
        live.add(self.listener_inode)
    def server_close(self):
        live.discard(getattr(self, "listener_inode", None))
        close_listener(self)
        probe("server_close")
    try:
        with mock.patch.object(ReplyProxy, "server_activate", server_activate), \
                mock.patch.object(ReplyProxy, "server_close", server_close), \
                mock.patch("os.rename", probed("rename", os.rename)), mock.patch("os.link", probed("link", os.link)), \
                mock.patch("os.unlink", probed("unlink", os.unlink)), mock.patch("os.chmod", probed("chmod", os.chmod)):
            proxy = ReplyProxy(SimpleNamespace(rui_ready_fields={"socket": str(path)}), "/v1/none")
            probe("installed")
            try:
                with os_semantics.unix_stream() as client:
                    client.connect(str(proxy.backend))
            finally:
                proxy.close()
            probe("restored")
        assert not missing, ("public socket path named no listener", missing)
        assert os.stat(path).st_ino in live and not proxy.backend.exists(), "the Host socket was not restored alone"
        host_inode = os.stat(path).st_ino
        before = sorted(path.parent.iterdir())
        refused = OSError(errno.ENAMETOOLONG, "injected bind failure")
        with mock.patch.object(socketserver.UnixStreamServer, "server_bind", side_effect=refused):
            try:
                ReplyProxy(SimpleNamespace(rui_ready_fields={"socket": str(path)}), "/v1/none")
            except OSError as error:
                assert error is refused, error
            else:
                raise AssertionError("an unbindable proxy installed")
        assert os.stat(path).st_ino == host_inode, "a failed proxy moved the Host socket"
        assert sorted(path.parent.iterdir()) == before, "a failed proxy left its names"
    finally:
        host.server_close()
        path.unlink(missing_ok=True)
    print("reply proxy swap: install and restore always leave a listener at the Host path", flush=True)
    proxy_disarm_cases(state)


def proxy_disarm_cases(state):
    from types import SimpleNamespace
    path = state / "disarm.sock"

    class Backend(socketserver.ThreadingMixIn, os_semantics.UnixStreamServer):
        daemon_threads = True

    class Answer(socketserver.BaseRequestHandler):
        def handle(self):
            data = b""
            while b"\r\n\r\n" not in data:
                part = self.request.recv(4096)
                if not part:
                    return
                data += part
            head, body = data.split(b"\r\n\r\n", 1)
            if b"Upgrade:" in head:
                self.request.sendall(b"HTTP/1.1 101 Switching Protocols\r\n\r\n" + body)
                while part := self.request.recv(4096):
                    self.request.sendall(part)
                return
            length = int(re.search(rb"Content-Length: (\d+)", head)[1])
            while len(body) < length:
                body += self.request.recv(length - len(body))
            self.request.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")

    def post(client, route):
        client.connect(str(path))
        client.sendall(f"POST {route} HTTP/1.1\r\nContent-Length: 2\r\n\r\n{{}}".encode())

    def answer(client):
        client.settimeout(15)
        reply = b""
        while part := client.recv(4096):
            reply += part
        return reply

    def echo(line, text):
        line.sendall(text)
        received = b""
        while len(received) < len(text):
            part = line.recv(4096)
            assert part, ("upgraded line was cut", received)
            received += part
        assert received == text, received

    backend = Backend(str(path), Answer)
    backend_thread = threading.Thread(target=backend.serve_forever)
    backend_thread.start()
    host_inode = os.stat(path).st_ino
    entered, release, accept_waiting, accept_release = (threading.Event() for _ in range(4))
    gate_calls = []

    def gate(record):
        gate_calls.append(record)
        entered.set()
        return release.wait(15)

    proxy = ReplyProxy(SimpleNamespace(rui_ready_fields={"socket": str(path)}))
    try:
        hold_accept = False
        accept = proxy.get_request

        def held_accept():
            if hold_accept:
                accept_waiting.set()
                assert accept_release.wait(15), "accept was never released"
            return accept()

        proxy.get_request = held_accept
        selected = proxy.arm("/v1/held", lambda response: response, before_forward=gate)
        with os_semantics.unix_stream() as line, os_semantics.unix_stream() as inflight, \
                os_semantics.unix_stream() as queued:
            line.settimeout(15)
            line.connect(str(path))
            line.sendall(b"GET /v1/events HTTP/1.1\r\nUpgrade: rui\r\nContent-Length: 0\r\n\r\n")
            status = b""
            while b"\r\n\r\n" not in status:
                part = line.recv(4096)
                assert part, status
                status += part
            assert status.startswith(b"HTTP/1.1 101 "), status
            echo(line, b"first")
            post(inflight, "/v1/held")
            assert entered.wait(15), "selected request never reached its gate"
            hold_accept = True
            post(queued, "/v1/held")
            assert accept_waiting.wait(15), "queued request never reached accept"
            proxy.disarm()
            release.set()
            assert answer(inflight).endswith(b"\r\n\r\nok"), "an in-flight request lost the rule it acquired"
            accept_release.set()
            assert answer(queued).endswith(b"\r\n\r\nok"), "a request queued across disarm was lost"
            assert len(gate_calls) == 1 and len(selected.exchanges) == 1, (gate_calls, selected.exchanges)
            assert proxy.exchanges == [] and proxy.rule().route is None, "disarm left a rule selecting requests"
            echo(line, b"second")
    finally:
        release.set()
        accept_release.set()
        proxy.close()
        restored = os.stat(path).st_ino
        backend.shutdown()
        backend.server_close()
        backend_thread.join(timeout=5)
        path.unlink(missing_ok=True)
    assert restored == host_inode and not proxy.backend.exists(), "closing the proxy did not restore the Host socket"
    assert not proxy.thread.is_alive() and not backend_thread.is_alive(), "a proxy worker did not join"
    print("reply proxy disarm: a gate ends without cutting a live line or dropping a queued request", flush=True)


def main(selected="all"):
    state = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-canonical-failure."))
    completed = False
    try:
        assert selected in ("all", "proxy-swap", "producers", "committed", "interactive", "permission-read", "bindings", "binding-interactive", "null-interactive", "keyed", "keyed-bindings", "keyed-output", "store-read"), selected
        if selected in ("keyed-bindings", "keyed-output"):
            keyed_observation_cases(state, selected)
        for name, case in (("proxy-swap", proxy_swap_cases), ("producers", producer_cases), ("committed", committed_cases), ("store-read", store_read_cases), ("interactive", interactive_cases), ("permission-read", permission_read_cases), ("bindings", binding_cases), ("binding-interactive", lambda path: interactive_cases(path, binding=True)), ("null-interactive", lambda path: interactive_cases(path, null_code=True)), ("keyed", keyed_observation_cases)):
            if selected in ("all", name):
                case(state)
        completed = True
    finally:
        if completed:
            shutil.rmtree(state)
        else:
            retain_failure_state("canonical failure state", state)
