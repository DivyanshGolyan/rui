import base64
from collections import Counter
import json
import os
import shlex
import sqlite3
import subprocess
import sys
from typing import NamedTuple

from host_process import dispose_all, HostDiagnostics, PauseGate
import model_fixture as fixture
import os_semantics


def assert_cleanup_population(diagnostics, *, actions, models, inspection_limit):
    def owners(phase):
        return Counter((r.get("turn"), r.get("operation"), r.get("attempt"), r.get("action"))
                       for r in diagnostics.matching(phase))

    started = owners("cleanup_started")
    assert all(count == 1 for count in started.values()), started
    assert Counter(owner[3] for owner in started) == Counter(map(str, actions)), started
    completed = owners("cleanup_completed")
    assert all(count == 1 for count in completed.values()), completed
    assert Counter({owner: count for owner, count in completed.items() if owner[3] is not None}) == started, diagnostics.records
    assert sum(1 for owner in completed if owner[3] is None) == models, completed
    assert owners("cleanup_release_observed") == started, diagnostics.records
    inspections = diagnostics.matching("inspection_captured")
    assert len(inspections) <= inspection_limit, inspections
    assert len(diagnostics.records) == sum(started.values()) * 2 + sum(completed.values()) + len(inspections), diagnostics.records


def detached_shell(command):
    encoded = base64.b64encode(command.encode()).decode()
    program = (
        "import base64,os,sys;"
        "os.setsid();"
        "os.execl('/bin/sh','sh','-c',base64.b64decode(sys.argv[1]).decode())"
    )
    return " ".join(
        (shlex.quote(sys.executable), "-c", shlex.quote(program), shlex.quote(encoded))
    )


def start_detached_shell(command, ready_path):
    ready = shlex.quote(str(ready_path))
    return f"{detached_shell(command)} & while [ ! -s {ready} ]; do :; done"


def publish_pid(path, value="$$"):
    temporary = shlex.quote(str(path.with_suffix(".tmp")))
    return (
        f'printf "%s" "{value}" > {temporary} && '
        f"mv {temporary} {shlex.quote(str(path))}"
    )


def configure(state, store, key, permission="ask", workspace=None):
    workspace = fixture.fixture_workspace() if workspace is None else workspace
    result = fixture.command(
        "session", "configure",
        "--store",
        store,
        "--record",
        state / f"{key}.json",
        "--key",
        key,
        "--workspace",
        workspace,
        "--connection",
        "codex",
        "--model",
        "gpt-6-sol",
        "--tools",
        "bash",
        "--permission-mode",
        permission,
    )
    assert result["answer"]["status"] == "accepted", result
    session = result["context"]["session"]
    assert len(session) == 6 and all(c in "0123456789abcdefghjkmnpqrstvwxyz" for c in session), result
    assert result["answer"]["created"] is True, result
    return session


def actions_for(store, session, count):
    report = fixture.command("session", "inspect", "--store", store, "--session", session)
    unresolved = report["actions"]["unresolved"]
    return unresolved if len(unresolved) == count else None


def action_for(store, session):
    actions = actions_for(store, session, 1)
    return actions[0] if actions is not None else None


def allow(state, store, key, session, action):
    result = fixture.command(
        "action", "allow",
        "--store",
        store,
        "--record",
        state / f"{key}.json",
        "--key",
        key,
        "--session",
        session,
        "--action",
        action,
    )
    assert result["answer"]["status"] == "accepted", result
    return result


def rows(store, sql, parameters=()):
    database = sqlite3.connect(store / "rui.sqlite3")
    try:
        return database.execute(sql, parameters).fetchall()
    finally:
        database.close()


def process_resources(process):
    memory = os_semantics.process_memory(process.pid)
    if memory is None:
        return {"process_resources": "unavailable"}
    status = {{"rss_kib": "VmRSS", "peak_kib": "VmHWM"}[field]: kib * 1024 for field, kib in memory.items()}
    status["descriptors"] = len(os_semantics.descriptor_links(process.pid))
    return status


def execution_custody_idle(store, session):
    report = fixture.command("session", "inspect", "--store", store, "--session", session)
    return report if report["execution"]["custody_occupied"] == "0" else None


def process_exists(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def resolution(store, session):
    report = fixture.command(
        "session", "inspect", "--store", store, "--session", session, "--profile", "full"
    )
    actions = report["full"]["actions"]
    return actions[0]["resolution"] if len(actions) == 1 else None


def result_text(store, session):
    report = fixture.command(
        "session", "inspect", "--store", store, "--session", session, "--profile", "full"
    )
    actions = report["full"]["actions"]
    assert len(actions) == 1 and actions[0]["resolution"] is not None, report
    return actions[0]["result"]["text"]


def bash_proposal(response_id, call_id, arguments):
    return fixture.sse_tool_calls(response_id, [("bash", call_id, arguments)])


def pending_command_id(store, session, pending, call_id, arguments):
    assert pending["authorization"] == "pending", pending
    action = pending["action"]
    assert fixture.read_action(store, session, action, "call-id") == call_id.encode(), call_id
    assert fixture.read_action(store, session, action, "arguments") == arguments.encode(), call_id
    return action


def wait_for_pending_command(store, session, call_id, arguments):
    pending = fixture.wait_for(lambda: action_for(store, session), f"{call_id} Action")
    return pending_command_id(store, session, pending, call_id, arguments)


def assert_command_replay(request, call_id, arguments, result):
    items = [item for item in request["input"] if item.get("type") in ("function_call", "function_call_output")]
    assert [(item["type"], item["call_id"]) for item in items] == [
        ("function_call", call_id), ("function_call_output", call_id),
    ], call_id
    call, output = items
    assert call["name"] == "bash" and call["arguments"] == arguments, (call_id, "continuation changed canonical input")
    assert output["output"] == result, (call_id, "continuation changed the saved result")


def add_proposal(responses, name, command, *, timeout_ms=None, stdin=None):
    arguments = {"cmd": command, "timeout_ms": timeout_ms, "description": f"Run {name} command"}
    if stdin is not None:
        arguments["stdin"] = stdin
    descriptor = json.dumps(arguments, separators=(",", ":"))
    responses.append(bash_proposal(f"{name}-calls", f"{name}-call", descriptor))
    return descriptor


def add_exchange(responses, name, command, answer="continued", timeout_ms=None, stdin=None):
    descriptor = add_proposal(responses, name, command, timeout_ms=timeout_ms, stdin=stdin)
    responses.append(fixture.sse_answer(f"{name}-answer", f"{name}-reasoning", f"{name}-message", answer)[0])
    return descriptor


def source_revision():
    try:
        result = subprocess.run(
            ["git", "describe", "--always", "--dirty"],
            cwd=fixture.ROOT,
            text=True,
            capture_output=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return "unavailable-source-export"
    return result.stdout.strip() if result.returncode == 0 else "unavailable-source-export"


def dispose_owner_case(host, endpoint):
    dispose_all(
        lambda: fixture.stop_host(host) if host is not None else None,
        lambda: endpoint.retire() if endpoint is not None else None,
    )


def execution_idle(store, session, retained_bytes=0):
    report = fixture.command("session", "inspect", "--store", store, "--session", session)
    execution = report["execution"]
    return report if execution["custody_occupied"] == "0" and execution["scratch_used_bytes"] == str(retained_bytes) else None


class PendingCommand(NamedTuple):
    name: str
    session: str
    action: str
    arguments: str


def propose_command(state, store, endpoint, name, command, stdin=None):
    with endpoint.lock:
        before = len(endpoint.requests)
        arguments = add_proposal(endpoint.responses, name, command, stdin=stdin)
    session = configure(state, store, f"{name}-config")
    fixture.message(state, store, f"{name}-message", session, "execute")
    action = wait_for_pending_command(store, session, f"{name}-call", arguments)
    fixture.wait_for(lambda: execution_idle(store, session), f"{name} Action creation cleanup")
    assert len(endpoint.requests) == before + 1, name
    return PendingCommand(name, session, action, arguments)


def stage_action(state, store, name, command, stdin=None):
    endpoint = fixture.SuccessEndpoint([])
    host = None
    try:
        endpoint.start()
        host = fixture.start_host(store, f"http://127.0.0.1:{endpoint.server_port}/responses")
        return propose_command(state, store, endpoint, name, command, stdin)
    finally:
        dispose_owner_case(host, endpoint)


class RecoveryCase:
    def __init__(self, state, name, transition):
        self._state = state
        self._name = name
        self._transition = transition
        self.store = state / f"{name}-store"
        self.marker = state / f"{name}-effect"
        self.message_key = f"{name}-message"

    def __enter__(self):
        responses = []
        add_exchange(responses, self._name, f"cat >> {shlex.quote(str(self.marker))}",
                     answer=f"{self._name} completed", stdin="x")
        self.pause = self._host = None
        self.endpoint = fixture.SuccessEndpoint(responses)
        try:
            self.endpoint.start()
            self._url = f"http://127.0.0.1:{self.endpoint.server_port}/responses"
            self.pause = PauseGate(self._transition)
            self._host = fixture.start_host(
                self.store, self._url, "--test-phase-trace", observations="recovery", pause=self.pause,
            )
            self._diagnostics = HostDiagnostics(self._host)
            self.session = configure(self._state, self.store, f"{self._name}-configure", permission="bypass")
            fixture.message(self._state, self.store, self.message_key, self.session, "run")
            return self
        except BaseException:
            self._close()
            raise

    def crash(self):
        receipt = fixture.crash_host(self._host, self._state, f"{self._name}-crash", self._diagnostics)
        self._host = None
        return receipt

    def restart(self):
        assert self._host is None, "crash the original Host before starting its replacement"
        self._host = fixture.start_host(self.store, self._url)

    def _close(self):
        dispose_all(
            lambda: fixture.stop_host(self._host) if self._host is not None else None,
            lambda: self.pause.close() if self.pause is not None else None,
            self.endpoint.retire,
        )

    def __exit__(self, *exc):
        self._close()
