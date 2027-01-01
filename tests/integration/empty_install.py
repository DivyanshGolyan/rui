#!/usr/bin/env python3
import http.server
import json
import os
from pathlib import Path
import shlex
import sys
import tempfile

import host_process
import model_fixture as fixture
import overview_fixture
from fresh_tool_profile_cases import ChoiceEndpoint, answer, declarations, start_choice_host
from tool_profile_fixture import profile_worlds


FORMER_TEMPLATE_MODELS = ("gpt-6-luna", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-astra",
                          "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra")
ANCHOR = {"type": "compaction", "id": "empty-anchor", "encrypted_content": "compact-fixture-context"}


def install_probe(root, name):
    directory = root / ".agents/skills" / name
    directory.mkdir(parents=True)
    (directory / "SKILL.md").write_text(
        f"---\nname: {name}\ndescription: SKILL-CANARY {name}\n---\nSKILL-CANARY body\n")


def messages(request, role):
    return ["".join(part["text"] for part in item["content"])
            for item in request["input"] if item.get("role") == role]


def configure(w, *options, model="gpt-6-sol"):
    reply = fixture.command("session", "configure", "--store", w.store, "--workspace", w.workspace,
                            "--connection", "codex", "--model", model, *options)
    assert reply["answer"]["status"] == "accepted", reply
    return reply["answer"]["session"]


def ask(w, session, text, *before_answer):
    start = len(w.endpoint.requests)
    w.endpoint.responses.extend([*before_answer, answer(text)])
    receipt = fixture.command("session", "send", "--store", w.store, "--session", session, "--text", text)
    assert receipt["answer"]["status"] == "accepted", receipt
    key = receipt["context"]["key"]
    observation = fixture.command("request", "wait", "--store", w.store, "--key", key,
                                  "--timeout-seconds", "10")["observation"]
    assert observation["state"] == "completed", observation
    assert fixture.read_result(w.store, key) == (text + " answered").encode()
    return [json.loads(body) for body in w.endpoint.requests[start:]]


def check_requests(w, requests, tools=frozenset()):
    for request in requests:
        offered = declarations(request)
        assert offered == tools, (request["model"], offered)
        prompt = fixture.request_system_prompt(request).lower()
        body = json.dumps(request)
        leaked = [word for word in ("coding agent", "workspace", "bash", "rui session configure") if word in prompt]
        leaked.extend(word for word in (str(w.workspace), "AGENTS.md", "GUIDANCE-CANARY", "Available skills",
                                        "Skill file:", "SKILL-CANARY") if word in body)
        assert not leaked, (request["model"], leaked)


def conversation(w, engine, bare):
    session = configure(w, "--tools", "none", "--permission-mode", "ask")
    first, = ask(w, session, "first-user-text")
    compact = fixture.encode_sse([
        {"type": "response.output_item.done", "output_index": 0, "item": ANCHOR},
        {"type": "response.completed", "response": {"id": "compact", "status": "completed", "output": [ANCHOR]}},
    ])
    w.run("session", "configure", "--store", w.store, "--session", session, "--compaction-trigger", "1")
    trigger, after = ask(w, session, "second-user-text", compact)
    w.run("session", "configure", "--store", w.store, "--session", session, "--compaction-trigger", "default")
    w.restart()
    resumed, = ask(w, session, "resume-user-text")
    assert len(w.endpoint.requests) == 4, len(w.endpoint.requests)
    assert trigger["input"][-1] == {"type": "compaction_trigger"}, trigger
    assert ANCHOR in after["input"] and ANCHOR in resumed["input"]
    assert "second-user-text answered" in messages(resumed, "assistant"), resumed
    report = w.inspect(session)
    assert report["actions"]["count"] == "0", report
    assert report["session"]["tools"] == report["session"]["loaded_tools"] == [], report
    print(f"empty install ({engine}) 3 answers, 4 requests, compaction anchor after restart, 0 Actions", flush=True)
    requests = [first, trigger, after, resumed]
    if bare:
        check_requests(w, requests)
    else:
        for request in requests:
            assert not declarations(request), request["model"]
    assert messages(first, "user") == ["first-user-text"]
    assert messages(resumed, "user")[-1] == "resume-user-text"


def former_templates(w):
    text = "Literal /project-probe and /home-probe"
    for model in FORMER_TEMPLATE_MODELS:
        session = configure(w, "--tools", "none", model=model)
        request, = ask(w, session, text)
        assert request["model"] == model, request["model"]
        assert fixture.request_system_prompt(request) == fixture.model_instructions(session), model
        check_requests(w, [request])
        assert messages(request, "user") == [text], messages(request, "user")


def provider_search(w):
    for options in ((), ("--tools", "web_search")):
        session = configure(w, *options)
        request, = ask(w, session, "search-capable")
        check_requests(w, [request], {"web_search"})


def without_search():
    def start(store, endpoint, *, call_ceiling):
        host, _ = start_choice_host(store, endpoint, call_ceiling=call_ceiling)
        return host

    with overview_fixture.world("search-incapable", host_factory=start, endpoint_factory=ChoiceEndpoint) as w:
        w.endpoint.responses_by_input = None
        create = ("session", "configure", "--store", w.store, "--workspace", w.workspace,
                  "--connection", "alpha", "--model", "gpt-6-luna")
        refused = fixture.command(*create, "--tools", "web_search", expect=3)
        assert refused["answer"]["code"] == "provider_tool_missing" and not w.endpoint.requests, refused
        session = fixture.command(*create)["answer"]["session"]
        request, = ask(w, session, "search-incapable")
        check_requests(w, [request])


def invented_call(w):
    session = configure(w, "--tools", "none", "--permission-mode", "bypass")
    marker = w.root / "unexpected-launch"
    arguments = {"cmd": f"touch {shlex.quote(str(marker))}", "description": "Create a marker"}
    proposal = fixture.sse_tool_calls("invented", [("bash", "missing", json.dumps(arguments))])
    first, followup = ask(w, session, "invented-tool", proposal)
    assert not marker.exists()
    report = fixture.command("session", "inspect", "--store", w.store, "--session", session, "--profile", "full")
    call, = report["full"]["tool_calls"]
    assert call["rejection"] == "unknown_tool" and report["actions"]["count"] == "0", report
    check_requests(w, [first, followup])


class Echo(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        response = {"jsonrpc": "2.0", "id": request["id"]}
        if request["method"] == "tools/list":
            response["result"] = {"tools": [{"name": name, "inputSchema": {"type": "object"}}
                                            for name in ("echo", "web_search")]}
        elif request["method"] == "tools/call":
            self.server.calls.append(request["params"])
            response["result"] = {"content": [{"type": "text", "text": "external-answer"}]}
        else:
            response["error"] = {"code": -32601, "message": "Method not found"}
        body = json.dumps(response).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def external_only(w):
    server = host_process.TestHTTPServer(("127.0.0.1", 0), Echo)
    server.calls = []
    server.start()
    try:
        w.run("mcp", "add", "external", f"http://127.0.0.1:{server.server_port}/mcp", "--store", w.store)
        host_process.wait_for(lambda: fixture.command("mcp", "get", "external", "--store", w.store)["servers"][0],
                              "external tool listed", ready=lambda row: row["tool_names"] == ["echo", "external__web_search"])
        session = configure(w, "--tools", "echo", "--permission-mode", "bypass")
        proposal = fixture.sse_tool_calls("external", [("echo", "echo-call", "{}")])
        first, followup = ask(w, session, "external-tool", proposal)
        call, = server.calls
        assert call["name"] == "echo", call
        output, = [item for item in followup["input"] if item.get("type") == "function_call_output"]
        assert output["call_id"] == "echo-call" and "external-answer" in json.dumps(output["output"]), output
        check_requests(w, [first, followup], {"echo"})
    finally:
        server.retire()


def main():
    host_process.enter()
    if len(sys.argv) < 2 or sys.argv[2:] not in ([], ["--bare"]):
        sys.exit("usage: empty_install.py RUI [--bare]")
    bare = sys.argv[2:] == ["--bare"]
    with tempfile.TemporaryDirectory() as home, profile_worlds() as worlds:
        os.environ["HOME"] = home
        if bare:
            install_probe(Path(home), "home-probe")
        for engine, world in worlds:
            with world("empty-install", call_ceiling=None) as w:
                w.endpoint.responses_by_input = None
                (w.workspace / ".git").mkdir()
                if bare:
                    (w.workspace / "AGENTS.md").write_text("GUIDANCE-CANARY")
                    install_probe(w.workspace, "project-probe")
                conversation(w, engine, bare)
                if not bare:
                    continue
                former_templates(w)
                invented_call(w)
                external_only(w)
                provider_search(w)
                print(f"empty install ({engine}) neutral templates, invented Bash rejected, external echo and hosted search", flush=True)
        if bare:
            without_search()


if __name__ == "__main__":
    main()
