#!/usr/bin/env python3

import json
import os
import pathlib
import signal
import sys
import tempfile
import threading

import bash_fixture as bash
import model_fixture as fixture
import human_cli_fixture as human
import host_process
import os_semantics
from terminal_process import terminal_process


RUI = pathlib.Path(sys.argv[1]).resolve()
fixture.RUI = RUI


def assert_continuation(endpoint, name, result, stdin="x"):
    assert len(endpoint.requests) == 3, endpoint.requests
    first, opened, continuation = map(json.loads, endpoint.requests)
    assert [item["content"][0]["text"] for item in first["input"] if item.get("role") == "user"] == ["run"]
    calls = [item for item in continuation["input"] if item.get("type") == "function_call"]
    assert [call["call_id"] for call in calls] == [f"{name}-open", f"{name}-call"], calls
    run = json.loads(calls[1]["arguments"])
    assert run["operation"] == "run" and run["id"] == fixture.shell_id(opened, f"{name}-open"), calls
    assert run["stdin"] == stdin, "recovery changed the canonical input"
    outputs = [item for item in continuation["input"] if item.get("type") == "function_call_output"]
    setup, = [item for item in opened["input"] if item.get("type") == "function_call_output"]
    assert outputs == [setup, {"type": "function_call_output", "call_id": f"{name}-call", "output": result}], outputs
    assert [item["content"][0]["text"] for item in continuation["input"] if item.get("role") == "user"] == ["run"]


def prove_failed_recovery_setup(state):
    root = state / "refused"
    root.mkdir(mode=0o700)
    case = bash.RecoveryCase(root, "refused", "action.attempt_committed")
    record = root / f"{case.message_key}.json"
    record.mkdir()
    descriptors = len(os_semantics.open_descriptor_names(os.getpid()))
    destination = os.environ.pop("RUI_FAILURE_ARTIFACTS", None)
    try:
        with case:
            raise RuntimeError("Bash submission accepted a directory as a request record")
    except AssertionError as error:
        if getattr(error, "__notes__", None):
            raise
        assert str(record) in str(error), error
    finally:
        if destination is not None:
            os.environ["RUI_FAILURE_ARTIFACTS"] = destination
    assert not host_process.host_waits(), "refused submission left a live Host"
    assert case.endpoint.retired, "refused submission left the endpoint running"
    assert len(os_semantics.open_descriptor_names(os.getpid())) == descriptors, "recovery leaked descriptors"


def prove_lost_bash_permit_becomes_indeterminate(state):
    with bash.RecoveryCase(state, "attempt-before-launch", "action.attempt_committed") as case:
        case.pause.wait(action=2)
        crash = case.crash()
        assert crash["returncode"] == -signal.SIGKILL and not case.marker.exists(), crash
        case.restart()
        fixture.wait_for(lambda: bash.resolution(case.store, case.session) == "indeterminate", "indeterminate Action")
        result = bash.result_text(case.store, case.session)
        fixture.wait_for(lambda: fixture.completed_observation(case.store, case.message_key), "continuation")
        assert not case.marker.exists()
        assert_continuation(case.endpoint, "attempt-before-launch", result)


def prove_effect_without_result_becomes_indeterminate(state):
    with bash.RecoveryCase(state, "effect-before-result", "action.result_ready") as case:
        case.pause.wait(action=2)
        assert case.marker.read_text() == "x"
        crash = case.crash()
        assert crash["returncode"] == -signal.SIGKILL, crash
        continuation_release = threading.Event()
        case.endpoint.responses[0] = (case.endpoint.responses[0], continuation_release)
        try:
            case.restart()
            fixture.wait_for(lambda: bash.resolution(case.store, case.session) == "indeterminate", "indeterminate effect")
            result = bash.result_text(case.store, case.session)
            home = state / "effect-before-result-home"
            home.mkdir()
            with terminal_process([str(RUI), "session", "resume", "--store", str(case.store), "--", case.session],
                env={**os.environ, "HOME": str(home)},
            ) as (entered, master):
                human.read_terminal(master)
                info = human.chat_info_frame(master)
                assert "Model" in info and "Allowed tools" in info, info
                report = json.loads(human.run(home, "session", "inspect", "--store", case.store,
                                             "--session", case.session, "--profile", "full"))
                setup, action = report["full"]["actions"]
                assert setup["action"] == "1" and setup["resolution"] == "succeeded", setup
                assert action["action"] == "2" and action["resolution"] == "indeterminate", action
                assert action["result"]["text"] == result, action
                assert bash.resolution(case.store, case.session) == "indeterminate"
                human.terminal_step(master, "\x03", "Your chats keep working while you are away.")
                assert entered.wait(timeout=5) == 0
        finally:
            continuation_release.set()
        fixture.wait_for(lambda: fixture.completed_observation(case.store, case.message_key), "continuation")
        assert case.marker.read_text() == "x"
        assert_continuation(case.endpoint, "effect-before-result", result)


def prove_committed_bash_result_survives_restart(state):
    with bash.RecoveryCase(state, "result-after-commit", "action.result_committed") as case:
        case.pause.wait(action=2)
        original_result = bash.result_text(case.store, case.session)
        assert case.marker.read_text() == "x" and bash.resolution(case.store, case.session) == "succeeded"
        crash = case.crash()
        assert crash["returncode"] == -signal.SIGKILL, crash
        case.restart()
        fixture.wait_for(lambda: fixture.completed_observation(case.store, case.message_key), "continuation")
        result = bash.result_text(case.store, case.session)
        assert result == original_result
        assert fixture.read_result(case.store, case.message_key) == b"result-after-commit completed"
        assert bash.resolution(case.store, case.session) == "succeeded" and case.marker.read_text() == "x"
        assert_continuation(case.endpoint, "result-after-commit", result)


def main():
    state = pathlib.Path(tempfile.mkdtemp(prefix="rui-bash-recovery."))
    prove_failed_recovery_setup(state)
    prove_lost_bash_permit_becomes_indeterminate(state)
    prove_effect_without_result_becomes_indeterminate(state)
    prove_committed_bash_result_survives_restart(state)
    print(json.dumps({"bash_recovery": "passed"}, sort_keys=True))


if __name__ == "__main__":
    host_process.enter()
    main()
