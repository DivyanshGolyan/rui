#!/usr/bin/env python3
import hashlib
import json
import os
import pathlib
import re
from terminal_process import close_pty, open_pty, spawn
import subprocess
import sys
import tempfile

import human_cli_fixture as cli
import host_process
import model_fixture as fixture
from host_serve_dialect import HostServeDialect
from host_process import start_ready_process, stop_process
import os_semantics
from proc_sample import sample


def capture(state, binary, label, version, size, repetition):
    home = state / f"{label}-{size}-{repetition}"
    home.mkdir()
    source = state / "input"
    with source.open("wb") as output:
        for offset in range(0, size, 4096):
            output.write(b"x" * min(4096, size - offset))
    gate = home / "gate"
    session = "resources/original" if label == "baseline" else "k7m2qx"
    send = (["message", "--store", str(state / "offline-store"), "--session", session,
        "--text", str(source), "--json"] if label == "baseline" else ["session", "send", "--store",
        str(state / "offline-store"), "--session", session])
    with source.open("rb") as stdin:
        process = subprocess.Popen([str(binary), *send], stdin=stdin,
            env={**os.environ, "HOME": str(home), "RUI_TEST_CAPTURE_GATE": str(gate)},
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        fixture.wait_for(lambda: pathlib.Path(f"{gate}.ready").exists(), "resource capture publication")
        observation = sample(process.pid)
        pathlib.Path(f"{gate}.release").touch()
        output, errors = process.communicate(timeout=20)
        if label == "baseline":
            assert process.returncode != 0 and "FileNotFound" in errors, (output, errors)
            handle = json.loads(output)["request"]
        else:
            assert process.returncode == 6 and "[host_not_serving]" in errors, (output, errors)
            assert output == "", output
            announced = re.search(r"^request: (\S+) \(wait: rui request wait \1; "
                r"if unconfirmed: rui request recover \1\)$", errors, re.MULTILINE)
            assert announced, errors
            handle = announced[1]
        record = home / ".config/rui/requests" / f"{handle}.json"
        expected = hashlib.sha256()
        prefix = ('{"version":"' + version + '","kind":"message","store":' + json.dumps(str((state / "offline-store").resolve()))
            + ',"key":' + json.dumps(handle) + ',"session":' + json.dumps(session) + ',"text":{"state":"value","value":"').encode()
        expected.update(prefix)
        for offset in range(0, size, 4096):
            expected.update(b"x" * min(4096, size - offset))
        expected.update(b'"}}')
        actual = hashlib.sha256()
        with record.open("rb") as saved:
            while chunk := saved.read(4096):
                actual.update(chunk)
        assert actual.digest() == expected.digest(), "captured byte integrity"
        assert record.stat().st_size == len(prefix) + size + 3
        return {"binary": label, "payload_bytes": size, "repetition": repetition, **observation}
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate(timeout=5)


def retained(state, binary, label, session):
    home = state / f"{label}-session"
    records = home / ".config/rui/requests"
    records.mkdir(parents=True, mode=0o700)
    for number in range(100):
        (records / f"01234567-89ab-4cde-8012-{number:012x}.json").write_text("invalid but enumerable")
    master, slave = open_pty()
    entry = (["session", "--store", str(state / "live-store"), "--session", session]
        if label == "baseline" else ["session", "resume", "--store", str(state / "live-store"), "--", session])
    process = spawn([str(binary), *entry], env={**os.environ, "HOME": str(home)},
        stdin=slave, stdout=slave, stderr=slave)
    close_pty(slave)
    try:
        prompt = "rui> " if label == "baseline" else None
        cli.read_terminal(master, prompt)
        samples = [sample(process.pid)]
        for _ in range(3):
            for _ in range(10):
                if label == "baseline":
                    assert "Configured." in cli.terminal_step(master, "/configure --model gpt-6-sol", prompt)
                else:
                    cli.chat_info_open(master)
                    cli.model_choice_frame(master, b"\x1b[B\x1b[B\x1b[B\r", query="")
                    cli.model_choice_frame(master, b"gpt-6-sol", query="gpt-6-sol", more=False)
                    cli.panel_frame(master, lambda frame: not cli.model_choice_shown(frame) and "saving" not in frame, b"\r")
                    cli.panel_frame(master, lambda frame: "Copy last answer" not in frame, b"\x1b")
                listing = cli.terminal_step(master, "/requests",
                    prompt if label == "baseline" else "Local recovery handles", composer=label != "baseline")
                assert "01234567-89ab-4cde-8012-" not in listing
                if label == "baseline":
                    cli.terminal_step(master, "/status", prompt)
                else:
                    cli.chat_info_frame(master)
            samples.append(sample(process.pid))
        cli.terminal_step(master, "\x03", "Your chats keep working while you are away.")
        assert process.wait(timeout=5) == 0
        assert samples[0]["retained_fds"] in (3, 4), samples
        assert all(value["retained_fds"] == samples[0]["retained_fds"] and value["sockets"] <= 1 for value in samples), samples
        return {"binary": label, "retained_samples": samples, "configuration_cycles": 30, "invalid_records": 100}
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=5)
        close_pty(master)


def main():
    if not os_semantics.PROC_FS:
        raise SystemExit("This diagnostic needs Linux /proc; macOS footprint is not measured here")
    baseline, candidate = map(lambda value: pathlib.Path(value).resolve(), sys.argv[1:3])
    for label, binary in (("baseline", baseline), ("candidate", candidate)):
        with tempfile.TemporaryDirectory(prefix="rui-saved-resources.") as temporary:
            state = pathlib.Path(temporary)
            (state / "offline-store").mkdir(mode=0o700)
            dialect = HostServeDialect(binary, newest=label == "candidate")
            store = state / "live-store"
            host, _ = start_ready_process(dialect.host_arguments(store), env={**os.environ, "HOME": str(state)},
                                          isolate_settings=False)
            try:
                fixture.RUI = binary
                record = state / "configure-record"
                settings = ["--store", store, "--record", record, "--key", "resources-configure",
                            "--connection", "codex", "--model", "gpt-6-sol"]
                if label == "baseline":
                    session = "resources/original"
                    fixture.command("configure", *settings, "--session", session, "--workspace", state)
                    version = json.loads(record.read_bytes())["version"]
                else:
                    created = fixture.command("session", "configure", *settings, "--tools", "none")
                    session = created["answer"]["session"]
                    version = host_process.WIRE_VERSION
                print(json.dumps(retained(state, binary, label, session)), flush=True)
            finally:
                stop_process(host)
            for size in (1, 100_000, 32 * 1024 * 1024):
                for repetition in range(3):
                    print(json.dumps(capture(state, binary, label, version, size, repetition)), flush=True)


if __name__ == "__main__":
    host_process.enter()
    main()
