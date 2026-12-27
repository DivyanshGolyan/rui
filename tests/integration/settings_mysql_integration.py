#!/usr/bin/env python3
import contextlib
import json
import os
import pathlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import quote

import host_process
import live_engines
import os_semantics
import settings_fixture as frame_host
import store_rounds_cases
from request_routing_cases import capture_routing
from attached_creation_cases import attached_creation
from preset_creation_cases import preset_creation
from empty_creation_cases import empty_creation
from preferences_bridge_cases import preferences_bridge


def main():
    socket = os.environ.get(live_engines.MYSQL_SOCKET)
    password = os.environ.get(live_engines.MYSQL_ROOT_PASSWORD)
    if not socket or not password:
        assert "mysql" not in os.environ.get(live_engines.REQUIRE, "").split(","), "CI required MySQL but did not supply the launch fixture"
        print("MySQL settings document: skipped (no RUI_TEST_MYSQL_* server)")
        return
    rui, admin = map(lambda arg: str(pathlib.Path(arg).resolve()), sys.argv[1:3])
    root = host_process.canonical_fixture_root(tempfile.mkdtemp(prefix="rui-mysql-launch-"))
    database = "rui_launch_" + secrets.token_hex(6)
    url = f"mysql://root:{quote(password, safe='')}@{quote(socket, safe='')}/{database}"
    runtime = root / "run"
    runtime.mkdir(mode=0o700)
    sock = runtime / "rui.sock"
    preset = {"model": "gpt-6.1-sol", "effort": "low", "compactAt": 100000,
              "tools": [], "permissionMode": "ask", "label": "Review"}
    good = {"store": {"mysql": {"url": {"value": url}}},
            "interface": {"dir": str(runtime), "lifetime": "stdin"},
            "presets": {"review": preset},
            "providers": {"openai": {"endpoint": "https://api.openai.com/v1/responses", "key": {"value": "sk-mysql-launch-test"}}}}
    children = []
    limited_logins = [("rui_ro_" + secrets.token_hex(6), "SELECT"),
                      ("rui_no_update_" + secrets.token_hex(6), "SELECT, INSERT")]

    def sql(text):
        return subprocess.run([admin], input=text, text=True, capture_output=True, check=True).stdout.strip()

    def launch(value):
        env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR") if key in os.environ}
        child = subprocess.Popen([rui, "host", "serve", "--settings", "-"], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        children.append(child)
        child.stdin.write(frame_host.frame(value))
        child.stdin.flush()
        return child

    def released():
        host_process.wait_for(lambda: sql(f"SELECT IS_FREE_LOCK('{database}')") == "1",
                              "the exited Host's Store lock", timeout=20)

    def ready(child):
        try:
            frame_host.wait_for_host(sock, "", child)
        except AssertionError:
            if child.poll() is None:
                raise
            out, err = child.communicate(timeout=5)
            raise AssertionError(f"the Host exited {child.returncode} before it answered Host info: stdout={out!r} stderr={err!r}")
        info = frame_host.host_info(sock, "")
        assert re.fullmatch("[0-9a-f]{32}", info["store"]), "readiness did not report a Store id"
        assert int(info["active_capacity"]) >= 1, info
        assert info["innodb_doublewrite"] == sql("SELECT @@global.innodb_doublewrite")
        assert not (runtime / "host.lock").exists(), "MySQL must not use a filesystem Store lock"
        return info["store"]

    def private(child):
        for path in runtime.rglob("*"):
            if path.is_file():
                data = path.read_bytes()
                assert url.encode() not in data and password.encode() not in data, "login reached a runtime file"
        for name, data in (os_semantics.launch_records(child.pid) or {}).items():
            assert url.encode() not in data and password.encode() not in data, f"login reached {name}"

    def close(child):
        host_process.close_stdin(child)
        assert child.wait(timeout=20) == 0, "stdin close did not cleanly stop the Host"
        assert not sock.exists(), "the stopped Host retained its socket"

    try:
        sql(f"CREATE DATABASE {database} CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_bin")
        wrong_password = secrets.token_hex(24)
        wrong_login = f"mysql://root:{wrong_password}@{quote(socket, safe='')}/{database}"
        login_refusal = frame_host.refusal(launch(dict(good, store={"mysql": {"url": {"value": wrong_login}}})))
        assert login_refusal["code"] == "mysql_login", login_refusal
        assert wrong_password not in login_refusal["message"] and password not in login_refusal["message"]
        missing_socket = str(root / "missing-mysql.sock")
        unreachable_url = f"mysql://root:{quote(password, safe='')}@{quote(missing_socket, safe='')}/{database}"
        unreachable = frame_host.refusal(launch(dict(good, store={"mysql": {"url": {"value": unreachable_url}}})))
        assert unreachable["code"] == "mysql_unreachable", unreachable
        assert missing_socket not in unreachable["message"] and password not in unreachable["message"]
        missing = launch(good)
        assert frame_host.refusal(missing)["code"] == "store_schema_missing"
        released()
        ddl = subprocess.run([rui, "store", "schema", "--engine", "mysql"], check=True, capture_output=True, text=True).stdout
        assert "CREATE TABLE store(" in ddl
        sql(f"USE {database};" + ddl)
        marks = ("turn_id", "operation_id", "action_id", "content_id", "birth_id", "command_seq",
                 "admission_id", "tool_record_id", "tool_set_id", "outbox_id", "import_id")
        saved_id = secrets.token_hex(16)
        sql(f"INSERT INTO {database}.store(slot,format,store_id,store_selector,epoch)"
            + f" VALUES(1,{host_process.STORE_SCHEMA},'{saved_id}','{database}',7);"
            + f"INSERT INTO {database}.session_publication(slot,last_seq) VALUES(1,0);"
            + f"INSERT INTO {database}.store_lane(lane,commit_seq," + ",".join(f"{mark}_mark" for mark in marks)
            + ") VALUES(0,9" + ",0" * len(marks) + ")")

        def admission_snapshot():
            return sql(f"SELECT * FROM {database}.store;"
                       f"SELECT * FROM {database}.action_operation")

        cases = (
            ("format=1", "the MySQL Store format is older than this build; apply its forward migrations"),
            ("format=4294967295", "the MySQL Store format is newer than this build; use a compatible build"),
            ("store_id='not-an-id'", "the MySQL Store identity metadata or connection target is invalid"),
            (None, "the MySQL Store catalog does not match this build"),
        )
        for change, message in cases:
            sql(f"ALTER TABLE {database}.store ADD COLUMN admission_probe BIGINT" if change is None
                else f"UPDATE {database}.store SET {change}")
            before = admission_snapshot()
            refusal = frame_host.refusal(launch(good))
            assert refusal == {"code": "store_schema_behind", "message": message}, refusal
            released()
            assert admission_snapshot() == before, f"admission wrote durable state for {change or 'catalog'}"
            sql(f"ALTER TABLE {database}.store DROP COLUMN admission_probe" if change is None
                else f"UPDATE {database}.store SET format={host_process.STORE_SCHEMA},store_id='{saved_id}'")
        host = launch(good)
        store_id = ready(host)
        discovered = frame_host.host_info(sock, "")
        exact = frame_host.host_info(sock, store_id)
        assert exact["store"] == store_id and exact["instance"] == discovered["instance"], exact
        for wrong_id in (database, "0" * 32):
            wrong_info = frame_host.post(sock, "host-info", {"version": frame_host.WIRE, "kind": "host_info", "store": wrong_id}, expected_status=409)
            assert wrong_info["code"] == "wrong_store_identity", wrong_info
        assert "kind" not in exact and "engine" not in exact, exact
        assert store_id == saved_id == sql(f"SELECT store_id FROM {database}.store")
        other = root / "other"
        other.mkdir(mode=0o700)
        locked = launch(dict(good, interface=dict(good["interface"], dir=str(other))))
        assert frame_host.refusal(locked)["code"] == "store_locked"
        create = {"version": frame_host.WIRE, "kind": "configure", "store": store_id, "key": "mysql-launch-create",
                  "session": "", "preset": "review", "configuration": {"label": None, "workspace": str(root)}}
        configured = frame_host.post(sock, "configure", create)
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["answer"]["session"]
        request = {"version": frame_host.WIRE, "kind": "inspect_session", "store": store_id, "session": session}
        wrong = frame_host.post(sock, "inspect-session", dict(request, store="0" * 32), expected_status=409)
        assert wrong["code"] == "wrong_store_identity", wrong
        empty = frame_host.post(sock, "inspect-session", dict(request, store=""), expected_status=409)
        assert empty["code"] == "wrong_store_identity", empty
        observed = frame_host.post(sock, "inspect-session", request)
        assert observed["session"]["reference"] == session, observed
        saved = observed["session"]
        assert saved["model"] == preset["model"] and saved["tools"] == [] and saved["label"] is None, saved
        assert saved["workspace"] == str(root), saved
        assert saved["compaction_trigger_override"] == "100000", saved
        assert saved["reasoning_effort"] == "low" and saved["reasoning_effort_override"] == "low", saved
        env = dict(os.environ, RUI_RUNTIME_DIR=str(runtime))
        status = subprocess.run([rui, "host", "status", "--store", store_id], env=env, text=True, capture_output=True, check=True)
        status = json.loads(status.stdout)
        assert status["store"] == store_id and status["innodb_doublewrite"] == sql("SELECT @@global.innodb_doublewrite")
        assert status["diagnostics"] == str(runtime / "diagnostics")
        for hint in ("relative-runtime", ""):
            invalid = subprocess.run([rui, "host", "status", "--store", store_id],
                                     cwd=root, env=dict(env, RUI_RUNTIME_DIR=hint), text=True, capture_output=True, timeout=10)
            assert invalid.returncode != 0 and json.loads(invalid.stdout)["status"] == "access_failure", invalid
        missing_runtime = root / "missing-runtime"
        unavailable_env = dict(env, RUI_RUNTIME_DIR=str(missing_runtime))
        unavailable = subprocess.run([rui, "host", "start", "--store", store_id],
                                     cwd=root, env=unavailable_env, text=True, capture_output=True, timeout=10)
        assert unavailable.returncode != 0 and "[mysql_host_unavailable]" in unavailable.stderr, unavailable
        assert not missing_runtime.exists() and not (root / store_id).exists(), "MySQL routing created a SQLite Store or runtime"
        private(host)
        close(host)
        released()
        for explicit_interface in (False, True):
            directory = root / ("saved-explicit" if explicit_interface else "saved-default")
            client_home = root / ("client-explicit" if explicit_interface else "client-default")
            client_home.mkdir(mode=0o700)
            client_env = dict(os.environ, RUI_SETTINGS_MYSQL_URL=url, HOME=str(client_home))
            client_env.pop("RUI_RUNTIME_DIR", None)

            def command(*args, message=None):
                result = subprocess.run([rui, *map(str, args)], env=client_env, cwd=root, input=message,
                                        text=True, capture_output=True, timeout=40)
                assert result.returncode == 0, result
                assert url not in result.stdout + result.stderr
                return result

            command("host", "set", "--store", directory, "store.mysql.url", "env:RUI_SETTINGS_MYSQL_URL")
            command("host", "set", "--store", directory, "providers.codex.unauthenticated", "true")
            command("host", "set", "--store", directory, "execution.paused", "true")
            if explicit_interface:
                command("host", "set", "--store", directory, "interface.dir", runtime)
            started = None
            try:
                command("host", "start", "--store", directory)
                started = json.loads(command("host", "status", "--store", directory).stdout)
                assert started["status"] == "ready" and started["store"] == store_id, started
                record = directory / "request.json"
                receipt = json.loads(command("session", "start", "--store", directory,
                                             "--record", record, "--key", "directory-start",
                                             "--connection", "codex", "--model", "gpt-5.5", "--workspace", root,
                                             message="Saved MySQL placement evidence").stdout)
                assert receipt["context"]["store"] == store_id, receipt
                command("request", "inspect", "--store", directory, "--key", "directory-start")
                command("request", "recover", "--store", directory, "--record", record, "--kind", "message")
                capture_routing(rui, directory, root, client_env)
            finally:
                if started is not None:
                    command("host", "pause", "--store", directory, "--instance", started["instance"])
                    released()

        preset_creation(rui, root / "cli-presets", good["store"], os.environ)
        released()
        empty_creation(rui, root / "empty-creation", good["store"], os.environ)
        released()

        attached_directory = root / "attached-host"
        attached_env = dict(os.environ, RUI_SETTINGS_MYSQL_URL=url)
        saved = subprocess.run([rui, "host", "set", "--store", str(attached_directory),
                                "store.mysql.url", "env:RUI_SETTINGS_MYSQL_URL"],
                               env=attached_env, capture_output=True, text=True, timeout=20)
        assert saved.returncode == 0, saved
        attached_creation(rui, attached_directory, root, attached_env,
                          scalar=lambda statement: int(sql(f"USE {database};" + statement)))
        released()

        for user, privileges in limited_logins:
            limited_password = secrets.token_hex(24)
            sql(f"CREATE USER '{user}'@'localhost' IDENTIFIED BY '{limited_password}';"
                f"GRANT {privileges} ON {database}.* TO '{user}'@'localhost'")
            limited_url = f"mysql://{user}:{limited_password}@{quote(socket, safe='')}/{database}"
            before = admission_snapshot()
            refused_host = launch(dict(good, store={"mysql": {"url": {"value": limited_url}}}))
            denied = frame_host.refusal(refused_host)
            assert denied["code"] == "mysql_login", denied
            assert "SELECT, INSERT, UPDATE" in denied["message"], denied
            out, err = frame_host.output(refused_host)
            assert limited_url.encode() not in out + err and limited_password.encode() not in out + err
            released()
            assert admission_snapshot() == before, f"limited login {privileges} changed durable state"
        lanes = int(sql(f"SELECT COUNT(*) FROM {database}.store_lane"))
        if lanes > 1:
            for limit in ("MAX_USER_CONNECTIONS", "MAX_CONNECTIONS_PER_HOUR"):
                crowded, crowded_password = "rui_full_" + secrets.token_hex(6), secrets.token_hex(24)
                limited_logins.append((crowded, "SELECT, INSERT, UPDATE"))
                sql(f"CREATE USER '{crowded}'@'localhost' IDENTIFIED BY '{crowded_password}' WITH {limit} {lanes - 1};"
                    f"GRANT SELECT, INSERT, UPDATE ON {database}.* TO '{crowded}'@'localhost'")
                crowded_url = f"mysql://{crowded}:{crowded_password}@{quote(socket, safe='')}/{database}"
                full = frame_host.refusal(launch(dict(good, store={"mysql": {"url": {"value": crowded_url}}})), [crowded_password])
                assert full["code"] == "mysql_unreachable" and limit in full["message"], full
                released()
        host = launch(good)
        assert ready(host) == store_id, "a Host restart changed the durable Store id"
        close(host)
        released()
        assert sql(f"SELECT store_selector FROM {database}.store") == database
        sql(f"UPDATE {database}.store SET store_selector='legacy-other-database'")
        before = admission_snapshot()
        refusal = frame_host.refusal(launch(good))
        assert refusal == {"code": "store_schema_behind",
                           "message": "the MySQL Store identity metadata or connection target is invalid"}, refusal
        released()
        assert admission_snapshot() == before, "mismatched selector admission wrote durable state"
        assert not sock.exists(), "the refused Host retained its socket"
        sql(f"UPDATE {database}.store SET store_selector='{database}'")
        host = launch(good)
        assert ready(host) == store_id, "the Store id changed across a Host restart"
        assert frame_host.post(sock, "inspect-session", request)["session"]["reference"] == session
        private(host)
        def connections():
            held = sql(f"SELECT ID FROM information_schema.PROCESSLIST WHERE DB='{database}'").splitlines()
            owner = sql(f"SELECT IS_USED_LOCK('{database}')")
            return held if len(held) == lanes and owner in held else None

        def kill(held):
            return ";".join(f"KILL CONNECTION {connection}" for connection in held)

        killed = connections()
        assert killed, "the Host does not hold one connection for each lane, with the Store lock on one of them"
        sql(kill(killed))
        def served():
            with contextlib.suppress(OSError, AssertionError):
                return frame_host.post(sock, "inspect-session", request)["session"]["reference"] == session
            return False
        host_process.wait_for(served, "the Host to serve again after its MySQL connection was killed", timeout=10)
        assert host.poll() is None, f"a lost connection ended the Host: {frame_host.output(host)!r}"
        def replaced():
            held = connections()
            return held if held and not set(held) & set(killed) else None

        replacements = host_process.wait_for(replaced, "the Host to replace every killed MySQL connection", timeout=10)

        def expect_fenced(child):
            code = child.wait(timeout=20)
            assert code == 1, f"a fenced MySQL Store exited {code}, not 1: {frame_host.output(child)!r}"
            out, err = frame_host.output(child)
            assert b"internal_unexpected" not in err, f"a fenced Host was reported as an internal fault: {err!r}"
            lines = out.decode().splitlines()
            assert len(lines) == 2 and lines[0].startswith("ready ") and json.loads(lines[1])["rui_start_error"]["code"] == "store_fenced", \
                f"missing named store_fenced exit: stdout={out!r} stderr={err[-4000:]!r}"
            released()

        advance = f"UPDATE {database}.store SET epoch=epoch+1 WHERE slot=1"
        sql(f"LOCK TABLES {database}.store WRITE;{advance};{kill(replacements)};UNLOCK TABLES")
        with contextlib.suppress(OSError, AssertionError):
            frame_host.post(sock, "inspect-session", request)
        expect_fenced(host)

        host = launch(good)
        assert ready(host) == store_id
        assert connections(), "the restarted Host does not hold one connection for each lane"
        sql(advance)
        with contextlib.suppress(OSError, AssertionError):
            frame_host.post(sock, "configure", dict(create, key="mysql-epoch-probe"))
        expect_fenced(host)
        preferences_bridge(rui, root / "preferences-bridge", good["store"], os.environ)
        released()
        print("MySQL settings document: readiness, Session round trip, stable id, selector repair and refusal, private credentials, mysql_login, mysql_unreachable, store_locked, stdin close, lost connection redone, store_fenced on reconnect and write")
    finally:
        primary = sys.exception()
        cleanup_errors = []
        for child in children:
            try:
                if child.poll() is None:
                    child.kill()
                frame_host.output(child)
            except Exception as error:
                cleanup_errors.append(error)
        for user, _ in limited_logins:
            try:
                sql(f"DROP USER IF EXISTS '{user}'@'localhost'")
            except Exception as error:
                cleanup_errors.append(error)
        try:
            sql(f"DROP DATABASE IF EXISTS {database}")
        except Exception as error:
            cleanup_errors.append(error)
        try:
            shutil.rmtree(root)
        except Exception as error:
            cleanup_errors.append(error)
        if cleanup_errors:
            if primary is not None:
                for error in cleanup_errors:
                    primary.add_note(f"MySQL fixture cleanup also failed: {error}")
            else:
                raise ExceptionGroup("MySQL fixture cleanup failed", cleanup_errors)


if __name__ == "__main__":
    host_process.enter()
    with live_engines.mysql_lease(os.environ):
        main()
        store_rounds_cases.run(*(str(pathlib.Path(arg).resolve()) for arg in sys.argv[1:3]))
