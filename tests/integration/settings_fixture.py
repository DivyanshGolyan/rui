"""Settings document helpers shared by the SQLite and MySQL fixtures."""
import codecs
import http.server
import json
import os
import os_semantics
import pathlib
import sqlite3
import struct
import threading

import host_process


WIRE = host_process.WIRE_VERSION


def frame(value):
    body = json.dumps(value).encode()
    return struct.pack(">I", len(body)) + body


def host_info(path, store):
    return post(path, "host-info", {"version": WIRE, "kind": "host_info", "store": store})


def post(path, route, request, extra=b"", expected_status=200):
    body = json.dumps(request).encode()
    with os_semantics.unix_stream() as connection:
        connection.settimeout(10)
        connection.connect(str(path))
        connection.sendall(b"POST /v1/" + route.encode() + b" HTTP/1.1\r\nContent-Type: application/json\r\n" + extra +
                           b"X-Rui-Wire-Version: " + WIRE.encode() + b"\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
        reply = b""
        while chunk := connection.recv(65536):
            reply += chunk
    head, _, payload = reply.partition(b"\r\n\r\n")
    assert head.startswith(b"HTTP/1.1 " + str(expected_status).encode() + b" "), reply
    return json.loads(payload)


def output(process, timeout=20):
    """What the Host wrote, within `timeout`, after its stdin closes."""
    host_process.close_stdin(process)
    return process.communicate(timeout=timeout)


def offered_tool_names(store):
    """The tool names the Host offers: the Host tool set its Store saved last, read as the Host wrote it."""
    with sqlite3.connect(f"file:{pathlib.Path(store) / 'rui.sqlite3'}?mode=ro", uri=True) as database:
        return {name for (name,) in database.execute(
            "SELECT tool.name FROM host_tool_set host JOIN tool_set_member member ON member.tool_set_id=host.tool_set_id "
            "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id")}


def wait_for_host(path, store, process):
    """A launched Host is ready once it answers Host info, as managed launch
    observes it. Its socket file appears at bind, before the Host listens, so
    a connect in between is refused."""
    def ready():
        assert process.poll() is None, "the Host exited before it answered Host info"
        try:
            return host_info(path, str(store))
        except (FileNotFoundError, ConnectionRefusedError):
            return None
    host_process.wait_for(ready, "the Host in interface.dir to answer Host info", timeout=20)


def first_chat_message(master, invoke, store, records):
    from human_cli_fixture import open_new_chat

    def sessions():
        return {row["reference"] for row in invoke("session", "list", "--store", store, "--all")["sessions"]}

    before = set(records.glob("*.json"))
    existing = sessions()
    open_new_chat(master)
    assert set(records.glob("*.json")) == before, "opening New chat created a request"
    assert sessions() == existing, "opening New chat created a Session"

    text = "Settings defaults witness"
    os.write(master, text.encode() + b"\r")
    created = host_process.wait_for(lambda: sessions() - existing, "TUI first message admission")
    captured = set(records.glob("*.json")) - before
    assert len(captured) == 1, captured
    request = json.loads(captured.pop().read_text())
    assert request["kind"] == "message" and request["session"] == "" and request["require_model"] is True, request
    assert request["text"] == {"state": "value", "value": text}, request
    receipt = invoke("request", "recover", request["key"])
    assert receipt["answer"]["replayed"] is True, receipt
    session = receipt["context"]["session"]
    assert created == {session} and sessions() == existing | {session}, receipt
    return request["configuration"], session


def refusal(process, forbidden=(), *, expected_exit=1):
    out, err = output(process)
    assert expected_exit != 0 and process.returncode == expected_exit, (process.returncode, expected_exit, out, err)
    assert err.strip(), (out, err)
    assert err.endswith(b"\n") and err.count(b"\n") == 1, (out, err)
    assert len(err.decode().splitlines()) == 1, (out, err)
    assert out.endswith(b"\n") and out.count(b"\n") == 1, (out, err)
    failure = json.loads(out[:-1])["rui_start_error"]
    prefix = b"rui: the Host did not start: "
    suffix = b" [" + failure["code"].encode() + b"]\n"
    assert err.startswith(prefix) and err.endswith(suffix), (out, err)
    escaped = err[len(prefix):-len(suffix)]
    decoded, consumed = codecs.escape_decode(escaped)
    assert consumed == len(escaped) and decoded == failure["message"].encode(), (out, err)
    for secret in forbidden:
        assert secret.encode() not in out + err, "a refusal exposed secret bytes"
    return failure


def mcp_server(names):
    """A loopback MCP server whose tools/list names `names`."""
    tools = [{"name": name, "inputSchema": {"type": "object"}} for name in names]

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"tools": tools}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server
