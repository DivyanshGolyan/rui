#!/usr/bin/env python3
import hashlib
import json
import os
import pathlib
from terminal_process import close_pty, open_pty, spawn
import subprocess
import sys
import tempfile
import threading

import human_cli_fixture as cli
import host_process
import model_fixture as fixture
from host_serve_dialect import HostServeDialect
from host_process import start_ready_process, stop_process
from proc_sample import sample
import os_semantics


def retained(state, binary, label, session, repetition, failed_key):
    home = state / f"{label}-{repetition}"
    home.mkdir()
    master, slave = open_pty()
    entry = (["session", "--store", str(state / "store"), "--session", session]
        if label == "baseline" else ["session", "resume", "--store", str(state / "store"), "--", session])
    process = spawn([str(binary), *entry], env={**os.environ, "HOME": str(home)},
        stdin=slave, stdout=slave, stderr=slave)
    close_pty(slave)
    try:
        prompt = "rui> " if label == "baseline" else None
        cli.read_terminal(master, prompt)
        samples = [sample(process.pid)]
        for _ in range(4):
            for _ in range(25):
                result = cli.terminal_step(master, f"/result {failed_key}",
                    prompt if label == "baseline" else "result: failed", composer=label != "baseline")
                assert ("This saved Message failed" in result or "result: failed" in result) and "provider_http_422" in result, result
                if label != "baseline":
                    cli.command_frame(master, "\x1b", lambda frame: "result: failed" not in frame, end="")
            samples.append(sample(process.pid))
        cli.terminal_step(master, "\x03", "Your chats keep working while you are away.")
        assert process.wait(timeout=5) == 0
        assert samples[0]["retained_fds"] in (3, 4), samples
        assert all(value["retained_fds"] == samples[0]["retained_fds"] and value["sockets"] <= 1 for value in samples), samples
        return {"binary": label, "repetition": repetition, "result_reads": 100, "samples": samples}
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=5)
        close_pty(master)


def held(state, binary, label, handle):
    if label == "baseline":
        gate = state / f"{label}-gate"
        process = subprocess.Popen([str(binary), "follow", handle, "--json"],
            env={**os.environ, "HOME": str(state / "capture-home"), "RUI_TEST_FOLLOW_GATE": str(gate)},
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            fixture.wait_for(lambda: pathlib.Path(f"{gate}.ready").exists(), "decoded observation held")
            measured = sample(process.pid)
            assert measured["fds"] == 3, measured
            return {"binary": label, "decoded_snapshot": measured}
        finally:
            process.kill()
            process.communicate(timeout=5)
    release_read, release_write = os.pipe()
    ready_read, ready_write = os.pipe()
    process = subprocess.Popen([str(binary), "request", "inspect", handle],
        env={**os.environ, "HOME": str(state / "capture-home"),
            "RUI_TEST_POST_COMMAND_RELEASE_FD": str(release_read), "RUI_TEST_POST_COMMAND_READY_FD": str(ready_write)},
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=(release_read, ready_write))
    os.close(release_read)
    os.close(ready_write)
    try:
        assert os.read(ready_read, 1) == b"\x01", "decoded observation held"
        measured = sample(process.pid)
        assert measured["fds"] == 5 and measured["sockets"] == 0, measured
        os.write(release_write, b"\x01")
        output, errors = process.communicate(timeout=5)
        assert process.returncode == 0, (output, errors)
        reply = json.loads(output)
        observation = reply["observation"]
        assert reply["key"] == handle and observation["state"] == "processing", reply
        assert observation["work"]["state"]["kind"] == "working" and observation["work"]["first_action"] is None, reply
        assert "result" not in observation, reply
        return {"binary": label, "decoded_snapshot": measured}
    finally:
        os.close(ready_read)
        os.close(release_write)
        if process.poll() is None:
            process.kill()
            process.communicate(timeout=5)


def baseline_admit(home, *args):
    captured, admission = map(json.loads, cli.run(home, *args, "--json").splitlines())
    assert captured == {"event": "captured", "request": admission["request"]}, (captured, admission)
    assert admission["event"] == "admission", admission
    return admission["request"]


def exercise(state, binary, label):
    fixture.RUI = binary
    home = state / "capture-home"
    home.mkdir()
    store = state / "store"
    release = threading.Event()
    endpoint = fixture.SuccessEndpoint([
        fixture.ResponseSpec(b"permanent failure", {}, 422),
        (fixture.sse_answer("held-answer", "held-reason", "held-message", "done")[0], release),
    ])
    endpoint.start()
    host = None
    try:
        dialect = HostServeDialect(binary, newest=label == "candidate")
        host, _ = start_ready_process(dialect.host_arguments(store,
            f"http://127.0.0.1:{endpoint.server_port}/responses", retry_waits=False),
            env={**os.environ, "HOME": str(home)}, isolate_settings=False)
        settings = ["--store", store, "--connection", "codex", "--model", "gpt-6-sol"]
        if label == "baseline":
            session = "resources/message"
            cli.run(home, "configure", *settings, "--session", session, "--workspace", state)

            def send(text):
                return baseline_admit(home, "message", "--store", store, "--session", session, text)

            def observe(key):
                return fixture.command("observe-command", "--store", store, "--key", key)["observation"]
        else:
            created = json.loads(cli.run(home, "session", "configure", *settings, "--tools", "none"))
            session = created["answer"]["session"]

            def send(text):
                return cli.admit(home, "session", "send", "--store", store, "--session", session, input=text)["request"]

            def observe(key):
                return fixture.observe(store, key)

        failed = send("fail")
        fixture.wait_for(lambda: observe(failed).get("result"), "saved failure")
        for repetition in range(3):
            print(json.dumps(retained(state, binary, label, session, repetition, failed)), flush=True)
        pending = send("hold")
        fixture.wait_for(lambda: len(endpoint.requests) == 2, "held provider request")
        print(json.dumps(held(state, binary, label, pending)), flush=True)
        release.set()
        fixture.wait_for(lambda: observe(pending).get("result", {}).get("status") == "completed",
                         "work survives detached readers")
    finally:
        release.set()
        host_process.dispose_all(lambda: stop_process(host) if host is not None else None, endpoint.retire)


def main():
    if not os_semantics.PROC_FS:
        raise SystemExit("This diagnostic needs Linux /proc; macOS footprint is not measured")
    baseline, candidate = (pathlib.Path(value).resolve() for value in sys.argv[1:3])
    for label, binary in (("baseline", baseline), ("candidate", candidate)):
        with binary.open("rb") as executable:
            print(json.dumps({"binary": label, "sha256": hashlib.file_digest(executable, "sha256").hexdigest()}), flush=True)
        with tempfile.TemporaryDirectory(prefix="rui-message-resources.") as temporary:
            exercise(pathlib.Path(temporary), binary, label)


if __name__ == "__main__":
    host_process.enter()
    main()
