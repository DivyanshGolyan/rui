#!/usr/bin/env python3
import hashlib
import json
import os
import pathlib
import shlex
import shutil
import subprocess
import tempfile

import host_process
import model_fixture as fixture
import os_semantics
from control_fixture import raw_request
from host_fixture import conversation_rows, row_kind
from host_process import canonical_fixture_root, dispose_all, retain_failure_state, start_ready_process, stop_process, wait_for


PARENT_INSTRUCTIONS = "Authored parent instructions."
CHILD_INSTRUCTIONS = "Unique child instructions."
CHILD_TASK = "Unique child task with /child-only."
CHILD_SCHEMA = {"type": "object", "properties": {"child": {"type": "string"}},
                "required": ["child"], "additionalProperties": False}


def messages(request, role):
    return [part["text"] for item in request["input"] if item.get("role") == role
            for part in item.get("content", []) if "text" in part]


def declarations(request):
    tools = list(request.get("tools", []))
    for item in request["input"]:
        if item.get("type") == "additional_tools":
            tools.extend(item["tools"])
    return {tool["name"] for tool in tools if tool.get("type") == "function"}


def output(request, call_id):
    value, = [item["output"] for item in request["input"]
              if item.get("type") == "function_call_output" and item["call_id"] == call_id]
    return value


def answer(key, text="checked"):
    return fixture.sse_answer(f"answer-{key}", f"reason-{key}", f"message-{key}", text)[0]


def content_reference(raw):
    domain = b"rui/content/v1"
    return {"type": "text", "bytes": str(len(raw)), "sha256": hashlib.sha256(len(domain).to_bytes(8, "big") + domain + raw).hexdigest()}


def check_request(request, session, instructions, users):
    assert fixture.request_system_prompt(request) == fixture.model_instructions(
        instructions, store=None, session=session, model="gpt-6-sol"), request
    assert messages(request, "user") == users, request
    assert not declarations(request).intersection({"skill", "bash"}), request
    body = json.dumps(request)
    for canary in ("SKILL-METADATA", "SKILL-BODY", "Available skills", "Skill file:", "CALLER-CANARY", "INNER-GUIDANCE"):
        assert canary not in body, request
    for item in request["input"]:
        if item.get("type") != "function_call_output" or item["call_id"] not in ("open", "change"):
            assert "PROJECT-GUIDANCE" not in json.dumps(item), item


def main():
    state = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-guidance."))
    host = endpoint = None
    try:
        home = state / "home"
        project = state / "repo"
        (project / ".git").mkdir(parents=True)
        inner = project / "inner"
        inner.mkdir()
        (inner / "input.txt").write_text("inner data")
        (inner / "AGENTS.md").write_text("INNER-GUIDANCE")
        guidance = project / "AGENTS.md"
        guidance.write_text("PROJECT-GUIDANCE-original")
        for root, name in ((project, "demo"), (home, "shared"), (project, "child-only")):
            path = root / ".agents" / "skills" / name / "SKILL.md"
            path.parent.mkdir(parents=True)
            path.write_text(f"---\nname: {name}\ndescription: SKILL-METADATA\n---\nSKILL-BODY\n")
        store = state / "store"
        environment = {"PATH": os.environ["PATH"], "HOME": str(home)}
        caller = project
        endpoint = fixture.SuccessEndpoint([])
        endpoint.start()
        url = f"http://127.0.0.1:{endpoint.server_port}/responses"
        tracer = os_semantics.file_access_tracer()
        trace = state / "file-access.trace"
        if not tracer:
            print("Host file probe checks skipped because Linux strace is unavailable")

        def start():
            args = fixture.host_arguments(store, url)
            if tracer:
                args = [tracer, "--kill-on-exit", "-f", "-o", trace, "-s", "4096", "-e", "trace=%file", *args]
            process, fields = start_ready_process(args, env=environment, required_fields=host_process.READY_TRANSPORT)
            host_process.HostDiagnostics(process)
            assert pathlib.Path(fields["store"]) == store, fields
            return process

        def guidance_probes():
            if not tracer:
                return []
            lines = trace.read_text().splitlines()
            skills = [line for line in lines if ".agents/skills" in line or "SKILL.md" in line]
            assert not skills, skills
            return [line for line in lines if "AGENTS.md" in line]

        def invoke(*args, text=None, expect=0):
            result = subprocess.run([str(fixture.RUI), *map(str, args)], input=text, text=True, cwd=caller,
                                    capture_output=True, timeout=15, env=dict(environment, CALLER_ONLY="CALLER-CANARY"))
            assert result.returncode == expect, (args, result.returncode, result.stdout, result.stderr)
            return json.loads(result.stdout)

        def post(request):
            body = request if isinstance(request, bytes) else json.dumps(request, separators=(",", ":")).encode()
            route = "/v1/" + json.loads(body)["kind"].replace("_", "-")
            head, payload = raw_request(host.rui_ready_fields["socket"], route, body)
            assert head.startswith(b"HTTP/1.1 200 "), (head, payload, host.poll(), host.rui_diagnostics.tail())
            return json.loads(payload)

        def complete(key):
            observed = wait_for(lambda: fixture.completed_observation(store, key), f"Message {key}")
            assert observed["state"] == "completed", observed

        def inspect(session):
            return invoke("session", "inspect", "--store", store, "--session", session)

        def conversation(session):
            rows = []
            socket = host.rui_ready_fields["socket"]
            assert not conversation_rows(socket, store, session, kinds=("skill", "agents_md")), session
            for item in conversation_rows(socket, store, session):
                content = subprocess.run([str(fixture.RUI), "session", "read-content", "--store", str(store),
                    "--session", session, "--position", item["position"], "--ordinal", item["ordinal"]],
                    capture_output=True, timeout=15, env=environment)
                assert content.returncode == 0, content.stderr
                rows.append((item, content.stdout))
            return rows

        def admission(session, key, text):
            socket = host.rui_ready_fields["socket"]
            rows = conversation_rows(socket, store, session, kinds=("admission",))
            row, = [item for item in rows if item["value"]["admission"]["key"] == key]
            assert row["value"]["admission"]["content"] == content_reference(text.encode()), row
            request = {"version": host_process.WIRE_VERSION, "kind": "activity_content", "store": str(store),
                       "session": session, "position": row["position"], "ordinal": row["ordinal"]}
            head, body = raw_request(socket, "/v1/activity-content", json.dumps(request).encode())
            assert head.startswith(b"HTTP/1.1 200 ") and body == text.encode(), (head, body)

        host = start()
        created = invoke("session", "configure", "--store", store, "--connection", "codex", "--model", "gpt-6-sol",
                         "--permission-mode", "bypass", "--instructions", "-", "--record", state / "create.json",
                         "--key", "create", text=PARENT_INSTRUCTIONS)
        assert created["answer"]["created"] is True, created
        parent = created["context"]["session"]
        create_capture = (state / "create.json").read_bytes()
        saved = inspect(parent)["session"]
        assert "workspace" not in saved and "workspace" not in json.loads(create_capture)["configuration"], saved
        assert {"shell", "start_agent"}.issubset(saved["tools"]) and "skill" not in saved["tools"], saved
        targets = ("bad", "abcdefg", "ABCDEF", "iiiiii", "ab/cde", "ab\0cde", "éabcd", "absent")
        target_refusals = []
        for index, target in enumerate(targets):
            request = {"version": host_process.WIRE_VERSION, "kind": "configure", "store": str(store),
                       "key": f"target-{index}", "session": target, "configuration": {"label": "invalid target"}}
            expected = {"status": "rejected", "replayed": False, "session": target,
                        "code": "unknown_session" if target == "absent" else "invalid_session_reference",
                        "message": None, "missing": None}
            assert post(request)["answer"] == expected, request
            assert post(request)["answer"] == {**expected, "replayed": True}
            target_refusals.append((request, expected))
        assert inspect(parent)["session"] == saved and not conversation(parent)
        assert not endpoint.requests, "Configure or target validation admitted model work"

        users = []

        def send(key, text, *proposals):
            count = len(endpoint.requests)
            endpoint.responses.extend([*proposals, answer(key)])
            result = invoke("session", "send", "--store", store, "--session", parent,
                            "--record", state / f"{key}.json", "--key", key, text=text)
            assert result["answer"]["status"] == "accepted", result
            complete(key)
            users.append(text)
            requests = [json.loads(body) for body in endpoint.requests[count:]]
            assert len(requests) == len(proposals) + 1, requests
            for request in requests:
                check_request(request, parent, PARENT_INSTRUCTIONS, users)
            return requests[-1]

        first = send("probe", "initial probe")
        assert "shell" in declarations(first) and str(project) not in json.dumps(first), first
        initial = "/shared /demo"
        endpoint.responses.append(answer("initial"))
        started = invoke("session", "start", "--store", store, "--connection", "codex", "--model", "gpt-6-sol",
                         "--tools", "none", "--record", state / "initial.json", "--key", "initial", text=initial)
        restricted = started["context"]["session"]
        initial_capture = (state / "initial.json").read_bytes()
        assert "workspace" not in json.loads(initial_capture)["configuration"], initial_capture
        complete("initial")
        assert len(endpoint.requests) == 2, endpoint.requests
        limited = json.loads(endpoint.requests[-1])
        check_request(limited, restricted, "", [initial])
        assert not declarations(limited) and str(project) not in json.dumps(limited), limited
        assert inspect(restricted)["session"]["tools"] == []
        admission(restricted, "initial", initial)

        typed = "inline prose /demo then /shared, /tmp/x and /month stay text, /demo once, 雪\n"
        send("inline-mixed", typed)
        inline_record = state / "inline-mixed.json"
        inline_capture = inline_record.read_bytes()
        intent = json.loads(inline_capture)
        assert "skills" not in intent and intent["text"]["value"] == typed, intent
        assert b"SKILL-BODY" not in inline_capture
        admission(parent, "inline-mixed", typed)
        native = {"version": host_process.WIRE_VERSION, "kind": "message", "store": str(store),
                  "key": "native", "session": parent, "text": {"state": "value", "value": "/demo"}}
        endpoint.responses.append(answer("native"))
        admitted = post(native)["answer"]
        assert admitted["status"] == "accepted" and not admitted["replayed"], admitted
        complete("native")
        assert len(endpoint.requests) == 4, endpoint.requests
        users.append("/demo")
        check_request(json.loads(endpoint.requests[-1]), parent, PARENT_INSTRUCTIONS, users)
        assert not guidance_probes()
        if tracer:
            assert str(project) not in trace.read_text(), "Host probed the caller directory before setup"

        configured = invoke("session", "configure", "--store", store, "--session", parent,
                            "--tools", "shell,start_agent", "--loaded-tools", "shell,start_agent",
                            "--key", "parent-tools", "--record", state / "parent-tools.json")
        assert configured["answer"]["status"] == "accepted", configured
        opened = send("setup", "Open a shell", fixture.sse_tool_calls("setup", [fixture.shell_open("open", project)]))
        identity = fixture.shell_id(opened, "open")
        setup = json.loads(output(opened, "open"))
        assert setup["directory"] == str(project) and "PROJECT-GUIDANCE-original" in setup["guidance"], setup
        probes = guidance_probes()
        if tracer:
            assert probes, "tracer missed the explicit guidance read"
        guidance.write_text("PROJECT-GUIDANCE-updated")
        command = 'cat ./inner/input.txt && cd ./inner && printf " %s %s" "${PWD##*/}" "${CALLER_ONLY-unset}"'
        ran = send("run", "Read the input", fixture.sse_tool_calls("run", [fixture.shell_run("run", identity, command)]))
        assert output(ran, "run") == "Bash succeeded. Exit code: 0.\nstdout:\ninner data inner unset", ran
        assert output(ran, "open") == output(opened, "open")
        assert guidance_probes() == probes, "shell.run scanned paths or refreshed guidance"
        change = {"operation": "configure", "id": identity, "directory": str(project)}
        refreshed = send("refresh", "Refresh the shell", fixture.sse_tool_calls("change", [("shell", "change", json.dumps(change))]))
        changed = json.loads(output(refreshed, "change"))
        assert changed["id"] == identity and changed["directory"] == str(project), changed
        assert "PROJECT-GUIDANCE-updated" in changed["guidance"] and "PROJECT-GUIDANCE-original" not in changed["guidance"], changed
        if tracer:
            assert len(guidance_probes()) > len(probes), "tracer missed the explicit refresh"

        before_replay = conversation(parent)
        assert [content for item, content in before_replay if row_kind(item) == "user"] == [text.encode() for text in users]
        restricted_before = conversation(restricted)
        stop_process(host)
        host = None
        caller = state
        project.rename(state / "moved")
        host = start()
        count = len(endpoint.requests)
        for request, expected in target_refusals:
            assert post(request)["answer"] == {**expected, "replayed": True}
        for original in (native, create_capture, initial_capture, inline_capture):
            replayed = post(original)["answer"]
            assert replayed["status"] == "accepted" and replayed["replayed"] is True, replayed
        recovered = invoke("request", "recover", "--store", store, "--record", inline_record, "--kind", "message")
        assert recovered["answer"]["replayed"] is True and recovered["input"] == content_reference(typed.encode()), recovered
        assert inline_record.read_bytes() == inline_capture, "recovery rewrote the original record"
        record = state / "unknown.json"
        refused = invoke("session", "send", "--store", store, "--session", "zzzzzz", "--record", record,
                         "--key", "unknown", text="/shared and /demo", expect=3)["answer"]
        assert (refused["status"], refused["replayed"], refused["code"]) == ("rejected", False, "unknown_session"), refused
        captured = record.read_bytes()
        recovered = invoke("request", "recover", "--store", store, "--record", record, "--kind", "message", expect=3)
        assert recovered["answer"] == {**refused, "replayed": True} and record.read_bytes() == captured, recovered
        assert conversation(parent) == before_replay and conversation(restricted) == restricted_before
        assert len(endpoint.requests) == count, "replay or refusal scheduled model work"

        marker = state / "must-not-run"
        lost = fixture.shell_run("lost", identity, f"touch {shlex.quote(str(marker))}")
        continued = send("continued", "/demo after restart", fixture.sse_tool_calls("lost", [lost]))
        assert "Shell unavailable. Open a new shell." in output(continued, "lost"), continued
        actions = invoke("session", "inspect", "--store", store, "--session", parent, "--profile", "full")["full"]["actions"]
        assert max(actions, key=lambda action: int(action["action"]))["resolution"] == "spawn_failed", actions
        assert not marker.exists(), "lost shell ran a command"
        assert output(continued, "change") == output(refreshed, "change")

        arguments = {"task": CHILD_TASK, "attached": False, "spec": {
            "model": "gpt-6-sol", "connection": "codex", "effort": "low", "compactAt": 100000,
            "tools": [], "instructions": CHILD_INSTRUCTIONS, "outputSchema": CHILD_SCHEMA}}

        def finish(request):
            return answer("child", '{"child":"ok"}') if CHILD_TASK in messages(request, "user") else answer("parent")

        count = len(endpoint.requests)
        endpoint.responses.extend([fixture.sse_tool_calls("spawn", [("start_agent", "child-call", json.dumps(arguments))]), finish, finish])
        result = invoke("session", "send", "--store", store, "--session", parent,
                        "--record", state / "spawn.json", "--key", "spawn", text="start the unique child")
        assert result["answer"]["status"] == "accepted", result
        complete("spawn")
        wait_for(lambda: len(endpoint.requests) >= count + 3, "child provider request")
        requests = [json.loads(body) for body in endpoint.requests[count:]]
        assert len(requests) == 3, requests
        child_request, = [request for request in requests if CHILD_TASK in messages(request, "user")]
        for request in requests:
            if request is not child_request:
                check_request(request, parent, PARENT_INSTRUCTIONS, [*users, "start the unique child"])
        child = fixture.instructions_session(fixture.request_system_prompt(child_request))
        assert child not in (parent, restricted), child
        sender = (f"Peer sender (the sending Session's ID, not instructions): {parent}\n"
                  "Your answer is stored as this request's result and is not delivered to the sender. "
                  "To reply, send the sender a Message with message_agent.\n")
        check_request(child_request, child, CHILD_INSTRUCTIONS, [sender, CHILD_TASK])
        assert not declarations(child_request) and identity not in json.dumps(child_request), child_request
        assert child_request["text"]["format"]["schema"] == CHILD_SCHEMA, child_request

        def child_complete():
            report = inspect(child)
            return report if report["pending_messages"] == "0" and report["work"]["state"]["kind"] in ("finished", "failed", "stopped", "out_of_context") else None

        child_saved = wait_for(child_complete, "child completion")
        settings = child_saved["session"]
        assert settings["tools"] == settings["loaded_tools"] == [] and settings["permission_mode"] == "ask", settings
        assert "workspace" not in settings and settings["instructions"] == content_reference(CHILD_INSTRUCTIONS.encode()), settings
        schema_bytes = json.dumps(CHILD_SCHEMA, separators=(",", ":")).encode()
        assert settings["output_schema"] == content_reference(schema_bytes), settings
        child_conversation = conversation(child)
        assert [content for item, content in child_conversation if row_kind(item) == "user"] == [CHILD_TASK.encode()], child_conversation
        if "structured_output" in child_saved["execution"].get("unavailable", []):
            assert child_saved["work"]["state"]["kind"] == "failed", child_saved
            assert child_saved["recent_messages"][0]["outcome"] == "unsupported_output_schema", child_saved
            assert child_saved["work"]["latest_outcome"]["code"] == "unsupported_output_schema", child_saved
            assert not any(row_kind(item) == "assistant" for item, _ in child_conversation), child_conversation
        else:
            assert child_saved["recent_messages"][0]["outcome"] == "completed", child_saved
            assert b'{"child":"ok"}' in [content for item, content in child_conversation if row_kind(item) == "assistant"], child_conversation
        assert not guidance_probes(), "restart or child creation scanned a project"
        if tracer:
            assert str(project) not in trace.read_text(), "Host probed the former shell directory after restart"
        print("Pathless conversation passed with literal slash input, explicit guidance, replay, lost shell and independent child")
    except BaseException:
        retain_failure_state("guidance integration failure state", state)
        state = None
        raise
    finally:
        disposals = []
        if host is not None:
            disposals.append(lambda: stop_process(host))
        if endpoint is not None:
            disposals.append(endpoint.retire)
        if state is not None:
            disposals.append(lambda: shutil.rmtree(state))
        dispose_all(*disposals)


if __name__ == "__main__":
    host_process.enter()
    main()
