#!/usr/bin/env python3

"""Opt-in native public-caller qualification; never part of ordinary build gates."""

import argparse
import hashlib
import json
import os
import pathlib
import platform
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time

import bash_fixture as bash
import model_fixture as caller
import host_process
from host_process import start_ready_process
import os_semantics


def observations(host):
    records = []

    def drain():
        for line in host.stderr:
            if b'"rui_test_phase":"codex_transfer"' in line and len(records) < 8:
                record = json.loads(line)
                records.append({key: record[key] for key in (
                    "operation", "new_connections", "replays",
                    "correlation_present", "correlation_sha256",
                )})
            rejection = re.search(rb"rui: provider output rejected for operation (\d+): ([A-Za-z][A-Za-z0-9_]*)", line)
            if rejection:
                print(f"Provider validation rejected operation {rejection[1].decode()}: {rejection[2].decode()}", flush=True)

    thread = threading.Thread(target=drain, daemon=True)
    thread.start()
    return records, thread


def wait_for_observation(store, key, predicate, label):
    def observed():
        value = caller.observe(store, key)
        result = value.get("result", {})
        if not predicate(value) and (result.get("code") or result.get("status") in ("failed", "stopped")):
            raise AssertionError(f"{label}: saved failure {result.get('code', result.get('status'))}")
        return value
    return caller.wait_for(observed, label, timeout=180, interval=0.5, ready=predicate)


def decode_model_evidence(value):
    assert isinstance(value, bytes) and 7 <= len(value) <= 775
    assert value[0] == 1, "unsupported model evidence version"
    sources = []
    offset = 1
    for _ in range(3):
        assert offset + 2 <= len(value), "truncated model evidence length"
        length = int.from_bytes(value[offset:offset + 2], "little")
        offset += 2
        assert length <= 256 and offset + length <= len(value), "invalid model evidence length"
        sources.append(value[offset:offset + length].decode("utf-8") if length else None)
        offset += length
    assert offset == len(value), "trailing model evidence bytes"
    return tuple(sources)


def evidence(store):
    with sqlite3.connect(f"file:{store / 'rui.sqlite3'}?mode=ro", uri=True) as db:
        rows = db.execute(
            "SELECT model_evidence,request_id FROM model_call ORDER BY operation_id"
        ).fetchall()
    return [(*decode_model_evidence(certificate), request) for certificate, request in rows]


def private_reasoning_count(store, operation):
    with sqlite3.connect(f"file:{store / 'rui.sqlite3'}?mode=ro", uri=True) as db:
        return db.execute(
            "SELECT count(*) FROM model_output_item item JOIN content c ON c.content_id=item.extras_content_id "
            "WHERE item.operation_id=? AND item.item_kind=1 AND c.private=1",
            (operation,),
        ).fetchone()[0]


def output_token_count(store, operation):
    with sqlite3.connect(f"file:{store / 'rui.sqlite3'}?mode=ro", uri=True) as db:
        row = db.execute("SELECT usage_output_tokens FROM model_call WHERE operation_id=?", (operation,)).fetchone()
        return None if row is None else row[0]


def run(model, external_credential=None):
    if external_credential is not None and not external_credential.is_absolute():
        raise ValueError("credential path must be absolute")
    state = pathlib.Path(tempfile.mkdtemp(prefix="rui-codex-live.")).resolve()
    private = state / "credentials"
    private.mkdir(mode=0o700)
    store = state / "store"
    directory = state / "directory"
    directory.mkdir()
    credential = external_credential or private / "codex.json"
    os.environ["RUI_CODEX_CREDENTIAL_FILE"] = str(credential)
    command = "printf 'once\\n' >> effect-count; shasum -a 256 effect-count"
    prompt = (
        f"Call shell once with operation open and directory {json.dumps(str(directory))}. "
        "Then call shell once with operation run, the returned id, description exactly "
        "'Append and hash effect counter', and exactly this cmd: " + command +
        ". Supply no other arguments. After its result, answer with the hex SHA-256 value printed by shell. "
        "Do not run another tool or guess the value."
    )
    host = None
    reader = None
    first_observations = []
    later_observations = []
    try:
        if not credential.exists():
            print("Rui-owned device login (requires an enabled account):", flush=True)
            subprocess.run([str(caller.RUI), "auth", "login", "codex"], check=True, timeout=1000)

        def start():
            process, ready = start_ready_process(
                [caller.RUI, "host", "serve", "--store", store, "--test-call-ceiling", "2", "--set", 'providers={"codex":{}}', "--test-phase-trace"],
                required_fields={"execution": "enabled"}, timeout=20,
            )
            records, thread = observations(process)
            return process, records, thread, {"nghttp2": ready["nghttp2"], "openssl": ready["openssl"]}

        def stop():
            nonlocal host, reader
            if host.poll() is None:
                host.kill()
            host.wait(timeout=10)
            reader.join(timeout=5)
            assert not reader.is_alive(), "Host diagnostics did not drain"
            host.stdout.close()
            host.stderr.close()
            host = None
            reader = None

        host, first_observations, reader, dependencies = start()
        configured = caller.command(
            "session", "configure", "--store", store, "--record", state / "configure.json",
            "--key", "configure",
            "--connection", "codex", "--model", model, "--tools", "none",
            "--permission-mode", "ask",
        )
        assert configured["answer"]["status"] == "accepted", "configuration rejected"
        session = configured["answer"]["session"]
        caller.message(
            state, store, "reasoning", session,
            "Count monotone lattice paths from (0,0) to (15,15) that avoid both forbidden "
            "vertices (4,7) and (10,9). Show a careful inclusion-exclusion derivation "
            "with binomial coefficients; do not use tools or write code.",
        )
        reasoning = wait_for_observation(store, "reasoning", lambda value: value.get("result", {}).get("status") == "completed", "reasoning answer")
        assert not (directory / "effect-count").exists(), "reasoning request caused a shell effect"
        enabled = caller.command(
            "session", "configure", "--store", store, "--record", state / "enable-shell.json",
            "--key", "enable-shell", "--session", session, "--tools", "shell",
        )
        assert enabled["answer"]["status"] == "accepted", "shell configuration rejected"
        caller.message(state, store, "first", session, prompt)

        def proposed(previous=None):
            action = bash.action_for(store, session)
            if action and action["action"] != previous:
                assert action["tool"] == "shell" and action["authorization"] == "pending", action
                assert not (directory / "effect-count").exists()
                return action["action"], json.loads(caller.read_action(store, session, action["action"], "arguments"))
            result = caller.observe(store, "first").get("result", {})
            if result.get("code"):
                raise AssertionError(f"proposal failed: {result['code']}")
            return None

        deadline = time.monotonic() + 180
        setup, args = caller.wait_for(proposed, "shell open proposal", deadline=deadline, interval=0.5)
        assert args == {"operation": "open", "directory": str(directory)}, "unexpected shell directory, nothing approved"
        bash.allow(state, store, "approve-open", session, setup)
        action, args = caller.wait_for(lambda: proposed(setup), "shell run proposal", deadline=deadline, interval=0.5)
        report = caller.command("session", "inspect", "--store", store, "--session", session, "--profile", "full")
        opened, = [item for item in report["full"]["actions"] if item["action"] == setup]
        assert opened["resolution"] == "succeeded"
        shell = json.loads(opened["result"]["text"])
        assert shell["directory"] == str(directory) and re.fullmatch(r"[0-9a-f]{32}", shell["id"])
        assert args == {
            "operation": "run", "id": shell["id"], "cmd": command, "description": "Append and hash effect counter",
        }, "unexpected command, run not approved"
        bash.allow(state, store, "approve", session, action)
        first = wait_for_observation(store, "first", lambda value: value.get("result", {}).get("status") == "completed", "first answer")
        report = caller.command("session", "inspect", "--store", store, "--session", session, "--profile", "full")
        actions = report["full"]["actions"]
        assert len(actions) == 2 and all(item["resolution"] == "succeeded" for item in actions)
        run, = [item for item in actions if item["action"] == action]
        expected = hashlib.sha256(b"once\n").hexdigest()
        assert expected.encode() in run["result"]["text"].encode(), "tool did not print the independently computed digest"
        original_answer = caller.read_result(store, "first")
        assert expected.encode() in original_answer, "final answer omitted the tool-produced digest"
        caller.wait_for(lambda: bash.execution_custody_idle(store, session), "committed cleanup", timeout=30)
        assert (directory / "effect-count").read_bytes() == b"once\n"
        caller.wait_for(lambda: len(first_observations) >= 4, "first Host transport observations", timeout=10)
        assert len(first_observations) == 4, "expected reasoning, shell open, run and final answer transfers"
        assert [int(record["new_connections"]) for record in first_observations] == [1, 0, 0, 0], "sequential reuse not observed"
        resources = bash.process_resources(host)

        stop()
        reasoning_counts = [private_reasoning_count(store, record["operation"]) for record in first_observations]
        output_tokens = [output_token_count(store, record["operation"]) for record in first_observations]
        print(f"Pre-restart reasoning: private item counts={reasoning_counts}, output tokens={output_tokens}", flush=True)
        assert reasoning_counts[0] > 0, "no accepted private reasoning to replay; live qualification incomplete"
        assert first_observations[0]["operation"] == reasoning["binding"]["operation"]
        before = evidence(store)
        assert len(before) == 4, before
        host, later_observations, reader, restarted_dependencies = start()
        assert restarted_dependencies == dependencies
        recovered = caller.retry_message(state, store, "first")
        assert recovered["answer"]["replayed"] is True
        assert caller.read_result(store, "first") == original_answer
        assert caller.observe(store, "first")["result"] == first["result"]
        assert not later_observations
        assert (directory / "effect-count").read_bytes() == b"once\n"

        caller.message(state, store, "later", session, "What SHA-256 digest did the approved tool return earlier? Answer without shell.")
        later = wait_for_observation(store, "later", lambda value: value.get("result", {}).get("status") == "completed", "post-restart answer")
        assert expected.encode() in caller.read_result(store, "later"), "continued answer lost the tool witness"
        caller.wait_for(lambda: bash.execution_custody_idle(store, session), "post-restart cleanup", timeout=30)
        assert (directory / "effect-count").read_bytes() == b"once\n"
        caller.wait_for(lambda: len(later_observations) >= 1, "fresh Host transport observation", timeout=10)
        assert len(later_observations) == 1 and int(later_observations[0]["new_connections"]) == 1
        stop()
        after = evidence(store)
        assert len(after) == 5 and after[:4] == before
        print(json.dumps({
            "revision": bash.source_revision(), "system": os_semantics.SYSTEM,
            "architecture": platform.machine(), "requested_model": model,
            "route": "/backend-api/codex/responses", "authentication": "Rui device code",
            "native_dependencies": dependencies,
            "public_result_identity": {"reasoning": reasoning["binding"], "first": first["binding"], "later": later["binding"]},
            "served_model_evidence": [
                {"body": row[0] or None, "openai_model": row[1] or None, "x_openai_model": row[2] or None,
                 "correlation_present": bool(row[3])} for row in after
            ],
            "transport": first_observations + later_observations,
            "host_resources_before_restart": resources,
            "shell_effect_count": 1, "committed_recovery_model_requests": 0,
            "post_restart_model_requests": 1, "private_reasoning_counts": reasoning_counts,
            "output_token_usage": output_tokens,
            "private_replay": "request bytes fixture-verified; live subsequent requests accepted",
        }, sort_keys=True))
    finally:
        try:
            if host is not None:
                stop()
        finally:
            shutil.rmtree(state)


if __name__ == "__main__":
    os.environ.update(host_process.enter())
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rui", type=pathlib.Path, help="built Rui binary")
    parser.add_argument("--live", action="store_true", help="explicitly authorize a live authenticated journey")
    parser.add_argument("--model", required=True, help="exact requested subscription model")
    parser.add_argument("--credential-file", type=pathlib.Path, help="reuse an isolated Rui credential file across diagnostic runs; operator must remove it")
    args = parser.parse_args()
    if not args.live:
        parser.error("live account calls require --live; ordinary build gates never run this runner")
    caller.RUI = args.rui.resolve()
    run(args.model, args.credential_file)
