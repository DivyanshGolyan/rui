import base64
from collections import Counter
import os
import shlex
import sqlite3
import subprocess
import sys

from host_process import dispose_all, HostDiagnostics, PauseGate
import model_fixture as fixture
import os_semantics


def assert_cleanup_population(diagnostics, *, actions, models, inspection_limit, setups=()):
    def owners(phase):
        return Counter((r.get("turn"), r.get("operation"), r.get("attempt"), r.get("action"))
                       for r in diagnostics.matching(phase))

    started = owners("cleanup_started")
    assert all(count == 1 for count in started.values()), started
    assert Counter(owner[3] for owner in started) == Counter(map(str, actions)), started
    completed = owners("cleanup_completed")
    assert all(count == 1 for count in completed.values()), completed
    action_completions = Counter(owner for owner in completed if owner[3] is not None)
    setup_completions = Counter(("1", "1", None, str(action)) for action in setups)
    assert action_completions == started + setup_completions, diagnostics.records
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


def configure(state, store, key, permission="ask"):
    result = fixture.command(
        "session", "configure",
        "--store",
        store,
        "--record",
        state / f"{key}.json",
        "--key",
        key,
        "--connection",
        "codex",
        "--model",
        "gpt-6-sol",
        "--tools",
        "shell",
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


def allow_open(state, store, name, session, *, deadline=None):
    setup = fixture.wait_for(lambda: action_for(store, session), f"{name} open", deadline=deadline)
    assert setup["authorization"] == "pending", setup
    allow(state, store, f"{name}-open-allow", session, setup["action"])

    def next_action():
        action = action_for(store, session)
        if action and action["action"] != setup["action"]:
            assert action["authorization"] == "pending", action
            return action

    return fixture.wait_for(next_action, f"{name} run", deadline=deadline)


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


def run_action(store, session):
    report = fixture.command(
        "session", "inspect", "--store", store, "--session", session, "--profile", "full"
    )
    actions = report["full"]["actions"]
    if len(actions) < 2:
        return None
    setup, run = actions
    assert setup["resolution"] == "succeeded", setup
    return run


def resolution(store, session):
    action = run_action(store, session)
    return action["resolution"] if action else None


def result_text(store, session):
    action = run_action(store, session)
    assert action and action["resolution"] is not None, action
    return action["result"]["text"]


def add_proposal(responses, name, command, *, directory, timeout_ms=None, stdin=None):
    options = {"description": f"Run {name} command"}
    if timeout_ms is not None:
        options["timeout_ms"] = timeout_ms
    if stdin is not None:
        options["stdin"] = stdin
    setup = fixture.shell_open(f"{name}-open", directory)

    def run(request):
        call = fixture.shell_run(f"{name}-call", fixture.shell_id(request, setup[1]), command, **options)
        return fixture.sse_tool_calls(f"{name}-calls", [call])

    responses.append(fixture.sse_tool_calls(f"{name}-setup", [setup]))
    responses.append(run)


def add_exchange(responses, name, command, *, directory, answer="continued", timeout_ms=None, stdin=None):
    add_proposal(responses, name, command, directory=directory, timeout_ms=timeout_ms, stdin=stdin)
    responses.append(fixture.sse_answer(f"{name}-answer", f"{name}-reasoning", f"{name}-message", answer)[0])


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


def stage_action(state, store, name, command, stdin=None):
    responses = []
    add_exchange(responses, name, command, directory=state, stdin=stdin)
    endpoint = fixture.SuccessEndpoint(responses)
    host = None
    try:
        endpoint.start()
        host = fixture.start_host(store, f"http://127.0.0.1:{endpoint.server_port}/responses")
        session = configure(state, store, f"{name}-config")
        fixture.message(state, store, f"{name}-message", session, "execute")
        action = allow_open(state, store, name, session)
        fixture.wait_for(
            lambda: execution_idle(store, session),
            f"{name} Action creation cleanup",
        )
        return session, action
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
                     directory=self._state, answer=f"{self._name} completed", stdin="x")
        self.pause = self._host = None
        self.endpoint = fixture.SuccessEndpoint(responses)
        try:
            self.endpoint.start()
            self._url = f"http://127.0.0.1:{self.endpoint.server_port}/responses"
            self.pause = PauseGate(self._transition, action=2)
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
