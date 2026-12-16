"""Build the trial's opening exchange in an empty Linux ARM64 guest home."""

import json
import os
import re
import subprocess
import sys
import tarfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread

HOME = Path("/home/user")
STORE = Path(".local/share/rui/store")
MODEL = "muse-ember-1.1"
QUESTION = "Where should I start in this codebase?"
ANSWER = (
    "You're inside Rui's own source tree. The Host runs your agents and the Store saves their work. "
    "Both are running here in your browser.\n\n"
    "What would you like to try? Ask me how the Host works, or ask me to write a note."
)
CONFIG = {
    "connections": [
        {
            "name": "local",
            "label": "Rui trial",
            "base_url": "http://127.0.0.1:42069/v1",
            "credential": {"kind": "none"},
            "headers": [],
            "refusals": [],
            "assign": [],
            "formats": [
                {
                    "family": "responses",
                    "dialect": "open-responses/1",
                    "web_search": False,
                }
            ],
            "models": {"list": "openai"},
        }
    ]
}


class Intro(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        super().end_headers()

    def parse_request(self):
        if self.raw_requestline.startswith(b"PRI "):
            self.wfile.write(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
            return False
        return super().parse_request()

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": MODEL}]}).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        step = self.server.step
        if self.path != "/v1/responses" or body["model"] != MODEL or step >= 2:
            self.send_error(400)
            return
        if step == 0:
            item = {
                "type": "function_call",
                "id": "tool1",
                "call_id": "call1",
                "status": "completed",
                "name": "bash",
                "arguments": json.dumps(
                    {
                        "cmd": "head -6 README.md && head -5 docs/host.md",
                        "description": "Read README.md and docs/host.md",
                    }
                ),
            }
        else:
            result = next(
                x
                for x in body["input"]
                if x.get("call_id") == "call1" and x["type"] == "function_call_output"
            )
            for filename in ["README.md", "docs/host.md"]:
                heading = Path("project", filename).read_text().splitlines()[0]
                if not heading or heading not in result["output"]:
                    self.send_error(400)
                    return
            item = {
                "type": "message",
                "id": "msg1",
                "role": "assistant",
                "content": [
                    {"type": "output_text", "text": ANSWER, "annotations": []},
                ],
            }
        self.server.step += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in [
            {
                "type": "response.output_item.added",
                "output_index": 0,
                "item": {"type": item["type"], "id": item["id"]},
            },
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {
                "type": "response.completed",
                "response": {
                    "id": f"resp{step}",
                    "status": "completed",
                    "model": MODEL,
                    "output": [item],
                    "usage": {
                        "input_tokens": 7,
                        "output_tokens": 11,
                        "total_tokens": 18,
                    },
                },
            },
        ]:
            self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())


def rui(*args):
    return subprocess.check_output(
        ["./bin/rui", *args],
        text=True,
        timeout=60,
        env={"HOME": str(HOME), "PATH": "/usr/bin:/bin", "USER": "user"},
    ).strip()


def build(assets, version, commit, mode):
    os.umask(0o077)
    os.chdir(HOME)
    if any(HOME.iterdir()):
        raise SystemExit("Use an empty /home/user in a disposable container")
    subprocess.run(
        ["tar", "xzf", assets / "rui.tar.gz", "--strip-components=1"], check=True
    )
    if rui("--version") != f"rui {version} ({commit})":
        raise SystemExit("Rui binary does not match the source tag")
    Path("project").mkdir()
    subprocess.run(["tar", "xzf", assets / "source.tgz", "-C", "project"], check=True)
    if mode == "verify":
        subprocess.run(["tar", "xzf", assets / "seed.tgz"], check=True)
        if json.loads((STORE / "host.json").read_text()) != CONFIG:
            raise SystemExit("Unexpected connection configuration")
        rui("store", "check")
        session = Path("session").read_text().strip()
        rui("host", "start")
        try:
            info = json.loads(rui("session", "inspect", "--session", session))[
                "session"
            ]
            expected = {
                "reference": session,
                "connection": "local",
                "model": MODEL,
                "workspace": str(HOME / "project"),
            }
            if not expected.items() <= info.items():
                raise SystemExit("Restored Session does not match the trial")
        finally:
            rui("host", "pause", "--drain")
        print("Restored and verified Session", session)
        return
    STORE.mkdir(parents=True)
    (STORE / "host.json").write_text(json.dumps(CONFIG))
    with HTTPServer(("127.0.0.1", 42069), Intro) as server:
        server.step = 0
        Thread(target=server.serve_forever, daemon=True).start()
        rui("host", "start")
        try:
            context = json.loads(
                rui(
                    "session",
                    "start",
                    "--workspace",
                    str(HOME / "project"),
                    "--connection",
                    "local",
                    "--model",
                    MODEL,
                    "--reasoning-effort",
                    "low",
                    "--label",
                    "Explore Rui",
                    "--text",
                    QUESTION,
                )
            )["context"]
            session, key = context["session"], context["key"]
            rui("request", "wait", key, "--timeout-seconds", "30")
            if server.step != 2 or rui("request", "read-result", key) != ANSWER:
                raise SystemExit("Unexpected introductory exchange")
        finally:
            rui("host", "pause", "--drain")
            server.shutdown()
    if (
        not re.fullmatch("[a-z0-9]{6}", session)
        or not (STORE / "host.stopped").is_file()
    ):
        raise SystemExit("Expected a stopped Host and a valid Session")
    Path("session").write_text(session + "\n")
    print(rui("store", "check"))
    with tarfile.open(assets / "seed.tgz", "w:gz") as archive:
        for path in [
            Path("session"),
            STORE,
            STORE / "host.json",
            STORE / "rui.sqlite3",
            STORE / "host.stopped",
        ]:
            archive.add(path, recursive=False)
    print(f"Rui {version} ({commit}) Session {session}")


if __name__ == "__main__":
    build(Path(sys.argv[1]).resolve(), *sys.argv[2:])
