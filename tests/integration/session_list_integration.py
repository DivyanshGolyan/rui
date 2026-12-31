#!/usr/bin/env python3

import json
import os
import pathlib
import os_semantics
import subprocess
import sys
import tempfile
import time

import host_process
from host_process import HostDiagnostics, canonical_fixture_root, start_ready_process, stop_process
from session_list_fixture import assert_empty_full, assert_resources, released_resources


def exchange(socket_path, route, request, *, headers="", prefix=b""):
    body = prefix + json.dumps(request, ensure_ascii=True, separators=(",", ":")).encode()
    with os_semantics.unix_stream() as client:
        client.settimeout(10)
        client.connect(socket_path)
        client.sendall(
            f"POST /v1/{route} HTTP/1.1\r\nHost: local\r\nContent-Type: application/json\r\n"
            f"{headers}Content-Length: {len(body)}\r\nConnection: close\r\nX-Rui-Wire-Version: {host_process.WIRE_VERSION}\r\n\r\n".encode()
            + body
        )
        chunks = []
        while chunk := client.recv(65536):
            chunks.append(chunk)
    head, payload = b"".join(chunks).split(b"\r\n\r\n", 1)
    assert int(next(line.split(b": ", 1)[1] for line in head.split(b"\r\n") if line.startswith(b"Content-Length: "))) == len(payload)
    return int(head.split(b" ", 2)[1]), json.loads(payload)


def refusal_checks(binary, root):
    store = root / "retired-fields"
    store.mkdir(mode=0o700)
    process, fields = start_ready_process([binary, "host", "serve", "--store", store])
    try:
        address = fields["socket"]

        def base(kind):
            return {"version": host_process.WIRE_VERSION, "kind": kind, "store": str(store)}

        def sessions():
            status, page = exchange(address, "list-sessions", {**base("list_sessions"), "before": "0"})
            assert status == 200 and not page["sessions"], page
            return page["since"]

        before = sessions()
        for workspace in (None, str(root)):
            scoped = {**base("list_sessions"), "workspace": workspace, "before": "0"}
            assert exchange(address, "list-sessions", scoped)[0] == 400
        config = {"connection": "codex", "model": "gpt-6-sol", "tools": [], "permissionMode": "ask"}
        create_request = {**base("configure"), "key": "legacy", "session": "", "configuration": config}
        with_path = {**create_request, "configuration": {"workspace": str(root), **config}}
        assert exchange(address, "configure", with_path)[0] == 400
        assert exchange(address, "configure", {**create_request, "reload_skills": False})[0] == 400
        message = {**base("message"), "key": "legacy-message", "session": "", "configuration": config,
                   "text": {"state": "value", "value": "unsubmitted"}}
        for prefix in (b"", b"CALLER=sentinel\0"):
            status, reply = exchange(address, "message", message,
                headers=f"X-Rui-Environment-Bytes: {len(prefix)}\r\n", prefix=prefix)
            assert status == 400 and reply["code"] == "invalid_environment", reply
        assert sessions() == before
    finally:
        stop_process(process)


def main():
    binary, client = (pathlib.Path(value).resolve() for value in sys.argv[1:3])
    with tempfile.TemporaryDirectory(prefix="rui-session-list-") as temporary:
        root = canonical_fixture_root(temporary)
        store = root / "store"
        store.mkdir(mode=0o700)
        other = root / "other"
        other.mkdir()
        home = root / "fresh-home"
        home.mkdir()
        refusal_checks(binary, root)
        original_home = os.environ.get("HOME")
        os.environ["HOME"] = str(home)
        process, fields = start_ready_process([binary, "host", "serve", "--store", store, "--test-call-ceiling", "1", "--test-phase-trace"], required_fields={"execution": "unavailable"}, observations="list")
        diagnostics = HostDiagnostics(process)
        try:
            address = fields["socket"]
            latest_invocation = None
            def base(kind):
                return {"version": host_process.WIRE_VERSION, "kind": kind, "store": str(store)}

            def listing(cursor=None):
                nonlocal latest_invocation
                cursor = cursor or {"before": "0"}
                began_ns = time.monotonic_ns()
                deadline = time.monotonic() + 10
                result = subprocess.run(
                    [client, store, cursor["before"]],
                    capture_output=True, timeout=10,
                )
                latest_invocation = (began_ns, time.monotonic_ns(), deadline)
                assert result.returncode == 0, (result.returncode, result.stderr[-2000:])
                page = json.loads(result.stdout)
                assert all("workspace" not in item for item in page["sessions"]), page
                return page

            assert_empty_full(listing())
            baseline = released_resources(process.pid, diagnostics, latest_invocation)
            def configure(key, reference, *, model="gpt-6-sol", label=None):
                config = {
                    "connection": "codex", "model": model,
                    "tools": ["shell", "web_search"], "permissionMode": "bypass", "compactAt": 100000,
                    "effort": "low" if model == "gpt-6-sol" else None,
                }
                if label is not None:
                    config["label"] = label
                return exchange(address, "configure", {**base("configure"), "key": key, "session": reference, "configuration": config})

            def create(key, *, model="gpt-6-sol"):
                status, result = configure(key, "", model=model)
                answer = result["answer"]
                assert status == 200 and answer["status"] == "accepted" and answer["created"] is True, result
                assert "workspace" not in answer["configuration"], answer
                reference = answer["session"]
                assert len(reference) == 6 and all(character in "0123456789abcdefghjkmnpqrstvwxyz" for character in reference), result
                return reference

            assert configure("rejected", "", model="")[1]["answer"]["status"] == "rejected"
            newest_first = [create(f"created-{i}") for i in range(10)][::-1]
            first = listing()
            assert [item["reference"] for item in first["sessions"]] == newest_first[:8], first
            assert first["next"] and int(first["next"]["before"]) == 3
            later = create("created-later")
            continued = listing(first["next"])
            assert continued["next"] is None, continued
            assert [item["reference"] for item in continued["sessions"]] == newest_first[8:], continued
            row = continued["sessions"][-1]
            assert {name: row[name] for name in ("reference", "connection", "model", "tools", "permission_mode")} == {
                "reference": newest_first[-1], "connection": "codex", "model": "gpt-6-sol", "tools": ["shell", "web_search"],
                "permission_mode": "bypass"}, row
            assert int(row["created_at"]) > 0 and row["label"] is None and row["revision"] == "1" and row["end"] == "0", row
            assert row["first_message"] is None and row["peers"] == {"from_person_at": None}, row
            assert row["work"] == {"state": {"kind": "idle", "since": row["created_at"]}, "turn": None, "operation": None,
                "first_action": None,
                "actions": {"stop": False, "interrupt": None, "decide": None, "retry_offer": None}}, row
            assert [item["reference"] for item in listing()["sessions"]] == [later] + newest_first[:7]

            def cli_listing(directory):
                result = subprocess.run([binary, "session", "list", "--store", store],
                    cwd=directory, capture_output=True, text=True, timeout=10)
                assert result.returncode == 0, result.stderr
                page = json.loads(result.stdout)
                assert page["version"] == host_process.WIRE_VERSION and page["type"] == "session_list", page
                assert page["next"] is None and page["delta"] == "full", page
                assert [row["reference"] for row in page["sessions"]] == [later] + newest_first, page
                assert all("workspace" not in row and row["permission_mode"] == "bypass" for row in page["sessions"]), page
                return page

            current = cli_listing(root)
            assert cli_listing(other) == current
            obsolete = subprocess.run([binary, "session", "list", "--store", store, "--all"],
                cwd=root, capture_output=True, text=True, timeout=10)
            assert obsolete.returncode != 0 and not obsolete.stdout and "[option_unknown]" in obsolete.stderr, obsolete

            def since_listing(token):
                result = subprocess.run([binary, "session", "list", "--store", store, "--since", token],
                    cwd=root, capture_output=True, text=True, timeout=10)
                assert result.returncode == 0, result.stderr
                return json.loads(result.stdout)
            token = current["since"]
            assert since_listing(token) == {"version": host_process.WIRE_VERSION, "type": "session_list", "sessions": [],
                "delta": "not_modified", "since": token, "next": None}
            assert configure("since-label", later, label="Watched")[1]["answer"]["status"] == "accepted"
            changed = since_listing(token)
            assert changed["delta"] == "changed" and changed["since"] != token, changed
            assert [(row["reference"], row["label"]) for row in changed["sessions"]] == [(later, "Watched")], changed
            assert since_listing(changed["since"])["delta"] == "not_modified"
            everything = since_listing("0" * 32 + "." + token.split(".")[1])
            assert everything["delta"] == "full" and len(everything["sessions"]) == 11, everything
            refused = subprocess.run([binary, "session", "list", "--store", store, "--since", "nope"],
                cwd=root, capture_output=True, text=True, timeout=10)
            assert refused.returncode != 0 and refused.stdout == "" and "--since" in refused.stderr, refused
            assert exchange(address, "list-sessions", {**base("list_sessions"), "before": "9223372036854775808"})[0] == 400
            long_model = "x" * 126 + "\x01\x00"
            escaped = create("long-model", model=long_model)
            dormant = [create(f"dormant-{index}") for index in range(88)]
            after_growth = listing()
            assert len(after_growth["sessions"]) == 8
            archive_field_bytes = len(', "archive_state": "archiving"'.encode())
            assert all(row["pin_order"] is None for row in after_growth["sessions"])
            assert all(row["creator"] is None for row in after_growth["sessions"])
            creator_field_bytes = len(', "creator": null'.encode())
            pin_field_bytes = len(', "pin_order": null'.encode())
            read_version_bytes = sum(len(', "read_version": ' + json.dumps(row["read_version"]))
                                     for row in after_growth["sessions"])
            derived_work_bytes = sum(len(', ' + json.dumps(name) + ': ' + json.dumps(row["work"][name]))
                                     for row in after_growth["sessions"] for name in ("actions",))
            rollup_names = ("state_change_at", "subtree_state_change_at", "descendant_count", "descendant_needs_you_count")
            for row in after_growth["sessions"]:
                assert all(isinstance(row[name], str) and row[name].isdecimal() for name in rollup_names), row
                assert row["subtree_state_change_at"] == row["state_change_at"], row
                assert row["descendant_count"] == row["descendant_needs_you_count"] == "0", row
            rollup_bytes = sum(len(', ' + json.dumps(name) + ': ' + json.dumps(row[name]))
                               for row in after_growth["sessions"] for name in rollup_names)
            assert len(json.dumps(after_growth).encode()) < 4096 + 8 * (archive_field_bytes + pin_field_bytes + creator_field_bytes) + read_version_bytes + derived_work_bytes + rollup_bytes
            safe = subprocess.run([binary, "session", "list", "--store", store],
                cwd=root, capture_output=True, text=True, timeout=10)
            assert safe.returncode == 0 and "\\u0000" in safe.stdout and "\x00" not in safe.stdout, safe
            assert [row["model"] for row in json.loads(safe.stdout)["sessions"] if row["reference"] == escaped] == [long_model], safe
            cursor = after_growth["next"]
            seen = [item["reference"] for item in after_growth["sessions"]]
            while cursor:
                page = listing(cursor)
                assert len(page["sessions"]) <= 8
                seen.extend(item["reference"] for item in page["sessions"])
                cursor = page["next"]
            assert seen == dormant[::-1] + [escaped, later] + newest_first
            grown = released_resources(process.pid, diagnostics, latest_invocation)
            if baseline and grown:
                assert_resources(baseline, grown)
            assert list(home.iterdir()) == [], "Host discovery unexpectedly wrote a local request registry"
            assert list((store / "scratch").iterdir()) == [], "named list capture leaked scratch"
            print(f"Session list native Host: fresh HOME, exact keyset, 100 dormant, escaped model, idle resources 0→100: {baseline}→{grown}")
        finally:
            stop_process(process)
            if original_home is None:
                del os.environ["HOME"]
            else:
                os.environ["HOME"] = original_home


if __name__ == "__main__":
    host_process.enter()
    main()
    from session_list_facts_integration import main as facts_main
    facts_main()
