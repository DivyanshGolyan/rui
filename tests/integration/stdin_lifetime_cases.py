"""A foreground Host ignores stdin bytes and stops on EOF at every startup phase."""
import array
import errno
import fcntl
import http.server
import json
import os
import pathlib
import selectors
import shlex
import subprocess
import sys
import tempfile
import termios
import threading

import host_process
from settings_fixture import frame


def run(rui):
    with tempfile.TemporaryDirectory(prefix="rui-stdin-") as temporary:
        root = pathlib.Path(temporary)
        for phase in ("before", "capture", "mcp", "ready"):
            for action in ("bytes", "eof"):
                case = root / (phase + "-" + action)
                case.mkdir()
                marker = case / "capture"
                gate = case / "gate"
                os.mkfifo(gate)
                request = threading.Event()
                release = threading.Event()

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_POST(self):
                        self.rfile.read(int(self.headers["Content-Length"]))
                        request.set()
                        assert release.wait(15)
                        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"tools": []}}).encode()
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        try:
                            self.wfile.write(body)
                        except (BrokenPipeError, ConnectionResetError):
                            pass

                    def log_message(self, *args):
                        pass

                mcp = http.server.HTTPServer(("127.0.0.1", 0), Handler)
                thread = threading.Thread(target=mcp.serve_forever, daemon=True)
                thread.start()
                command = f'printf x > {shlex.quote(str(marker))}; cat {shlex.quote(str(gate))}'
                connection = {"name": "alpha", "label": "Alpha", "base_url": "https://gateway.example/v1",
                              "credential": {"kind": "key", "source": {"kind": "command", "command": command}, "placement": "bearer"},
                              "headers": [], "refusals": [], "formats": [{"family": "responses", "dialect": "openai-responses/3", "web_search": False}],
                              "assign": [], "models": {"list": "openai"}}
                document = {"providers": {}, "connections": [connection], "interface": {"lifetime": "stdin"},
                            "models": {"catalogUrl": "http://127.0.0.1:1/api.json"},
                            "tools": {"mcp": {"docs": {"url": f"http://127.0.0.1:{mcp.server_port}/mcp",
                                                        "bearerToken": {"value": "t"}, "callTimeoutMs": 30000}}}}
                host = subprocess.Popen([rui, "host", "serve", "--store", str(case / "store"), "--settings", "-"],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                def wait_consumed():
                    def consumed():
                        assert host.poll() is None, "Host exited on stdin bytes"
                        queued = array.array("i", [0])
                        fcntl.ioctl(host.stdin.fileno(), termios.FIONREAD, queued, True)
                        return queued[0] == 0
                    host_process.wait_for(consumed, "Host consumed stdin bytes", timeout=15)

                def send_bytes(data):
                    host.stdin.write(data)
                    host.stdin.flush()
                    wait_consumed()

                try:
                    host.stdin.write(frame(document) + (b"early bytes" if phase == "before" else b""))
                    host.stdin.flush()
                    if phase == "before" and action == "eof":
                        host_process.close_stdin(host)
                    else:
                        host_process.wait_for(marker.exists, "command capture started", timeout=15)
                        if phase == "before":
                            wait_consumed()
                        if phase == "capture":
                            if action == "eof":
                                host_process.close_stdin(host)
                            else:
                                send_bytes(b"capture bytes")
                        if host.stdin is not None:
                            def open_gate():
                                assert host.poll() is None, "Host exited before command capture completed"
                                try:
                                    return os.open(gate, os.O_WRONLY | os.O_NONBLOCK)
                                except OSError as error:
                                    if error.errno == errno.ENXIO:
                                        return None
                                    raise
                            descriptor = host_process.wait_for(open_gate, "command capture waiting for key", timeout=15)
                            with os.fdopen(descriptor, "wb", buffering=0) as writer:
                                writer.write(b"synthetic-key\n")
                            assert request.wait(15), "MCP request did not arrive"
                            if phase == "mcp":
                                if action == "eof":
                                    host_process.close_stdin(host)
                                else:
                                    send_bytes(b"MCP bytes")
                            if host.stdin is not None:
                                release.set()
                                with selectors.DefaultSelector() as selector:
                                    selector.register(host.stdout, selectors.EVENT_READ)
                                    assert selector.select(15), "Host readiness missing"
                                line = host.stdout.readline()
                                assert line and b"rui_start_error" not in line, line
                                if phase == "ready" and action == "bytes":
                                    send_bytes(b"serving bytes")
                                if phase == "ready" and action == "bytes":
                                    pause = subprocess.run([rui, "host", "pause", "--store", str(case / "store")], capture_output=True, timeout=15)
                                    assert pause.returncode == 0, (pause.stdout, pause.stderr)
                                    receipt = json.loads(pause.stdout)
                                    assert receipt["status"] == "acknowledged" and receipt["retirement"] == "confirmed", receipt
                                    assert host.wait(timeout=15) == 0
                                host_process.close_stdin(host)
                    out, err = host.communicate(timeout=15)
                    assert host.returncode == 0, (phase, action, host.returncode, out, err)
                finally:
                    release.set()
                    if host.poll() is None:
                        host.kill()
                        host.wait(timeout=10)
                    mcp.shutdown()
                    mcp.server_close()
                    thread.join()
    print("stdin lifetime: bytes and EOF before, during capture, during MCP, and after readiness")


if __name__ == "__main__":
    run(sys.argv[1])
