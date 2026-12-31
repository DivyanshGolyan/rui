#!/usr/bin/env python3
import http.server
import json
import os
from pathlib import Path
import shlex
import sys
import tempfile

import h2_fixture
import host_process
import model_fixture as fixture
import overview_fixture
from fresh_tool_profile_cases import ChoiceEndpoint, answer, declarations, start_choice_host
from product_defaults import codex_wait_configuration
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


def configure(w, *options):
    reply = json.loads(w.run("session", "configure", "--store", w.store,
                             "--connection", "codex", "--model", "gpt-6-sol", *options))
    assert reply["answer"]["status"] == "accepted", reply
    return reply["answer"]["session"]


def completed(w, key, text, start):
    observation = fixture.command("request", "wait", "--store", w.store, "--key", key,
                                  "--timeout-seconds", "10")["observation"]
    assert observation["state"] == "completed", observation
    assert fixture.read_result(w.store, key) == (text + " answered").encode()
    return [json.loads(body) for body in w.endpoint.requests[start:]]


def ask(w, session, text, *before_answer):
    start = len(w.endpoint.requests)
    w.endpoint.responses.extend([*before_answer, answer(text)])
    receipt = json.loads(w.run("session", "send", "--store", w.store, "--session", session, "--text", text))
    assert receipt["answer"]["status"] == "accepted", receipt
    return completed(w, receipt["context"]["key"], text, start)


def check_requests(w, session, requests, tools=frozenset()):
    for request in requests:
        offered = declarations(request)
        assert offered == tools, (request["model"], offered)
        prompt = fixture.request_system_prompt(request)
        assert prompt == fixture.model_instructions(store=w.store, session=session, model=request["model"]), prompt
        body = json.dumps(request, ensure_ascii=False)
        leaked = [word for word in ("coding agent", "workspace", "bash", "shell", "rui session configure")
                  if word in prompt.lower()]
        leaked.extend(word for word in (str(w.workspace), "GUIDANCE-CANARY", "Available skills",
                                        "Skill file:", "SKILL-CANARY", "CALLER-CANARY") if word in body)
        assert not leaked and "AGENTS.md" not in json.dumps(request["input"]), (request["model"], leaked)


def check_empty(w, session):
    report = w.inspect(session)
    assert "workspace" not in report["session"], report
    assert report["actions"]["count"] == "0", report
    assert report["session"]["tools"] == report["session"]["loaded_tools"] == [], report


def conversation(w, engine):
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
    check_empty(w, session)
    check_requests(w, session, [first, trigger, after, resumed])
    assert messages(first, "user") == ["first-user-text"]
    assert messages(resumed, "user")[-1] == "resume-user-text"
    print(f"empty install ({engine}) 3 answers, 4 requests, compaction anchor after restart, 0 Actions", flush=True)


def first_message(w):
    text = "first-message"
    start = len(w.endpoint.requests)
    w.endpoint.responses.append(answer(text))
    fields = dict(key="first-message", session="", configuration=codex_wait_configuration(),
                  text={"state": "value", "value": text})
    socket = w.host.rui_ready_fields["socket"]
    identity = json.loads(w.run("host", "status", "--store", w.store))["store"]
    created = h2_fixture.closed_host_request(socket, identity, "message", **fields)["answer"]
    assert created["status"] == "accepted" and not created["replayed"], created
    assert "workspace" not in created["configuration"], created
    request, = completed(w, fields["key"], text, start)
    check_requests(w, created["session"], [request])
    assert messages(request, "user") == [text], request
    check_empty(w, created["session"])
    replay = h2_fixture.closed_host_request(socket, identity, "message", **fields)["answer"]
    assert replay == {**created, "replayed": True}, replay
    assert len(w.endpoint.requests) == start + 1


def templates(w):
    text = "Literal /project-probe and /home-probe"
    for model in FORMER_TEMPLATE_MODELS:
        start = len(w.endpoint.requests)
        w.endpoint.responses.append(answer(text))
        receipt = json.loads(w.run("session", "start", "--store", w.store, "--connection", "codex",
                                   "--model", model, "--tools", "none", input=text))
        assert receipt["answer"]["status"] == "accepted", receipt
        session = receipt["context"]["session"]
        request, = completed(w, receipt["context"]["key"], text, start)
        assert request["model"] == model, request["model"]
        check_requests(w, session, [request])
        assert messages(request, "user") == [text], messages(request, "user")


def provider_search(w):
    for options in ((), ("--tools", "web_search")):
        session = configure(w, *options)
        request, = ask(w, session, "search-capable")
        check_requests(w, session, [request], {"web_search"})


def without_search():
    def start(store, endpoint, *, call_ceiling):
        host, _ = start_choice_host(store, endpoint, call_ceiling=call_ceiling)
        return host

    with overview_fixture.world("search-incapable", host_factory=start, endpoint_factory=ChoiceEndpoint) as w:
        w.endpoint.responses_by_input = None
        create = ("session", "configure", "--store", w.store,
                  "--connection", "alpha", "--model", "gpt-6-luna")
        refused = fixture.command(*create, "--tools", "web_search", expect=3)
        assert refused["answer"]["code"] == "provider_tool_missing" and not w.endpoint.requests, refused
        session = fixture.command(*create)["answer"]["session"]
        request, = ask(w, session, "search-incapable")
        check_requests(w, session, [request])
        check_empty(w, session)


def invented_calls(w):
    session = configure(w, "--tools", "none", "--permission-mode", "bypass")
    marker = w.root / "unexpected-launch"
    arguments = {"cmd": f"touch {shlex.quote(str(marker))}", "description": "Create a marker"}
    proposal = fixture.sse_tool_calls("invented", [
        ("bash", "obsolete", json.dumps(arguments)),
        fixture.shell_open("unoffered", w.root),
    ])
    first, followup = ask(w, session, "invented-tool", proposal)
    assert not marker.exists()
    report = fixture.command("session", "inspect", "--store", w.store, "--session", session, "--profile", "full")
    assert [call["rejection"] for call in report["full"]["tool_calls"]] == ["unknown_tool", "unknown_tool"], report
    assert report["actions"]["count"] == "0", report
    check_requests(w, session, [first, followup])


def explicit_shell(w):
    session = configure(w, "--tools", "shell", "--permission-mode", "bypass")
    directory = w.workspace / "opened"
    directory.mkdir()
    setup = fixture.sse_tool_calls("setup", [fixture.shell_open("open", directory)])

    def run(request):
        identity = fixture.shell_id(request, "open")
        cmd = 'printf %s "${FIXTURE_CALLER-unset}" > caller && pwd -P'
        return fixture.sse_tool_calls("command", [fixture.shell_run("run", identity, cmd)])

    first, opened, ran = ask(w, session, "explicit-shell", setup, run)
    check_requests(w, session, [first], {"shell"})
    for request in (opened, ran):
        assert declarations(request) == {"shell"}
        assert fixture.request_system_prompt(request) == fixture.request_system_prompt(first)
        assert messages(request, "user") == ["explicit-shell"], request
    output, = [item["output"] for item in opened["input"] if item.get("type") == "function_call_output"]
    result = json.loads(output)
    assert result["directory"] == str(directory) and "GUIDANCE-CANARY" in result["guidance"], result
    command, = [item["output"] for item in ran["input"]
                if item.get("type") == "function_call_output" and item["call_id"] == "run"]
    assert str(directory) in command and "GUIDANCE-CANARY" not in command, command
    assert (directory / "caller").read_text() == "unset"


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
        check_requests(w, session, [first, followup], {"echo"})
    finally:
        server.retire()


def main():
    host_process.enter()
    if len(sys.argv) < 2 or sys.argv[2:] not in ([], ["--bare"]):
        sys.exit("usage: empty_install.py RUI [--bare]")
    bare = sys.argv[2:] == ["--bare"]
    with tempfile.TemporaryDirectory() as home, profile_worlds() as worlds:
        os.environ["HOME"] = home
        install_probe(Path(home), "home-probe")
        for engine, world in worlds:
            with world("empty-install", call_ceiling=None) as w:
                w.endpoint.responses_by_input = None
                w.env["FIXTURE_CALLER"] = "CALLER-CANARY"
                (w.workspace / ".git").mkdir()
                (w.workspace / "AGENTS.md").write_text("GUIDANCE-CANARY")
                install_probe(w.workspace, "project-probe")
                install_probe(w.home, "home-probe")
                conversation(w, engine)
                first_message(w)
                templates(w)
                invented_calls(w)
                external_only(w)
                if bare:
                    provider_search(w)
                print(f"empty install ({engine}) neutral first Messages, invented bash and shell rejected, external echo ran", flush=True)
                if not bare:
                    explicit_shell(w)
                    print(f"full install ({engine}) explicit shell opened, returned guidance and ran without caller environment", flush=True)

        if bare:
            without_search()


if __name__ == "__main__":
    main()
