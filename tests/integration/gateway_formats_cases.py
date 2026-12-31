import base64
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import threading
import time

from codex_h2_cases import gateway_tls
import h2_fixture
from host_process import dispose_all, retain_failure_state, start_ready_process
from human_cli_fixture import composer_ready, draining, settled_frame, terminal_capture
import model_fixture as fixture
from terminal_process import terminal_process
from terminal_screen import ESCAPE


def multi_format_gateway_run():
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-gateway.")).resolve()
    store = root / "store"
    key = "sk-synthetic-gateway-key"

    def reply(request, stream):
        model = request["model"]
        if model == "claude-alt" and "input" in request:
            return "404", b'{"error":{"message":"Unknown path"}}'
        if model == "plain":
            return fixture.sse_answer(f"response-{stream}", f"reason-{stream}", f"message-{stream}",
                                      "Responses answer", served_model=model)[0]
        return fixture.encode_sse([
            {"type": "message_start", "message": {"id": f"msg_{stream}", "model": model,
                                                  "usage": {"input_tokens": 2, "output_tokens": 1}}},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Messages answer"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}},
            {"type": "message_stop"},
        ], done=False)

    endpoint = h2_fixture.Endpoint(gateway_tls(root), 1, script=reply)
    endpoint.models = b'{"data":[{"id":"plain"},{"id":"claude-alt"}]}'
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    gateway = {"name": "gateway", "label": "Gateway", "base_url": f"https://localhost:{endpoint.server_address[1]}/v1",
               "credential": {"kind": "key", "source": {"kind": "env", "name": "GATEWAY_KEY"}, "placement": "bearer"},
               "headers": [], "refusals": [], "models": {"list": "openai"},
               "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": False},
                           {"family": "messages", "dialect": "anthropic-messages/1", "web_search": False}],
               "assign": [{"models": ["claude-*"], "family": "messages"}]}

    def discover():
        env = {**os.environ, "HOME": str(root), "GATEWAY_KEY": key, "VISUAL": "touch editor-visited && true"}
        single = dict(gateway, formats=gateway["formats"][:1], assign=[])
        for field, value in (("connections", json.dumps([single])), ("network.caFile", root / "cert.pem"),
                             ("models.catalogUrl", "http://127.0.0.1:1/api.json")):
            subprocess.run([fixture.RUI, "host", "set", "--store", store, field, value],
                           env=env, check=True, timeout=15, stdout=subprocess.DEVNULL)
        subprocess.run([fixture.RUI, "host", "start", "--store", store], check=True, timeout=30, env=env)
        try:
            session = configure("settings", "plain")
            with terminal_process([fixture.RUI, "session", "resume", "--store", store, "--", session],
                                  env=env, cwd=root, columns=46, rows=30) as (_, master):
                capture = terminal_capture(master)

                def show(marker, keys):
                    screen = settled_frame(master, keys, timeout=30)
                    assert marker in screen, (marker, screen)
                    return screen

                def click(label):
                    for y, row in enumerate(capture.settled_frame.splitlines()):
                        if label in row:
                            x = row.index(label)
                            return capture.mouse("press", x, y) + capture.mouse("release", x, y)
                    raise AssertionError((label, capture.settled_frame))

                fixture.wait_for(draining(master, lambda: capture.alternate), "Rui entered the alternate screen")
                initial = settled_frame(master)
                assert composer_ready(initial, capture.screen.cursor.x, capture.screen.cursor.y), initial
                show("Settings", b"\x1b[D")
                show("Notifications", b"\x1b[F\r")
                show("Gateway", b"\x1b[B" * 7 + b"\r")
                show("Test connection", click("Gateway"))
                show("Settings file", click("Edit settings file"))
                show("Copied", click("Copy command"))
                sequence = capture.clipboard[-1]
                command = base64.b64decode(sequence.split(";", 2)[2][:-2]).decode()
                assert command == f"rui host settings --edit --store {store}", command
                returned = show("Open file", click("Open file"))
                assert "Copied" not in returned and "Settings file" in returned, returned
                assert (root / "editor-visited").exists()
                show("Test connection", ESCAPE)
                found = show("claude-*", click("Test connection"))
                assert "By model" in found and "Other models" in found and found.count("Accepted") == 2, found
                paths = [h[b":path"] for h in endpoint.request_headers if h[b":method"] == b"POST"]
                assert paths == [b"/v1/responses", b"/v1/responses", b"/v1/messages"], paths
                show("Remove rule", click("Anthropic Messages"))
                show("Use *", b"\x1b[A\r\x15*")
                failed = show("Find formats", click("Test connection"))
                assert "HTTP 404" in failed and "Anthropic Messages" not in failed, failed
                assert [h[b":path"] for h in endpoint.request_headers if h[b":method"] == b"POST"] == paths + [b"/v1/responses"] * 2
                found = show("Anthropic Messages", click("Find formats"))
                assert "claude-alt" in found and found.count("Accepted") == 2, found
                show("Changes saved.", click("Save changes"))
                saved = fixture.command("host", "settings", "--store", store)["connections"]
                gateway["assign"] = [{"models": ["claude-alt"], "family": "messages"},
                                     {"models": ["*"], "family": "responses"}]
                assert saved == [gateway], saved
        finally:
            subprocess.run([fixture.RUI, "host", "pause", "--store", store], check=True, timeout=30, env=env)

    def start(*, saved=False):
        if not saved:
            subprocess.run([fixture.RUI, "host", "set", "--store", store, "connections", json.dumps([gateway])],
                           check=True, timeout=15, stdout=subprocess.DEVNULL)
            subprocess.run([fixture.RUI, "host", "set", "--store", store, "network.caFile", root / "cert.pem"],
                           check=True, timeout=15, stdout=subprocess.DEVNULL)
        saved = fixture.command("host", "settings", "--store", store)["connections"]
        assert saved == [gateway], saved
        host, _ = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--test-call-ceiling", "1",
                                       "--set", "providers={}"],
                                      env={**os.environ, "GATEWAY_KEY": key})
        return host

    def configure(name, model, session=None):
        target = ["--session", session] if session else ["--connection", "gateway", "--tools", "none"]
        result = fixture.command("session", "configure", "--store", store, "--record", root / f"{name}.json",
                                 "--key", name, "--model", model, *target)
        assert result["answer"]["status"] == "accepted", result
        return result["answer"]["session"]

    def send(name, session, model):
        before = len(endpoint.streams)
        fixture.message(root, store, name, session, name)
        observed, answer, _ = fixture.wait_for_result_release(store, name, session, time.monotonic() + 20)
        posts = [headers for headers in endpoint.request_headers if headers[b":method"] == b"POST"]
        if model is None:
            assert observed["state"] == "failed" and observed["result"]["code"] == "incompatible_saved_connection", observed
            diagnostics = ["diagnostics", "list", "--store", store, "--session", session]
            report = subprocess.run([fixture.RUI, *diagnostics], check=True, timeout=15, capture_output=True, text=True)
            assert "saved request format" in report.stdout and "No model request was sent" in report.stdout, report
            assert len(posts) == before, posts
            return
        assert observed["state"] == "completed", observed
        assert len(posts) == len(endpoint.streams) == before + 1, posts
        assert posts[-1][b"authorization"] == ("Bearer " + key).encode(), posts[-1]
        body = json.loads(endpoint.streams[-1][3])
        assert body["model"] == model, body
        prompt = fixture.model_instructions(store=store, session=session, model=model)
        if model == "plain":
            assert posts[-1][b":path"] == b"/v1/responses" and "input" in body, posts[-1]
            assert fixture.request_system_prompt(body) == prompt
            assert answer == b"Responses answer", answer
        else:
            assert posts[-1][b":path"] == b"/v1/messages" and "messages" in body, posts[-1]
            assert body["system"] == prompt
            assert answer == b"Messages answer", answer

    host = None
    complete = False
    try:
        discover()
        host = start(saved=True)
        plain = configure("first", "plain")
        alternate = configure("second", "claude-alt")
        send("default", plain, "plain")
        send("assigned", alternate, "claude-alt")
        assert configure("switch", "claude-alt", plain) == plain
        send("switched", plain, "claude-alt")
        assert b"Responses answer" in endpoint.streams[-1][3]
        assert configure("back", "plain", plain) == plain
        fixture.stop_host(host)
        host = None
        gateway["assign"] = []
        host = start()
        send("retained", alternate, "claude-alt")
        send("resumed", plain, "plain")
        fixture.stop_host(host)
        host = None
        gateway["formats"].pop()
        host = start()
        send("removed", alternate, None)
        send("unaffected", plain, "plain")
        print("gateway served both model formats, switched a chat and honored saved formats across restarts")
        complete = True
    finally:
        dispose_all(lambda: fixture.stop_host(host) if host is not None else None,
                    endpoint.shutdown, endpoint.server_close, lambda: thread.join(timeout=5))
        assert not thread.is_alive(), "gateway thread did not retire"
        if complete:
            shutil.rmtree(root)
        else:
            retain_failure_state("gateway failure state", root)
