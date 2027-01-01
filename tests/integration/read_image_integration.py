#!/usr/bin/env python3
import base64
import http.server
import json
import os
import re
import shutil
import sys
import tempfile
import threading
import time

import host_process
from host_process import canonical_fixture_root, dispose_all, retain_failure_state
import human_cli_fixture as human
import model_fixture as fixture
from product_defaults import chat_model, text_only_model
from terminal_process import terminal_process
import os_semantics
from bash_fixture import action_for, allow, rows


CASES = (
    "ask-missing", "deny-missing", "deny-fifo", "stop-pending", "background-pending",
    "relative", "missing", "directory", "fifo", "text", "gif", "empty", "truncated-png",
    "truncated-jpeg", "oversized", "mcp-mixed", "unsupported-retained",
)
PNG = fixture.ROOT / "src/codecs/fixtures/image-input/pixel.png"


def prove_case(root, name):
    state = root / name
    state.mkdir(mode=0o700)
    workspace = state / "workspace"
    workspace.mkdir()
    source = workspace / "input.bin"
    if name == "relative":
        source.write_bytes(PNG.read_bytes())
    elif name in ("fifo", "deny-fifo"):
        os.mkfifo(source)
    elif name == "directory":
        source.mkdir()
    elif name in ("text", "gif", "empty", "truncated-png", "truncated-jpeg"):
        source.write_bytes({
            "text": b"This file is not an image.\n",
            "gif": b"GIF89a\x01\x00\x01\x00\x00\x00\x00;",
            "empty": b"",
            "truncated-png": PNG.read_bytes()[:20],
            "truncated-jpeg": b"\xff\xd8\xff\xe0\x00\x10JFIF\x00",
        }[name])
    elif name == "oversized":
        with source.open("wb") as output:
            output.write(PNG.read_bytes())
            limits = (fixture.ROOT / "src/input_media.zig").read_text()
            cap = re.search(r"max_bytes: u64 = ([0-9_]+)", limits)
            assert cap is not None, "input_media.Limits.max_bytes moved"
            output.truncate(int(cap[1].replace("_", "")) + 1)
    arguments = json.dumps({"path": source.name if name == "relative" else str(source)})
    call_id = name + "-call"
    responses = [
        fixture.sse_tool_calls(name, [("read_image", call_id, arguments)]),
        fixture.sse_answer(name + "-answer", "reasoning", "message", "continued")[0],
    ]
    delivery_release = threading.Event()
    if name == "background-pending":
        delivery_response = fixture.sse_answer("delivery-answer", "delivery-reasoning", "delivery-message", "delivered")[0]
        responses.append((delivery_response, delivery_release))
    endpoint = fixture.SuccessEndpoint(responses)
    endpoints = [endpoint]
    processes = []
    endpoint.start()
    try:
        store = state / "store"
        pending = name.startswith(("ask-", "deny-")) or name.endswith("-pending")
        ask = pending or name == "relative"
        tracer = os_semantics.file_access_tracer() if ask else None
        trace = state / "file-access.trace"
        url = f"http://127.0.0.1:{endpoint.server_port}/responses"
        if tracer:
            processes.append(host_process.start_ready_process(
                [tracer, "--kill-on-exit", "-f", "-o", trace, "-s", "4096", "-e", "trace=%file",
                 *fixture.host_arguments(store, url, call_ceiling=2)],
                required_fields=host_process.READY_TRANSPORT,
            )[0])
        else:
            processes.append(fixture.start_host(store, url, call_ceiling=2))
            if ask:
                print(name + ": syscall witness unavailable (Linux strace required)")

        def assert_no_file_access():
            if tracer:
                captured = trace.read_text()
                assert '"' + source.name + '"' not in captured and str(source) not in captured, captured

        configured = fixture.command(
            "session", "configure", "--store", store, "--workspace", workspace,
            "--record", state / "configure.json", "--key", "configure",
            "--connection", "codex", "--model", "gpt-6-sol", "--tools", "read_image",
            "--permission-mode", "ask" if ask else "bypass",
        )
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["context"]["session"]
        deadline = time.monotonic() + 20

        def command(*args):
            return fixture.command(*args, timeout=min(15, max(.001, deadline - time.monotonic())))

        def read(action):
            return command("action", "read", "--store", store, "--session", session, "--action", action)

        def wait(check, description):
            return fixture.wait_for(check, name + ": " + description, deadline=deadline)

        fixture.message(state, store, "message", session, "Read the image")
        if name == "relative":
            def rejected():
                observed = fixture.observe(store, "message", deadline=deadline)
                assert observed["state"] != "waiting_for_permission", observed
                return observed["state"] == "completed"

            wait(rejected, "relative path rejection before permission")
            report = command("session", "inspect", "--store", store, "--session", session, "--profile", "full")
            call, = report["full"]["tool_calls"]
            assert call["rejection"] == "invalid_arguments" and not report["full"]["actions"], report
            output, = [item for item in json.loads(endpoint.requests[1])["input"] if item.get("type") == "function_call_output"]
            assert output["call_id"] == call_id and "absolute Host-local path" in output["output"], output
            assert_no_file_access()
            print("read_image rejected a relative path before permission")
            return
        action = None
        expected = "failed"
        if pending:
            proposal = wait(lambda: action_for(store, session), "exact permission request")
            assert proposal["tool"] == "read_image" and proposal["authorization"] == "pending", proposal
            action = proposal["action"]
            current = read(action)
            assert current["state"] == "waiting_approval" and current["final"] is None, current
            assert fixture.observe(store, "message", deadline=deadline)["state"] == "waiting_for_permission"
            assert len(endpoint.requests) == 1, endpoint.requests
            assert_no_file_access()
            assert fixture.read_action(store, session, action, "arguments") == arguments.encode()
            if name == "ask-missing":
                assert not source.exists()
                source.write_bytes(PNG.read_bytes())
                allow(state, store, "allow", session, action)
                expected = "succeeded"
            elif name.startswith("deny-"):
                denied = command("action", "deny", "--store", store, "--session", session,
                                 "--action", action, "--key", "deny", "--record", state / "deny.json")
                assert denied["answer"]["status"] == "accepted", denied
                expected = "denied"
            elif name == "stop-pending":
                stopped = command("session", "stop", "--store", store, "--session", session,
                                  "--key", "stop", "--record", state / "stop.json")
                assert stopped["answer"]["status"] == "accepted", stopped
                expected = "cancelled"
            else:
                promoted = command("action", "background", "--store", store, "--session", session,
                                   "--action", action, "--key", "background", "--record", state / "background.json")
                assert promoted["answer"]["status"] == "accepted", promoted
                wait(lambda: fixture.completed_observation(store, "message", deadline=deadline), "background receipt continuation")
                assert read(action)["state"] == "waiting_approval", read(action)
                assert not source.exists()
                assert_no_file_access()
                source.write_bytes(PNG.read_bytes())
                allow(state, store, "allow", session, action)
                expected = "succeeded"

        if name == "stop-pending":
            wait(lambda: (value if (value := fixture.observe(store, "message", deadline=deadline))["state"] == "cancelled" else None), "stopped Message")
        else:
            wait(lambda: fixture.completed_observation(store, "message", deadline=deadline), "model continuation after tool outcome")
            assert fixture.read_result(store, "message", deadline=deadline) == b"continued"
        report = command("session", "inspect", "--store", store, "--session", session, "--profile", "full")
        actions = report["full"]["actions"]
        assert len(actions) == 1, report
        action = actions[0]["action"] if action is None else action
        final = wait(lambda: (value if (value := read(action))["state"] == "resolved" else None), "saved explicit Resolution")
        assert final["final"]["code"] == expected, final
        assert int(final["final"]["content"]["bytes"]) > 0, final
        if expected in ("denied", "cancelled"):
            assert_no_file_access()
        elif tracer:
            assert source.name in trace.read_text(), "tracer did not observe the authorized read"
        assert fixture.read_action(store, session, action, "arguments") == arguments.encode()
        if name != "stop-pending":
            continuation = json.loads(endpoint.requests[1])
            outputs = [item for item in continuation["input"] if item.get("type") == "function_call_output"]
            assert len(outputs) == 1 and outputs[0]["call_id"] == call_id, outputs
            output = outputs[0]["output"]
            if name == "ask-missing":
                images = [part for part in output if part.get("type") == "input_image"]
                assert len(images) == 1, output
                assert base64.b64decode(images[0]["image_url"].split(",", 1)[1], validate=True) == PNG.read_bytes()
            elif name == "background-pending":
                assert json.loads(output) == {"action": action, "execution": "background", "accepted": True, "note": fixture.BACKGROUND_RECEIPT_NOTE}, output
                wait(lambda: len(endpoint.requests) == 3, "final background delivery")
                delivered = json.loads(endpoint.requests[2])
                assert "data:image/png;base64," in json.dumps(delivered), delivered
                def delivery_completed():
                    outcome = command("session", "inspect", "--store", store, "--session", session)["work"]["latest_outcome"]
                    return (outcome or {}).get("code") == "completed"

                assert command("session", "inspect", "--store", store, "--session", session)["work"]["latest_outcome"] is None
                assert not delivery_completed()
                delivery_release.set()
                wait(delivery_completed, "background delivery completion")
            else:
                assert isinstance(output, str) and output.strip(), outputs
                assert "data:image/" not in output, outputs
        host_process.wait_for_execution_release(
            lambda remaining: fixture.command("session", "inspect", "--store", store, "--session", session,
                                              timeout=remaining)["execution"], deadline)
        if name == "ask-missing":
            home = state / "home"
            home.mkdir()
            with terminal_process([str(fixture.RUI), "session", "resume", "--store", str(store), "--", session],
                                  env={**os.environ, "HOME": str(home)}) as (entered, master):
                human.read_terminal(master, "continued", composer=True)
                os.write(master, b"\x1b[Z\x1b[A\r")
                screen = human.read_terminal(master, "[image 1: PNG 1x1, 70 B]")
                assert "continued" in screen, screen
                human.terminal_step(master, "\x03", "Your chats keep working while you are away.")
                assert entered.wait(timeout=5) == 0
            print("read_image ask-missing: Session resumed in the TUI with its image placeholder")
        if expected == "succeeded":
            fixture.stop_host(processes.pop())
            saved = rows(store, "SELECT resolution_code,acceptance_position FROM action_operation WHERE session_ref=? AND action_id=?", (session, int(action)))
            assert len(saved) == 1 and saved[0][0] == expected and saved[0][1] > 0, saved
        print("read_image " + name + ": " + expected)
    finally:
        fixture.dispose_dispatch(processes, endpoints, [delivery_release.set])


def prove_mcp_mixed(root):
    state = root / "mcp-mixed"
    state.mkdir(mode=0o700)
    workspace = state / "workspace"
    workspace.mkdir()
    image = PNG.read_bytes()
    before, after = "Before the image: α", "After the image: Ω"
    call_id = "mcp-mixed-original-call"

    class MCPHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.requests.append(request)
            reply = {"jsonrpc": "2.0", "id": request["id"]}
            if request["method"] == "tools/list":
                reply["result"] = {"tools": [{"name": "mixed_image", "inputSchema": {"type": "object"}}]}
            elif request["method"] == "tools/call":
                reply["result"] = {"content": [
                    {"type": "text", "text": before},
                    {"type": "image", "mimeType": "image/png", "data": base64.b64encode(image).decode()},
                    {"type": "text", "text": after},
                ]}
            elif request["method"] == "subscriptions/listen":
                reply["error"] = {"code": -32601, "message": "Method not found"}
            else:
                raise AssertionError(request)
            body = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    mcp = host_process.TestHTTPServer(("127.0.0.1", 0), MCPHandler)
    mcp.requests = []
    endpoint = fixture.SuccessEndpoint([
        fixture.sse_tool_calls("mixed", [("mixed_image", call_id, "{}")]),
        fixture.sse_answer("mixed-answer", "reasoning", "message", "continued")[0],
    ])
    endpoints = [endpoint, mcp]
    processes = []
    mcp.start()
    endpoint.start()
    try:
        store = state / "store"
        token = state / "token"
        token.write_text("t")
        token.chmod(0o600)
        processes.append(fixture.start_host(
            store, f"http://127.0.0.1:{endpoint.server_port}/responses",
            "--set", f"tools.mcp.images.url=http://127.0.0.1:{mcp.server_port}/mcp",
            "--set", f"tools.mcp.images.bearerToken=file:{token}",
        ))
        configured = fixture.command(
            "session", "configure", "--store", store, "--workspace", workspace,
            "--record", state / "configure.json", "--key", "configure",
            "--connection", "codex", "--model", "gpt-6-sol", "--tools", "mixed_image",
            "--permission-mode", "bypass",
        )
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["context"]["session"]
        deadline = time.monotonic() + 20
        fixture.message(state, store, "message", session, "Call the image tool")
        fixture.wait_for(lambda: fixture.completed_observation(store, "message", deadline=deadline),
                         "MCP mixed result continuation", deadline=deadline)
        assert fixture.read_result(store, "message", deadline=deadline) == b"continued"
        calls = [request for request in mcp.requests if request["method"] == "tools/call"]
        assert len(calls) == 1 and calls[0]["params"]["name"] == "mixed_image", calls
        assert len(endpoint.requests) == 2, endpoint.requests
        continuation = json.loads(endpoint.requests[1])
        outputs = [item for item in continuation["input"] if item.get("type") == "function_call_output"]
        assert len(outputs) == 1 and outputs[0]["call_id"] == call_id, outputs
        parts = outputs[0]["output"]
        assert isinstance(parts, list) and len(parts) == 3, parts
        assert parts[0] == {"type": "input_text", "text": before}, parts
        assert parts[1]["type"] == "input_image", parts
        url = parts[1]["image_url"]
        assert url.startswith("data:image/png;base64,"), parts
        assert base64.b64decode(url.split(",", 1)[1], validate=True) == image, parts
        assert parts[2] == {"type": "input_text", "text": after}, parts
        print("MCP mixed text and PNG: provider continuation preserved order and bytes")
    finally:
        fixture.dispose_dispatch(processes, endpoints, [])


def prove_unsupported_retained(root):
    state = root / "unsupported-retained"
    state.mkdir(mode=0o700)
    workspace = state / "workspace"
    workspace.mkdir()
    image = workspace / "image.png"
    image.write_bytes(PNG.read_bytes())
    endpoint = fixture.SuccessEndpoint([
        fixture.sse_tool_calls("image", [("read_image", "image-call", json.dumps({"path": str(image)}))]),
        fixture.sse_answer("image-answer", "reasoning", "message", "received")[0],
        fixture.sse_answer("recalled-answer", "reasoning-2", "message-2", "recalled")[0],
    ])
    endpoint.start()
    processes = []
    try:
        store = state / "store"
        processes.append(fixture.start_azure_image_host(store, endpoint))
        configured = fixture.command(
            "session", "configure", "--store", store, "--workspace", workspace,
            "--record", state / "configure.json", "--key", "configure",
            "--connection", "images", "--model", chat_model(catalog_provider="azure", image=True, effortless=True),
            "--tools", "read_image", "--permission-mode", "bypass",
        )
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["context"]["session"]
        fixture.message(state, store, "initial", session, "Read the image")
        initial, answer, _ = fixture.wait_for_result_release(store, "initial", session, time.monotonic() + 20)
        assert initial["state"] == "completed" and answer == b"received", initial
        assert len(endpoint.requests) == 2, endpoint.requests
        continuation = json.loads(endpoint.requests[1])
        outputs = [item for item in continuation["input"] if item.get("type") == "function_call_output"]
        assert len(outputs) == 1 and outputs[0]["call_id"] == "image-call", outputs
        parts = outputs[0]["output"]
        images = [part for part in parts if part.get("type") == "input_image"]
        assert len(images) == 1, parts
        assert base64.b64decode(images[0]["image_url"].split(",", 1)[1], validate=True) == PNG.read_bytes()
        fixture.stop_host(processes.pop())
        query = "SELECT action_id,attempt_ordinal,resolution_code FROM action_operation WHERE session_ref=?"
        before = rows(store, query, (session,))
        assert len(before) == 1 and before[0][2] == "succeeded", before
        processes.append(fixture.start_azure_image_host(store, endpoint))
        image.unlink()
        switched = fixture.command(
            "session", "configure", "--store", store, "--session", session,
            "--record", state / "switch.json", "--key", "switch", "--model", text_only_model(catalog_provider="azure"),
            "--compaction-trigger", "default",
        )
        assert switched["answer"]["status"] == "accepted", switched
        fixture.message(state, store, "after-switch", session, "Recall the image")
        result, answer, _ = fixture.wait_for_result_release(store, "after-switch", session, time.monotonic() + 20)
        assert result["state"] == "completed" and answer == b"recalled", result
        assert len(endpoint.requests) == 3, endpoint.requests
        recalled = json.loads(endpoint.requests[2])
        outputs = [item for item in recalled["input"] if item.get("type") == "function_call_output"]
        assert len(outputs) == 1 and outputs[0]["call_id"] == "image-call", outputs
        note = {"type": "input_text", "text": "[Image omitted: this model does not accept images.]"}
        assert outputs[0]["output"] == [note if part["type"] == "input_image" else part for part in parts], outputs
        assert b"input_image" not in endpoint.requests[2]
        fixture.stop_host(processes.pop())
        after = rows(store, query, (session,))
        assert after == before, (before, after)
        print("retained image on unsupported model: sent as a text note")
    finally:
        fixture.dispose_dispatch(processes, [endpoint], [])


def main():
    names = sys.argv[2:] or CASES
    assert all(name in CASES for name in names), names
    state = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-read-image."))
    completed = False
    try:
        for name in names:
            if name == "mcp-mixed":
                prove_mcp_mixed(state)
            elif name == "unsupported-retained":
                prove_unsupported_retained(state)
            else:
                prove_case(state, name)
        completed = True
    finally:
        dispose_all(lambda: shutil.rmtree(state) if completed else retain_failure_state("read_image integration failure state", state))


if __name__ == "__main__":
    host_process.enter()
    main()
