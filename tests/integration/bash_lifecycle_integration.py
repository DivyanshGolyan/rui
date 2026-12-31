#!/usr/bin/env python3
import json
import os
import select
import shlex
import shutil
import signal
import os_semantics
import subprocess
import sys
import tempfile

import bash_fixture
import model_fixture as fixture
import host_process
from host_process import canonical_fixture_root, is_peer_disconnect, retain_failure_state


def prove_pid_publication(root):
    state = root / "PID publication"
    state.mkdir(mode=0o700)
    path = state / "bash-pid"
    command = (
        "printf() { builtin printf r >&2; "
        "IFS= read -r release || return; builtin printf \"$@\"; }; "
        f"{bash_fixture.publish_pid(path)}; status=$?; exit \"$status\""
    )
    child = subprocess.Popen(
        ["bash", "-c", command],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    try:
        fixture.wait_for(
            lambda: select.select([child.stderr], [], [], 0)[0],
            "PID publisher entered redirected printf",
        )
        assert child.stderr.read(1) == b"r"
        assert not path.exists(), "PID identity visible before printf completed"
        _, stderr = child.communicate(b"release\n", timeout=8)
        assert child.returncode == 0, stderr
        assert path.read_text() == str(child.pid), "incomplete published PID"
        assert int(path.read_text()) == child.pid
    finally:
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=8)

    for shell in ("bash", "sh"):
        for value in ("$$", "$!", "$child"):
            path.unlink()
            setup = "" if value == "$$" else 'true & child=$!; wait "$child"; printf "%s" "$child" >&2; '
            child = subprocess.Popen(
                [shell, "-c", f"{setup}{bash_fixture.publish_pid(path, value)}; status=$?; exit \"$status\""],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                _, stderr = child.communicate(timeout=8)
                assert child.returncode == 0, stderr
                expected = child.pid if value == "$$" else int(stderr)
                if value != "$$":
                    assert expected != child.pid, "background identity was not distinct"
                assert path.read_text() == str(expected)
                assert int(path.read_text()) == expected
                assert list(state.iterdir()) == [path], "unreleased publication temporary"
            finally:
                if child.poll() is None:
                    child.kill()
                child.communicate(timeout=8)
    print(json.dumps({"bash_pid_publication": "passed"}, sort_keys=True))


def endpoint_for(state, name, command, stdin=None, timeout_ms=None):
    responses = []
    bash_fixture.add_exchange(responses, name, command, directory=state, stdin=stdin, timeout_ms=timeout_ms)
    endpoint = fixture.SuccessEndpoint(responses)
    endpoint.start()
    return endpoint, f"http://127.0.0.1:{endpoint.server_port}/responses"


def admit(state, store, endpoint_url, name, fault=None, gated=False):
    arguments = ["--fault", fault] if fault is not None else []
    if gated:
        arguments += ["--fault", "bash-fault-gated"]
    host = fixture.start_host(store, endpoint_url, *arguments)
    try:
        if gated:
            (store / "scratch" / "bash-fault-gate").write_text("blocked")
        session = bash_fixture.configure(state, store, f"{name}-config")
        fixture.message(state, store, f"{name}-message", session, "execute")
        action = bash_fixture.allow_open(state, store, name, session)
        bash_fixture.allow(state, store, f"{name}-allow", session, action["action"])
        return host, session
    except BaseException:
        host_process.dispose_all(lambda: fixture.stop_host(host))
        raise


def prove_failed_admission(root):
    state = root / "refused"
    state.mkdir(mode=0o700)
    record = state / "refused-allow.json"
    record.mkdir()
    endpoint, url = endpoint_for(state, "refused", "true")
    try:
        host, _ = admit(state, state / "store", url, "refused")
    except AssertionError as error:
        if getattr(error, "__notes__", None):
            raise
        assert str(record) in str(error), error
        assert not host_process.host_waits(), "refused approval left a live Host"
        assert endpoint.thread.is_alive(), "admission retired its caller's endpoint"
    else:
        fixture.stop_host(host)
        raise AssertionError("Bash approval accepted a directory as a request record")
    finally:
        endpoint.retire()


def control_closed_while_host_alive(host, store, session):
    assert host.poll() is None, host.returncode
    try:
        fixture.command("session", "inspect", "--store", store, "--session", session)
    except AssertionError as error:
        return "command returned 5, wanted 0:" in str(error) and "[host_stopping]" in str(error)
    return False


def competing_host_is_rejected(store):
    completed = subprocess.run(
        [str(fixture.RUI), "host", "serve", "--store", str(store), "--test-call-ceiling", "1", "--set", "providers={}"],
        check=False,
        capture_output=True,
        text=True,
        timeout=5,
    )
    assert completed.returncode == 6, completed.stdout
    assert "[store_locked]" in completed.stderr, completed.stderr


def hold_incomplete_connection(host, store, session):
    canonical = str(store.resolve())
    socket_path = host.rui_ready_fields["socket"]
    request = {
        "version": host_process.WIRE_VERSION,
        "kind": "configure",
        "store": canonical,
        "key": "shutdown-drain",
        "session": session,
        "configuration": {},
    }
    body = (
        json.dumps(request)[:-2]
        + '"instructions":"'
    ).encode() + b"x" * 32768
    connection = os_semantics.unix_stream()
    connection.settimeout(5)
    connection.connect(socket_path)
    connection.sendall(
        b"POST /v1/configure HTTP/1.1\r\n"
        b"Host: local\r\n"
        b"Content-Type: application/json\r\n"
        b"Content-Length: 1000000\r\n"
        b"X-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\n\r\n"
        + body
    )
    fixture.wait_for(
        lambda: list((store / "scratch").glob("request-*-*.tmp")),
        "incomplete upload acquired ingress scratch",
    )
    return connection


def prove_faulted_cleanup_cuts_off_pipe(root, fault, reason):
    name = f"lifecycle-{fault}-tail"
    state = root / name
    state.mkdir(mode=0o700)
    store = state / "store"
    detached_pid_path = state / "detached-pid"
    writer_ready = state / "writer-ready"
    writer_outcome = state / "writer-outcome"
    writer_script = state / "writer.py"
    writer_script.write_text(
        """import os
import pathlib
import select
import signal
import sys

pid_path, ready_path, outcome_path = map(pathlib.Path, sys.argv[1:])


def publish(path, value):
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(value)
    os.replace(temporary, path)


signal.signal(signal.SIGPIPE, signal.SIG_IGN)
publish(pid_path, str(os.getpid()))
poller = select.poll()
poller.register(1, select.POLLERR | select.POLLHUP)
publish(ready_path, 'ready')
events = poller.poll(15000)
if not events:
    publish(outcome_path, 'open')
else:
    try:
        os.write(1, b'late-output')
    except BrokenPipeError:
        publish(outcome_path, 'closed')
    else:
        publish(outcome_path, 'accepted')
"""
    )
    writer_command = " ".join(
        shlex.quote(str(value))
        for value in (
            sys.executable,
            writer_script,
            detached_pid_path,
            writer_ready,
            writer_outcome,
        )
    )
    leader_path = state / "leader-pid"
    command = "; ".join((bash_fixture.publish_pid(leader_path),
                         bash_fixture.start_detached_shell(writer_command, writer_ready),
                         "exec sleep 30"))
    endpoint, endpoint_url = endpoint_for(
        state, name, command, timeout_ms=2000 if reason == "timed_out" else None,
    )
    host = None
    detached_pid = None
    try:
        host, session = admit(
            state,
            store,
            endpoint_url,
            name,
            f"bash-{fault}",
            gated=True,
        )
        action = bash_fixture.action_for(store, session)["action"]
        fixture.wait_for(writer_ready.exists, f"{fault} writer readiness")
        detached_pid = int(detached_pid_path.read_text())
        leader = int(leader_path.read_text())
        if reason == "stopped":
            reply = fixture.command("action", "stop", "--store", store, "--session", session,
                                    "--action", action, "--key", f"{name}-stop",
                                    "--record", state / "stop.json")
            assert reply["answer"]["status"] == "accepted", reply
        fixture.wait_for(
            lambda: control_closed_while_host_alive(host, store, session),
            f"{fault} tail entered blocked shutdown",
            timeout=12,
        )
        fixture.wait_for(
            writer_outcome.exists,
            f"{fault} finite-tail pipe closure",
            timeout=12,
        )
        assert writer_outcome.read_text() == "closed", writer_outcome.read_text()
        (store / "scratch" / "bash-fault-gate").unlink()
        fixture.wait_for(
            lambda: host.poll() is not None,
            f"{fault} original owner retirement",
            timeout=12,
        )
        _, stderr = host.communicate(timeout=5)
        phase = "reaping" if fault == "reap-watchdog" else "checking_group"
        diagnostics = [line for line in stderr.decode().splitlines() if "Bash cleanup unconfirmed" in line]
        expected = (f"rui: Bash cleanup unconfirmed action={action} original_pid={leader} "
                    f"original_pgid={leader} reason={reason} phase={phase} signal_failed=")
        assert len(diagnostics) == 1 and diagnostics[0] in (expected + "true", expected + "false"), diagnostics
        host = None
        assert bash_fixture.rows(
            store,
            "SELECT resolution_code FROM action_operation WHERE session_ref=? ORDER BY action_id",
            (session,),
        ) == [("succeeded",), (None,)]
        assert not list((store / "scratch").glob("bash-*.tmp"))
    finally:
        if host is not None:
            fixture.stop_host(host)
        if detached_pid is not None and bash_fixture.process_exists(detached_pid):
            os.kill(detached_pid, signal.SIGKILL)
        endpoint.retire()


def natural_exit_signaling(root, inherited_ignore=False):
    name = "inherited-sigchld" if inherited_ignore else "natural-exit-signaling"
    state = root / name
    state.mkdir(mode=0o700)
    store = state / "store"
    endpoint, endpoint_url = endpoint_for(state, name, "printf finished")
    host = None
    try:
        args = fixture.host_arguments(store, endpoint_url)
        if inherited_ignore:
            args = [sys.executable, "-c",
                    "import os,signal,sys; signal.signal(signal.SIGCHLD,signal.SIG_IGN); "
                    "os.execv(sys.argv[1],sys.argv[1:])", *args]
        host, _ = fixture.start_ready_process(args, required_fields={"execution": "enabled"})
        session = bash_fixture.configure(state, store, f"{name}-config")
        fixture.message(state, store, f"{name}-message", session, "execute")
        action = bash_fixture.allow_open(state, store, name, session)
        bash_fixture.allow(state, store, f"{name}-allow", session, action["action"])
        fixture.wait_for(
            lambda: fixture.completed_observation(store, f"{name}-message"),
            "natural exit continuation",
        )
        result = bash_fixture.result_text(store, session)
        assert result == "Bash succeeded. Exit code: 0.\nstdout:\nfinished", result
        request = json.loads(endpoint.requests[-1])
        outputs = [item["output"] for item in request["input"] if item.get("type") == "function_call_output"]
        assert len(outputs) == 2 and json.loads(outputs[0])["directory"] == str(state), outputs
        assert outputs[1] == result, outputs
        fixture.wait_for(lambda: bash_fixture.execution_custody_idle(store, session), "natural exit retirement")
    finally:
        if host is not None:
            fixture.stop_host(host)
        endpoint.retire()


def main():
    root = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-bash-lifecycle."))
    completed = False
    try:
        prove_pid_publication(root)
        if sys.argv[2:] == ["--pid-publication-only"]:
            completed = True
            return
        prove_failed_admission(root)
        natural_exit_signaling(root)
        natural_exit_signaling(root, inherited_ignore=True)
        name = "lifecycle-observe"
        state = root / name
        state.mkdir(mode=0o700)
        store = state / "store"
        bash_pid_path = state / "bash-pid"
        endpoint, endpoint_url = endpoint_for(
            state,
            name,
            f"{bash_fixture.publish_pid(bash_pid_path)} && trap '' TERM && sleep 30",
            stdin="x" * 122880,
        )
        host = None
        try:
            host, session = admit(state, store, endpoint_url, name, "bash-observe")
            fixture.wait_for(bash_pid_path.exists, "observe-fault Bash identity")
            bash_pid = int(bash_pid_path.read_text())
            fixture.wait_for(
                lambda: host.poll() is not None,
                "observe fault forced retirement shutdown",
                timeout=12,
            )
            host.communicate(timeout=5)
            host = None
            assert not bash_fixture.process_exists(bash_pid)
            assert bash_fixture.rows(
                store,
                "SELECT resolution_code FROM action_operation WHERE session_ref=? ORDER BY action_id",
                (session,),
            ) == [("succeeded",), (None,)]
            assert not list((store / "scratch").glob("bash-*.tmp"))
            host = fixture.start_host(store, endpoint_url)
            fixture.wait_for(
                lambda: bash_fixture.resolution(store, session) == "indeterminate",
                "observe fault indeterminate recovery",
                interval=0.5,
            )
            fixture.wait_for(
                lambda: fixture.completed_observation(store, f"{name}-message"),
                "observe fault recovery continuation",
            )
        finally:
            if host is not None:
                fixture.stop_host(host)
            endpoint.retire()

        name = "lifecycle-store-lease-drain"
        state = root / name
        state.mkdir(mode=0o700)
        store = state / "store"
        bash_pid_path = state / "bash-pid"
        command_release = state / "command-release"
        endpoint, endpoint_url = endpoint_for(
            state,
            name,
            f"{bash_fixture.publish_pid(bash_pid_path)} && "
            f"while [ ! -e {command_release} ]; do sleep 0.01; done",
        )
        host = None
        draining = None
        try:
            host, session = admit(
                state,
                store,
                endpoint_url,
                name,
                "bash-reap",
                gated=True,
            )
            fixture.wait_for(bash_pid_path.exists, "lease witness Bash identity")
            bash_pid = int(bash_pid_path.read_text())
            draining = hold_incomplete_connection(host, store, session)
            command_release.touch()
            fixture.wait_for(
                lambda: control_closed_while_host_alive(host, store, session),
                "lease witness entered effect-aware shutdown",
                timeout=12,
            )
            try:
                assert draining.recv(1) == b"", "unhanded upload produced a reply"
            except OSError as error:
                if not is_peer_disconnect(error):
                    raise
            fixture.wait_for(
                lambda: not list((store / "scratch").glob("request-*-*.tmp")),
                "unhanded upload released ingress scratch while Bash cleanup is held",
            )
            assert host.poll() is None
            competing_host_is_rejected(store)

            (store / "scratch" / "bash-fault-gate").unlink()
            fixture.wait_for(
                lambda: not bash_fixture.process_exists(bash_pid),
                "lease witness process retirement",
                timeout=12,
            )
            fixture.wait_for(
                lambda: not list((store / "scratch").glob("bash-*.tmp")),
                "lease witness production cleanup",
                timeout=12,
            )
            fixture.wait_for(
                lambda: host.poll() is not None,
                "lease witness orderly shutdown with unhanded peer still open",
                timeout=12,
            )
            host.communicate(timeout=5)
            assert host.returncode == 1, host.returncode
            host = None

            host = fixture.start_host(store, endpoint_url)
            observation = fixture.command("request", "inspect", "--store", store,
                                          "--key", "shutdown-drain")["observation"]
            assert observation["status"] == "absent", observation
            fixture.wait_for(
                lambda: bash_fixture.resolution(store, session) == "indeterminate",
                "lease witness fresh Host acquisition and recovery",
                interval=0.5,
            )
        finally:
            if draining is not None:
                draining.close()
            if host is not None:
                fixture.stop_host(host)
            endpoint.retire()

        for fault in (
            "reap",
            "reap-watchdog",
            "group-probe",
            "cleanup-watchdog",
        ):
            name = f"lifecycle-{fault}"
            state = root / name
            state.mkdir(mode=0o700)
            store = state / "store"
            launch_counter = state / "launch-counter"
            endpoint, endpoint_url = endpoint_for(state, name, f"printf x >> {launch_counter}")
            host = None
            try:
                host, session = admit(state, store, endpoint_url, name, f"bash-{fault}", gated=True)
                fixture.wait_for(
                    lambda: control_closed_while_host_alive(host, store, session),
                    f"{fault} fault entered blocked shutdown",
                    timeout=12,
                )
                assert host.poll() is None
                competing_host_is_rejected(store)
                (store / "scratch" / "bash-fault-gate").unlink()
                fixture.wait_for(
                    lambda: host.poll() is not None,
                    f"{fault} original owner retirement after fault cleared",
                    timeout=12,
                )
                host.communicate(timeout=5)
                host = None
                assert launch_counter.read_text() == "x"
                assert bash_fixture.rows(
                    store,
                    "SELECT resolution_code FROM action_operation WHERE session_ref=? ORDER BY action_id",
                    (session,),
                ) == [("succeeded",), (None,)]
                assert not list((store / "scratch").glob("bash-*.tmp"))
                host = fixture.start_host(store, endpoint_url)
                fixture.wait_for(
                    lambda: bash_fixture.resolution(store, session) == "indeterminate",
                    f"{fault} indeterminate recovery",
                    interval=0.5,
                )
                fixture.wait_for(
                    lambda: fixture.completed_observation(store, f"{name}-message"),
                    f"{fault} recovery continuation",
                )
                assert not list((store / "scratch").glob("bash-*.tmp"))
            finally:
                if host is not None:
                    fixture.stop_host(host)
                endpoint.retire()

        prove_faulted_cleanup_cuts_off_pipe(root, "cleanup-watchdog", "timed_out")
        prove_faulted_cleanup_cuts_off_pipe(root, "reap-watchdog", "stopped")

        name = "lifecycle-forced-reap"
        state = root / name
        state.mkdir(mode=0o700)
        store = state / "store"
        endpoint, endpoint_url = endpoint_for(state, name, "true")
        host = None
        try:
            host, session = admit(state, store, endpoint_url, name, "bash-reap")
            fixture.wait_for(
                lambda: control_closed_while_host_alive(host, store, session),
                "forced termination fault entered blocked shutdown",
                timeout=12,
            )
            competing_host_is_rejected(store)
            fixture.stop_host(host)
            host = None
            assert bash_fixture.rows(
                store,
                "SELECT resolution_code FROM action_operation WHERE session_ref=? ORDER BY action_id",
                (session,),
            ) == [("succeeded",), (None,)]
            assert list((store / "scratch").glob("bash-*.tmp"))
            host = fixture.start_host(store, endpoint_url)
            fixture.wait_for(
                lambda: bash_fixture.resolution(store, session) == "indeterminate",
                "forced termination indeterminate recovery",
                interval=0.5,
            )
        finally:
            if host is not None:
                fixture.stop_host(host)
            endpoint.retire()

        name = "lifecycle-idle-detached-writer"
        state = root / name
        state.mkdir(mode=0o700)
        store = state / "store"
        detached_pid_path = state / "detached-pid"
        endpoint, endpoint_url = endpoint_for(
            state,
            name,
            bash_fixture.start_detached_shell(
                f"{bash_fixture.publish_pid(detached_pid_path)}; sleep 30", detached_pid_path
            ),
        )
        host = None
        detached_pid = None
        try:
            host, session = admit(state, store, endpoint_url, name)
            fixture.wait_for(
                detached_pid_path.exists,
                "idle detached writer identity",
            )
            detached_pid = int(detached_pid_path.read_text())
            fixture.wait_for(
                lambda: bash_fixture.resolution(store, session) == "succeeded",
                "idle detached writer finite-tail settlement",
                interval=0.5,
            )
            result = bash_fixture.result_text(store, session)
            assert "Capture may be incomplete" in result, result
            fixture.wait_for(
                lambda: fixture.completed_observation(store, f"{name}-message"),
                "idle detached writer continuation",
            )
            assert bash_fixture.process_exists(detached_pid)
        finally:
            if host is not None:
                fixture.stop_host(host)
            if detached_pid is not None and bash_fixture.process_exists(detached_pid):
                os.kill(detached_pid, signal.SIGKILL)
            endpoint.retire()

        name = "lifecycle-tail-snapshot"
        state = root / name
        state.mkdir(mode=0o700)
        store = state / "store"
        detached_ready = state / "detached-ready"
        endpoint, endpoint_url = endpoint_for(
            state,
            name,
            bash_fixture.start_detached_shell(
                f"echo $$ > {detached_ready}; sleep 2", detached_ready
            ),
        )
        host = None
        try:
            host, session = admit(state, store, endpoint_url, name, "bash-tail-snapshot")
            fixture.wait_for(
                lambda: bash_fixture.resolution(store, session) == "storage_failed",
                "tail-snapshot capture failure",
                interval=0.5,
            )
            fixture.wait_for(
                lambda: fixture.completed_observation(store, f"{name}-message"),
                "tail-snapshot continuation",
            )
        finally:
            if host is not None:
                fixture.stop_host(host)
            endpoint.retire()

        name = "lifecycle-signal"
        state = root / name
        state.mkdir(mode=0o700)
        store = state / "store"
        endpoint, endpoint_url = endpoint_for(state, name, "true")
        host = None
        try:
            host, session = admit(state, store, endpoint_url, name, "bash-signal")
            fixture.wait_for(
                lambda: bash_fixture.resolution(store, session) == "succeeded",
                "signal failure with independently confirmed cleanup",
                interval=0.5,
            )
            result = bash_fixture.result_text(store, session)
            assert "signaling reported a failure" in result, result
            fixture.wait_for(
                lambda: fixture.completed_observation(store, f"{name}-message"),
                "signal-failure continuation",
            )
        finally:
            if host is not None:
                fixture.stop_host(host)
            endpoint.retire()

        print(json.dumps({"bash_lifecycle_faults": "passed"}, sort_keys=True))
        completed = True
    finally:
        if completed:
            shutil.rmtree(root)
        else:
            retain_failure_state("Bash lifecycle failure state", root)


if __name__ == "__main__":
    host_process.enter()
    main()
