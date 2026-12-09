#!/usr/bin/env python3
import copy
import hashlib
import http.server
import json
import os
import pathlib
import shutil
import os_semantics
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

from control_fixture import command, configure, inspect_execution, message, observe, start_host, stop_session, successful_sse
from host_process import wait_for
from host_fixture import host_resources, idle_resources, provider_connections
from model_fixture import sse_tool_calls
import host_process
from host_process import TestHTTPServer, canonical_fixture_root, retain_failure_state, stop_process
from one_reply import one_reply

CALLER = pathlib.Path(sys.argv[2]).resolve()
SESSION = None
TEXT = "é中🙂\n\\\"/" * 12000


def caller(store, mode, *args, session=None, ok=True, timeout=10):
    if session is None:
        session = SESSION
    argv = [str(CALLER), mode, str(store), session, *map(str, args)]
    measured = os.environ.get("RUI_ACTIVITY_MEASURE") == "1" and ok
    if measured: argv = ["/usr/bin/time", "-f", "native maxrss_kib=%M", *argv]
    result = subprocess.run(argv, capture_output=True, timeout=timeout)
    assert (result.returncode == 0) == ok, (mode, result.returncode, result.stderr)
    if measured: print(mode, len(result.stdout), result.stderr.decode().strip())
    return result.stdout


def page(store, end="null", position=0, ordinal="null", direction="forward"):
    return json.loads(caller(store, "page", end, position, ordinal, direction))


def history(store, end="null", position=0, direction="forward"):
    reply = page(store, end, position, direction=direction)
    rows = []
    captured = reply["page"]["end"]
    while True:
        assert reply["page"]["end"] == captured
        rows += reply["page"]["items"]
        if reply["next"] is None: return captured, rows
        c = reply["next"]
        reply = page(store, c["end"], c["position"], c["ordinal"], c["direction"])


def digest(data):
    domain = b"rui/content/v1"
    return hashlib.sha256(len(domain).to_bytes(8, "big") + domain + data).digest()


def kind(row):
    return next(iter(row["value"]))


def mock_reply(path, store, mode, body, advertised=None, ok=False):
    size = len(body) if advertised is None else advertised
    headers = b"" if mode == "page" else f"X-Rui-Content-Bytes: {size}\r\nX-Rui-Next-Offset: {size}\r\n".encode()
    content_type = b"application/json" if mode == "page" else b"application/octet-stream"
    response = (b"HTTP/1.1 200 OK\r\nContent-Type: " + content_type + f"\r\nContent-Length: {size}\r\n".encode() +
        headers + b"X-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\nConnection: close\r\n\r\n" + body)
    with one_reply(path, response) as deadline:
        args = ("null", 0, "null", "forward") if mode == "page" else (1, 0)
        return caller(store, mode, *args, ok=ok, timeout=max(0, deadline - time.monotonic()))


def main():
    global SESSION
    # How many of the newest calls awaiting presentation a page carries, read from the client's own CallActivity.
    CALL_ACTIVITY_ENTRIES = int(subprocess.run([str(CALLER), "limits"], capture_output=True, check=True, timeout=10).stdout)
    # Two calls more than a page carries, so the oldest fall outside it; the permission-pending call comes last so it stays inside.
    CALLS = [("unknown", f"rejected-{i}", TEXT if i == 1 else "{}") for i in range(1, CALL_ACTIVITY_ENTRIES + 2)]
    CALLS += [("bash", "exact-call", '{"cmd":"exit 0","timeout_ms":null,"description":"Exit with success"}')]
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def do_POST(self):
            json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.calls = getattr(self.server, "calls", 0) + 1
            if self.server.calls == 2:
                self.server.second_arrived.set()
                assert self.server.second_release.wait(10), "second response was not released"
            if self.server.calls == 3:
                self.server.third_arrived.set()
                assert self.server.third_release.wait(10), "third response was not released"
            body = successful_sse(1, TEXT) if self.server.calls == 2 else sse_tool_calls("activity", CALLS)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True
        def log_message(self, *_args): pass

    root = tempfile.mkdtemp(prefix="rui-activity-")
    completed = False
    try:
        state = canonical_fixture_root(root)
        store = state / "store"
        store.mkdir(mode=0o700)
        endpoint = TestHTTPServer(("127.0.0.1", 0), Handler)
        endpoint.second_arrived = threading.Event()
        endpoint.second_release = threading.Event()
        endpoint.third_arrived = threading.Event()
        endpoint.third_release = threading.Event()
        worker = threading.Thread(target=endpoint.serve_forever)
        worker.start()
        process = None
        provider = f"http://127.0.0.1:{endpoint.server_port}/responses"
        try:
            process, fields = start_host(store, provider)
            configured = command("session", "configure", "--store", store, "--record", state / "config", "--key", "config",
                "--workspace", host_process.fixture_workspace(), "--connection", "codex", "--model", "gpt-6-sol", "--tools", "bash", "--permission-mode", "ask")
            assert configured["answer"]["status"] == "accepted", configured
            SESSION = configured["answer"]["session"]
            foreign = configure(state, store, "foreign-config")
            empty_end, empty = history(store)
            assert empty == []
            baseline = host_resources(process.pid)
            if baseline is not None:
                with os_semantics.unix_stream() as held:
                    held.connect(fields["socket"])
                    wait_for(lambda: idle_resources(process.pid, fields["socket"]) is None, "held peer excluded from idle census")
                baseline = wait_for(lambda: idle_resources(process.pid, fields["socket"]), "idle reader baseline")
            message(state, store, "first", SESSION, TEXT)
            pending_end, pending = wait_for(lambda: (h := history(store)) and (h if len([r for r in h[1] if kind(r) == "call"]) == len(CALLS) else None), "complete pending proposals")
            assert [kind(r) for r in pending[:2]] == ["admission", "user"]
            stamps = {r["value"][kind(r)]["admitted_at"] for r in pending[:2]}
            assert len(stamps) == 1 and int(next(iter(stamps))) > 0, pending[:2]
            assert not any(kind(r) == "tool_result" for r in pending), "partial group became visible"
            calls = [r for r in pending if kind(r) == "call"]
            assert calls[-1]["value"]["call"]["action"] is not None
            assert all(r["value"]["call"]["rejection"] == "unknown_tool" for r in calls[:-1])
            approvals = [(i, r) for i, r in enumerate(pending) if kind(r) == "approval_requested"]
            assert len(approvals) == 1, approvals
            index, approval = approvals[0]
            assert pending[index - 1] is calls[-1] and approval["position"] == calls[-1]["position"] and approval["ordinal"] == "1", approval
            assert approval["value"]["approval_requested"]["action"] == calls[-1]["value"]["call"]["action"]
            live = page(store)["page"]["aggregates"]["call_activity"]
            assert live["total"] == str(len(CALLS)) and [int(e["ordinal"]) for e in live["entries"]] == list(range(len(CALLS) - CALL_ACTIVITY_ENTRIES, len(CALLS))), live
            assert live["entries"][-1]["presentation"]["code"] == "pending_permission", live
            assert live["entries"][-1]["presentation"]["line"] == {"before": "Exit with success", "peer": None, "after": None}, live
            assert history(store, calls[1]["position"])[1][-1] == calls[1], "interior end changed immutable rejection classification"
            for i, row in enumerate(calls):
                for field, reference, expected in zip(("name", "call_id", "arguments"), row["value"]["call"]["fields"], CALLS[i]):
                    data = expected.encode()
                    assert reference == {"type": "text", "bytes": str(len(data)), "sha256": digest(data).hex()}
            for row in (calls[-1], approval):
                detail = row["value"][kind(row)]
                assert (detail["description"], detail["tool"], detail["server"]) == ("Exit with success", "bash", None), detail
                assert caller(store, "content", row["position"], row["ordinal"]) == CALLS[-1][2].encode()
            for row in calls[:-1]:
                detail = row["value"]["call"]
                assert (detail["description"], detail["tool"], detail["server"]) == (None, "unknown", None), detail
            caller(store, "content", pending[0]["position"], 0, session=foreign, ok=False)
            for row in pending[:2]: assert caller(store, "content", row["position"], 0) == TEXT.encode()
            assert caller(store, "prefix", pending[0]["position"]) == TEXT.split("\n")[0].encode()
            assert caller(store, "prefix", calls[-1]["position"]) == CALLS[-1][2].encode()
            message(state, store, "second", SESSION, TEXT)
            assert endpoint.second_arrived.wait(10), "second model request did not arrive"
            queued_end, queued = history(store)
            second = next(r["value"]["admission"] for r in queued if kind(r) == "admission" and r["value"]["admission"]["key"] == "second")
            assert second["state"] == "applied", second
            assert kind(queued[-1]) == "user", queued[-1]
            queued_end = queued[-1]["position"]
            queued = history(store, queued_end)[1]
            endpoint.second_release.set()
            action = calls[-1]["value"]["call"]["action"]
            exact = subprocess.run([str(sys.argv[1]), "action", "read-arguments", "--store", str(store), "--session", SESSION, "--action", action], capture_output=True, timeout=10)
            assert exact.returncode == 0 and exact.stdout == CALLS[-1][2].encode()
            wait_for(lambda: observe(store, "first").get("result", {}).get("status") == "completed", "complete Turn")
            complete_end, complete = history(store)
            pending_again = history(store, pending_end)[1]
            queued_again = history(store, queued_end)[1]
            assert pending_again == pending, ("pending snapshot", pending, pending_again)
            assert queued_again == queued, ("queued snapshot", queued, queued_again)
            results = [r for r in complete if kind(r) == "tool_result"]
            assert len(results) == len(CALLS) and len({r["position"] for r in results}) == 1
            assert [int(r["ordinal"]) for r in results] == list(range(1, len(CALLS) + 1))
            projected = page(store)
            assert projected["page"]["aggregates"]["call_activity"]["total"] == str(len(CALLS)), projected
            while True:
                facts = projected["page"]
                boundary = (int(facts["items"][-1]["position"]), int(facts["items"][-1]["ordinal"])) if facts["more"] else (int(facts["end"]), 2**63-1)
                remaining = [r for r in results if (int(r["position"]), int(r["ordinal"])) > boundary]
                assert int(facts["aggregates"]["as_of"]) == boundary[0], (boundary, facts["aggregates"]["as_of"])
                live = facts["aggregates"]["call_activity"]
                assert int(live["total"]) == len(remaining), (boundary, live)
                assert [int(e["ordinal"]) for e in live["entries"]] == [int(r["ordinal"])-1 for r in remaining[-CALL_ACTIVITY_ENTRIES:]], live
                if projected["next"] is None: break
                cursor = projected["next"]
                projected = page(store, cursor["end"], cursor["position"], cursor["ordinal"], cursor["direction"])
            assert page(store, direction="backward")["page"]["aggregates"]["call_activity"]["total"] == "0"
            assert caller(store, "content", results[-1]["position"], results[-1]["ordinal"]) == b"declined: a new message arrived; ask again if still needed"
            assert history(store, complete_end, direction="backward")[1] == list(reversed(complete))
            assert history(store, position=queued_end)[1] == [r for r in complete if int(r["position"]) > int(queued_end)], "catch-up replayed old group ties"
            for row in complete:
                if kind(row) in ("assistant", "turn_ended"):
                    assert caller(store, "content", row["position"], row["ordinal"]) == TEXT.encode()
            done = [r for r in complete if kind(r) == "turn_ended" and r["value"]["turn_ended"]["ending"] == "done"]
            assert done and len(done) == len([r for r in complete if kind(r) == "assistant" and r["value"]["assistant"]["final"]]), complete
            message(state, store, "third", SESSION, "stopped work")
            assert endpoint.third_arrived.wait(10), "third model request did not arrive"
            message(state, store, "excluded", SESSION, "equal queued input")
            endpoint.third_release.set()
            third = wait_for(lambda: (h := history(store)) and (h if len([r for r in h[1] if kind(r) == "call"]) == 36 else None), "later proposals")
            stop_session(state, store, "stop", SESSION)
            stopped_end, stopped = wait_for(lambda: (h := history(store)) and (h if any(kind(r) == "turn_ended" and r["value"]["turn_ended"]["ending"] == "stopped" for r in h[1]) else None), "stopped outcome")
            assert history(store, third[0])[1] == third[1]
            assert {kind(r) for r in stopped} == {"admission", "user", "assistant", "call", "approval_requested", "tool_result", "turn_ended", "stop", "model_call"}
            model_calls = [r["value"]["model_call"] for r in stopped if kind(r) == "model_call"]
            assert [r["status"] for r in model_calls] == ["tool_proposals", "answer", "tool_proposals"], model_calls
            assert all(r["attempts"] == "1" for r in model_calls), model_calls
            assert all(r["latency_ms"] is not None and r["first_event_ms"] is not None for r in model_calls), model_calls
            excluded = next(r["value"]["admission"] for r in stopped if kind(r) == "admission" and r["value"]["admission"]["key"] == "excluded")
            assert excluded["state"] == "excluded" and excluded["turn"] is None
            assert all(r["value"]["stop"]["completion"] == "completed" for r in stopped if kind(r) == "stop")
            stop_row = next(r for r in stopped if kind(r) == "stop")
            assert history(store, stop_row["position"])[1][-1]["value"]["stop"]["completion"] == "pending"
            assert history(store, empty_end)[1] == [] and history(store, complete_end)[1] == complete
            for args in ((stopped_end, 2**63, "null"), (str(int(stopped_end)+1), 0, "null"), (stopped_end, calls[0]["position"], 2)):
                caller(store, "page", *args, "forward", ok=False)
            before_reads = host_resources(process.pid)
            for _ in range(4): assert caller(store, "content", pending[0]["position"], 0) == TEXT.encode()
            assert history(store, stopped_end)[1] == stopped, "invalid cursors damaged healthy Store"
            wait_for(lambda: inspect_execution(store, SESSION)["custody_occupied"] == "0", "reader/effect release")
            if baseline is not None:
                wait_for(lambda: host_resources(process.pid)[1] == baseline[1] + provider_connections(process.pid, endpoint.server_port),
                         "reader FD restoration")
            print("activity repeated-reader idle Linux RSS/FDs:", before_reads, host_resources(process.pid))
            print("activity retained-idle Linux RSS/FDs:", baseline, host_resources(process.pid))
            stop_process(process)
            process = None
            saved = sqlite3.connect(":memory:")
            with sqlite3.connect(store / "rui.sqlite3") as db: db.backup(saved)
            process, fields = start_host(store, provider)
            assert history(store, stopped_end)[1] == stopped, "restart changed fixed activity"
            stop_process(process)
            process = None
            # Each damage is an input to the Session's damage check and each read is a path to it; each
            # runs once, not their product.
            for corrupt, position, ordinal, mode in (("UPDATE turn SET outcome_position=NULL WHERE outcome_code IS NOT NULL", pending[0]["position"], 0, "page"),
                    ("UPDATE model_output_item SET attempt_ordinal=attempt_ordinal+1000 WHERE item_kind=3 AND operation_id=(SELECT min(operation_id) FROM model_output_item WHERE item_kind=3)", results[0]["position"], results[0]["ordinal"], "content")):
                with sqlite3.connect(store / "rui.sqlite3") as db:
                    saved.backup(db)
                    db.execute(corrupt)
                process, fields = start_host(store, provider)
                args = ("null", int(position)-1, "null", "forward") if mode == "page" else (position, ordinal)
                # A damaged Session answers its own reads and leaves the Host serving (#3338).
                caller(store, mode, *args, ok=False)
                assert command("session", "list", "--store", store), "the Host stopped serving after a damaged Session's read"
                assert process.poll() is None, "a damaged Session's read shut down the Host"
                stop_process(process)
                process = None
            saved.close()
            valid = {"version": host_process.WIRE_VERSION, "type": "activity_page", "delta": "full", "since": None, "end": str(2**63-1), "direction": "forward", "more": False,
                "aggregates": {"as_of": str(2**63-1), "call_activity": {"total": "0", "entries": []},
                    "queued": json.loads((pathlib.Path(__file__).resolve().parents[2] / "src/codecs/fixtures/activity/empty-queue.json").read_text())},
                "work": {"creator": None, "read_version": "0"*32 + ".0", "state": {"kind": "idle", "since": "1"}, "turn": None, "operation": None, "first_action": None,
                    "actions": {"stop": False, "interrupt": None, "decide": None, "retry_offer": None}, "revision": "1", "workspace": "/w"},
                "items": [{"position": str(i+1), "ordinal": "0", "at": str(2**63-1), "value": {"admission": {"admission": str(i+1), "key": "\0"*128,
                    "turn": None, "state": "queued", "admitted_at": str(2**63-1), "origin": {"person": {}}, "content": {"type": "text", "bytes": "0", "sha256": digest(b"").hex()}}}} for i in range(16)]}
            mock_reply(fields["socket"], store, "page", json.dumps(valid).encode(), ok=True)
            for version in (None, "missing", "malformed"):
                wire = copy.deepcopy(valid)
                if version == "missing": del wire["work"]["read_version"]
                else: wire["work"]["read_version"] = version
                mock_reply(fields["socket"], store, "page", json.dumps(wire).encode())
            for fault in ("missing", "count", "duplicate", "order", "retired", "overflow"):
                wire = copy.deepcopy(valid)
                if fault == "missing": del wire["aggregates"]
                else:
                    entry = {"operation": "1", "ordinal": "0", "presentation": {"line": {"before": "Inspect local files", "peer": None, "after": None}, "code": "unresolved", "sign": "active", "publication_position": None}}
                    entries = [entry]
                    if fault == "count": wire["aggregates"]["call_activity"]["total"] = "2"
                    else:
                        if fault in ("duplicate", "order", "overflow"):
                            entries += [copy.deepcopy(entry)]
                            if fault == "order": entries[0]["ordinal"] = "1"
                            if fault == "overflow": entries += [copy.deepcopy(entry), copy.deepcopy(entry)]
                        wire["aggregates"]["call_activity"]["total"] = str(len(entries))
                        if fault == "retired": entry["presentation"].update(code="succeeded", sign="finished", publication_position="1")
                    wire["aggregates"]["call_activity"]["entries"] = entries
                mock_reply(fields["socket"], store, "page", json.dumps(wire).encode())
            for work, ok in (({"turn": "1", "operation": "2", "first_action": "3", "state": {"kind": "approval", "since": "1"}}, True),
                             ({"turn": "1"}, False), ({"operation": "2"}, False), ({"first_action": "3"}, True),
                             ({"revision": "0"}, False), ({"state": {"kind": "settled", "since": "1"}}, False), (None, False),
                             ({"state": {"kind": "idle", "since": "0"}}, False), ({"state": {"kind": "idle", "since": "1", "cause": "stop"}}, False),
                             ({"state": {"kind": "failed", "since": "1", "code": "provider_http_403", "resets_at": "5"}}, False),
                             ({"workspace": ""}, False), ({"workspace": "relative/w"}, False)):
                wire = copy.deepcopy(valid)
                if work is None: del wire["work"]
                else: wire["work"].update(work)
                mock_reply(fields["socket"], store, "page", json.dumps(wire).encode(), ok=ok)
            for turn in (None, "1"):
                for completion in ("pending", "completed"):
                    wire = copy.deepcopy(valid)
                    wire["items"] = [{"position": "1", "ordinal": "0", "at": "1", "value": {"stop": {"key": "stop", "turn": turn, "cutoff": "0", "completion": completion}}}]
                    mock_reply(fields["socket"], store, "page", json.dumps(wire).encode(), ok=True)
            for fault in ({"turn": "0"}, {"turn": "-1"}, {"completion": "unknown"}, {"completion": None}, {"cutoff": "-1"}):
                wire["items"][0]["value"]["stop"].update(fault)
                mock_reply(fields["socket"], store, "page", json.dumps(wire).encode())
                wire["items"][0]["value"]["stop"] = {"key": "stop", "turn": None, "cutoff": "0", "completion": "pending"}
            def received(origin):
                wire = copy.deepcopy(valid)
                value = wire["items"][0]["value"]
                value["received"] = value.pop("admission")
                value["received"]["origin"] = origin
                return wire
            for origin, ok in (({"person": {}}, False), ({"peer": {"session": "k7m2qx"}}, True), ({"action": "7"}, True), ({"server_event": {}}, True), ({"action": "0"}, False), ({"action": str(2**63)}, False),
                               ({"peer": {"session": "k7m2qx"}, "action": "7"}, False), ({}, False), ({"person": True}, False)):
                mock_reply(fields["socket"], store, "page", json.dumps(received(origin)).encode(), ok=ok)
            for origin in ({"peer": {"session": "k7m2qx"}}, {"action": "7"}):
                wire = copy.deepcopy(valid)
                wire["items"][0]["value"]["admission"]["origin"] = origin
                mock_reply(fields["socket"], store, "page", json.dumps(wire).encode())
            for session in (SESSION, foreign, "k7m2qx"):
                sender = {"session": session}
                mock_reply(fields["socket"], store, "page", json.dumps(received({"peer": sender})).encode(), ok=True)
                sender["prefix"] = "6"
                mock_reply(fields["socket"], store, "page", json.dumps(received({"peer": sender})).encode())
            for label, ok in (("Review", True), ("", False), ("a\nb", False)):
                mock_reply(fields["socket"], store, "page", json.dumps(received({"peer": {"session": "k7m2qx", "label": label}})).encode(), ok=ok)
            for session in ("rui/1a2b3c4d-0000-4000-8000-000000000001", "reviewer", "K7m2qx", "k7m2qi", "k7\x00qx"):
                mock_reply(fields["socket"], store, "page", json.dumps(received({"peer": {"session": session}})).encode())
            for fault in ("order", "union", "digest", "binding", "integer", "field", "stamp", "origin", "undated", "dated"):
                wire = copy.deepcopy(valid)
                if fault == "undated": del wire["items"][0]["at"]
                if fault == "dated": wire["items"][0]["at"] = "1"
                if fault == "order": wire["items"][1]["position"] = "1"
                if fault == "union": wire["items"][0]["value"]["stop"] = {}
                if fault == "digest": wire["items"][0]["value"]["admission"]["content"]["sha256"] = "z"*64
                if fault == "binding": wire["items"][0]["value"]["admission"]["turn"] = "1"
                if fault == "integer": wire["end"] = str(2**63)
                if fault == "field": del wire["items"][0]["value"]["admission"]["key"]
                if fault == "stamp": wire["items"][0]["value"]["admission"]["admitted_at"] = "0"
                if fault == "origin": del wire["items"][0]["value"]["admission"]["origin"]
                mock_reply(fields["socket"], store, "page", json.dumps(wire).encode())
            encoded = json.dumps(valid).encode()
            mock_reply(fields["socket"], store, "page", encoded[:-1], len(encoded))
            mock_reply(fields["socket"], store, "page", encoded.replace(b'"version": "' + host_process.WIRE_VERSION.encode() + b'"', b'"version":"' + host_process.WIRE_VERSION.encode() + b'","version":"' + host_process.WIRE_VERSION.encode() + b'"'))
            assert mock_reply(fields["socket"], store, "content", b"abc", 9) == b""
            assert mock_reply(fields["socket"], store, "content", b"p" * 4096 + b"abc", 4105) == b"p" * 4096
            print("activity typed native: model calls/mixed kinds/complete content/proposals/fixed-end/reverse/ties/catch-up/restart/provenance/malformed/truncation passed")
        finally:
            endpoint.second_release.set()
            endpoint.third_release.set()
            if process is not None: stop_process(process)
            endpoint.shutdown()
            endpoint.server_close()
            worker.join(timeout=5)
            assert not worker.is_alive()
        completed = True
    finally:
        if completed:
            shutil.rmtree(root)
        else:
            retain_failure_state("activity failure state", root)


def performance_case(item_bytes):
    global SESSION
    from model_fixture import read_result
    root = tempfile.mkdtemp(prefix="rui-activity-performance-")
    completed = False
    process = None
    endpoint = None
    worker = None
    polling = None
    done = threading.Event()
    try:
        state = canonical_fixture_root(root)
        store = state / "store"
        store.mkdir(mode=0o700)
        marker = state / "must-not-execute"
        label = "Create forbidden effect marker"
        command_prefix = f"touch {marker};#"
        arguments = json.dumps({"cmd": command_prefix + "PADDING", "timeout_ms": None,
            "description": label}, separators=(",", ":"))
        item = json.dumps({"type": "function_call", "id": "performance-item-0", "status": "completed",
            "name": "bash", "call_id": "performance-call", "arguments": arguments}, separators=(",", ":")).encode()
        prefix, suffix = item.split(b"PADDING")
        padding = item_bytes - len(prefix) - len(suffix)
        assert padding >= 0
        argument_bytes = len(arguments.encode()) - len("PADDING") + padding
        command_bytes = len(command_prefix.encode()) + padding
        fixture = state / "provider.sse"
        generation_start = time.monotonic()
        with fixture.open("wb") as out:
            for envelope, tail in (
                    (b'data: {"type":"response.output_item.done","output_index":0,"item":', b'}\n\n'),
                    (b'data: {"type":"response.completed","response":{"id":"performance","status":"completed","output":[', b']}}\n\n')):
                out.write(envelope)
                out.write(prefix)
                remaining = padding
                chunk = b" " * (1024 * 1024)
                while remaining:
                    count = min(remaining, len(chunk))
                    out.write(chunk[:count])
                    remaining -= count
                out.write(suffix)
                out.write(tail)
        print(json.dumps({"item_bytes": item_bytes, "arguments_bytes": argument_bytes,
            "command_bytes": command_bytes, "provider_bytes": fixture.stat().st_size,
            "generation_seconds": time.monotonic() - generation_start}), flush=True)
        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                is_second = b"independent question" in json.dumps(body).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.send_header("Content-Length", str(len(successful_sse(2, "independent answer 42"))) if is_second else str(fixture.stat().st_size))
                self.end_headers()
                if is_second:
                    self.wfile.write(successful_sse(2, "independent answer 42"))
                else:
                    with fixture.open("rb") as source:
                        shutil.copyfileobj(source, self.wfile, 1024 * 1024)
                self.close_connection = True
            def log_message(self, *_args): pass
        endpoint = TestHTTPServer(("127.0.0.1", 0), Handler)
        worker = threading.Thread(target=endpoint.serve_forever)
        worker.start()
        process, fields = start_host(store, f"http://127.0.0.1:{endpoint.server_port}/responses")
        configured = command("session", "configure", "--store", store, "--record", state / "config", "--key", "config",
            "--workspace", host_process.fixture_workspace(), "--connection", "codex", "--model", "gpt-6-sol", "--tools", "bash", "--permission-mode", "ask")
        assert configured["answer"]["status"] == "accepted", configured
        SESSION = configured["answer"]["session"]
        independent = configure(state, store, "second-config")
        admitted_start = time.monotonic()
        message(state, store, "large", SESSION, "propose command")
        def capturing():
            assert os_semantics.PROC_FS, "the live import observer is Linux-only"
            for descriptor in os_semantics.descriptor_links(process.pid):
                try:
                    if "/scratch/response-" in os.readlink(descriptor): return True
                except FileNotFoundError:
                    pass
            return False
        wait_for(capturing, "live provider response capture", timeout=60)
        wait_for(lambda: not capturing(), "live provider import settlement", timeout=300)
        first = page(store)
        calls = [r for r in first["page"]["items"] if kind(r) == "call"]
        assert len(calls) == 1 and calls[0]["value"]["call"]["action"] is not None, first
        assert calls[0]["value"]["call"]["rejection"] is None, first
        assert calls[0]["value"]["call"]["fields"][2]["bytes"] == str(argument_bytes), first
        for reference, identity in zip(calls[0]["value"]["call"]["fields"][:2],
                (b"bash", b"performance-call")):
            assert reference == {"type": "text", "bytes": str(len(identity)), "sha256": digest(identity).hex()}, reference
        expected = first["page"]["aggregates"]["call_activity"]
        assert expected["total"] == "1" and expected["entries"][0]["presentation"]["line"] == {"before": label, "peer": None, "after": None}, expected
        assert expected["entries"][0]["presentation"]["code"] == "pending_permission", expected
        print(json.dumps({"admission_seconds": time.monotonic() - admitted_start, "call": calls[0], "activity": expected}), flush=True)
        errors = []
        timings = []
        def poll():
            try:
                for index in range(30):
                    if done.is_set(): return
                    tick = time.monotonic()
                    current = command("session", "inspect", "--store", store, "--session", SESSION)
                    current_end = time.monotonic()
                    if done.is_set(): return
                    observed = page(store)["page"]["aggregates"]["call_activity"]
                    end = time.monotonic()
                    assert observed == expected, observed
                    unresolved = current["actions"]["unresolved"]
                    assert current["profile"] == "current" and len(unresolved) == 1, current
                    assert unresolved[0]["action"] == calls[0]["value"]["call"]["action"], current
                    assert unresolved[0]["presentation"] == expected["entries"][0]["presentation"], current
                    assert unresolved[0]["parent_operation"] == expected["entries"][0]["operation"], current
                    assert unresolved[0]["call_ordinal"] == expected["entries"][0]["ordinal"], current
                    assert not marker.exists()
                    timings.append({"index": index, "current_seconds": current_end - tick,
                        "activity_seconds": end - current_end, "current": current,
                        "start_seconds": tick - admitted_start, "end_seconds": end - admitted_start})
                    done.wait(max(0, 0.25 - (time.monotonic() - tick)))
            except BaseException as error:
                errors.append(error)
        polling = threading.Thread(target=poll)
        polling.start()
        second_start = time.monotonic()
        try:
            message(state, store, "independent", independent, "independent question")
            second_admitted = time.monotonic()
            deadline = second_start + 15
            result = wait_for(lambda: observe(store, "independent").get("result", {}).get("status") == "completed",
                "independent result while polling", deadline=deadline)
            answer = read_result(store, "independent", deadline=deadline)
            assert answer == b"independent answer 42", answer
            second_end = time.monotonic()
            print(json.dumps({"second_admission_seconds": second_admitted - second_start,
                "second_result_seconds": second_end - second_start, "answer": answer.decode(), "completed": result,
                "second_start_seconds": second_start - admitted_start, "second_end_seconds": second_end - admitted_start}), flush=True)
        finally:
            incoming_error = sys.exc_info()[1]
            if incoming_error is not None: done.set()
            polling.join(timeout=15)
            if polling.is_alive():
                error = AssertionError("performance polling thread did not retire")
                if incoming_error is None: raise error
                incoming_error.add_note(str(error))
            print(json.dumps({"polls": timings}), flush=True)
        if errors: raise errors[0]
        assert len(timings) == 30 and not marker.exists()
        assert any(sample["start_seconds"] < second_end - admitted_start and
            sample["end_seconds"] > second_start - admitted_start for sample in timings), "no polling exchange overlapped independent Session progress"
        stop_session(state, store, "stop-large", SESSION)
        wait_for(lambda: observe(store, "large").get("result", {}).get("status") == "cancelled", "large cancellation")
        wait_for(lambda: inspect_execution(store, SESSION)["custody_occupied"] == "0", "all disposal")
        assert not marker.exists()
        completed = True
    finally:
        incoming_error = sys.exc_info()[1]
        done.set()
        disposal_errors = []
        for dispose in (lambda: stop_process(process) if process is not None else None,
                        lambda: polling.join(timeout=15) if polling is not None else None,
                        endpoint.shutdown if endpoint is not None else None,
                        endpoint.server_close if endpoint is not None else None,
                        lambda: worker.join(timeout=5) if worker is not None else None):
            if dispose is None: continue
            try:
                dispose()
            except BaseException as error:
                disposal_errors.append(error)
        if polling is not None and polling.is_alive():
            disposal_errors.append(AssertionError("performance polling thread did not retire after Host disposal"))
        if worker is not None and worker.is_alive():
            disposal_errors.append(AssertionError("performance provider thread did not retire"))
        if completed and not disposal_errors:
            shutil.rmtree(root)
            print("performance native receipts, cancellation, disposal and fixture removal complete", flush=True)
        else:
            retain_failure_state("performance failure state", root)
        if disposal_errors:
            primary = incoming_error if incoming_error is not None else disposal_errors[0]
            primary.add_note("Performance fixture disposal failed: " + ", ".join(str(error) for error in disposal_errors))
            if incoming_error is None: raise primary


if __name__ == "__main__":
    host_process.enter()
    if "RUI_ACTIVITY_ITEM_BYTES" in os.environ:
        performance_case(int(os.environ["RUI_ACTIVITY_ITEM_BYTES"]))
    else:
        main()
