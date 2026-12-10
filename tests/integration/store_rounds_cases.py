#!/usr/bin/env python3
import asyncio
import json
import os
import secrets
import ssl
import subprocess
import tempfile
import threading
import time
from urllib.parse import quote

import h2_fixture
import os_semantics
import host_process
import live_engines
import settings_fixture as frame_host
import mysql_server

WIRE = frame_host.WIRE
OPERATIONS = 4
IDLE_AFTER = 2
IDLE_SECONDS = 5

# Each commit spends one write round trip reading the obligation facts its writes changed, because the Host decides
# `obligation_since` from them before it sends the UPDATE and COMMIT (#3493). That round trip replaced a recursive
# UPDATE that MySQL took 10-18 ms to plan.
# One agent's loop holds one Session's work at a time, so group commit (#3550) keeps no group open: each Access commits
# with its writes and the dispatch survey rides that COMMIT, as before groups. Groups hold only while the loop has
# another Session's work in custody, which this lane never has.
# A later operation's statements, and how many of them make MySQL derive an answer (`derived`), are exact budgets that
# only fall: the MySQL plan's end state is about 17 plain statements per model call and no derived ones.
BUDGET = {
    "statements": 102,
    "derived_statements": 42,
    "first_commits": 4,
    "first_write_round_trips": 10,
    "commits": 3,
    "write_round_trips": 8,
    "round_trips": 24,
    "idle_round_trips": 0,
}
FALLING = ("statements", "derived_statements", "first_commits", "first_write_round_trips", "commits", "write_round_trips", "idle_round_trips")


def notice(line):
    print(f"::notice title=Store round trips::{line}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and os.access(summary, os.W_OK):
        with open(summary, "a", encoding="utf-8") as file:
            file.write(f"- Store round trips: {line}\n")


class Relay:

    def __init__(self, listen, upstream):
        self.listen, self.upstream = listen, upstream
        self.queries = []
        self.lock = threading.Lock()
        self.ready = threading.Event()
        self.failure = None
        threading.Thread(target=self._run, daemon=True).start()
        assert self.ready.wait(10), "the MySQL relay did not start within 10 s"
        if self.failure is not None:
            raise RuntimeError(f"the MySQL relay could not listen on {listen}") from self.failure

    def _run(self):
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        try:
            loop.run_until_complete(os_semantics.start_unix_server(self._serve, self.listen))
        except BaseException as error:
            self.failure = error
            self.ready.set()
            return
        self.ready.set()
        loop.run_forever()

    def count(self):
        with self.lock:
            return len(self.queries)

    def since(self, start):
        with self.lock:
            return list(self.queries[start:])

    async def _serve(self, client_reader, client_writer):
        server_reader, server_writer = await os_semantics.open_unix_connection(self.upstream)

        async def upstream():
            buffer = b""
            while data := await client_reader.read(65536):
                buffer += data
                while len(buffer) >= 4:
                    length = int.from_bytes(buffer[:3], "little")
                    if len(buffer) < 4 + length:
                        break
                    sequence, payload = buffer[3], buffer[4:4 + length]
                    buffer = buffer[4 + length:]
                    if sequence == 0 and payload[:1] == b"\x03":
                        with self.lock:
                            self.queries.append(payload[1:].decode("utf-8", "replace"))
                server_writer.write(data)
                await server_writer.drain()
            server_writer.close()

        async def downstream():
            while data := await server_reader.read(65536):
                client_writer.write(data)
                await client_writer.drain()
            client_writer.close()

        await asyncio.gather(upstream(), downstream(), return_exceptions=True)


def statements(text):
    """Splits one message into statements at semicolons outside quoted literals (NO_BACKSLASH_ESCAPES: '' escapes)."""
    parts, start, quoted = [], 0, None
    for index, char in enumerate(text):
        if quoted:
            if char == quoted:
                quoted = None
        elif char in "'`\"":
            quoted = char
        elif char == ";":
            parts.append(text[start:index])
            start = index + 1
    parts.append(text[start:])
    return [part.strip() for part in parts if part.strip()]


def derived(statement):
    """Whether a statement asks MySQL to work out an answer, outside the four loop shapes: a point or range SELECT, a
    literal INSERT, an UPDATE by key. MySQL plans these by the statement, and they cost 0.5-5 ms where a plain one
    costs 0.1-0.3 ms."""
    words = " ".join(statement.upper().split())
    for head in ("START TRANSACTION", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE SAVEPOINT", "SET ", "DO "):
        if words.startswith(head):
            return False
    if words.startswith("INSERT") and " SELECT " in words:
        return True
    return words.startswith("WITH ") or any(mark in words for mark in ("(SELECT ", "( SELECT ", " GROUP BY ", "EXISTS", " UNION "))


def shape(queries):
    commits = write_round_trips = 0
    open_transaction = 0
    for text in queries:
        while text.lstrip().upper().startswith("SET "):
            text = text.split(";", 1)[1] if ";" in text else ""
        if open_transaction == 0 and not text.lstrip().startswith("START TRANSACTION"):
            continue
        open_transaction += 1
        statements = [part.strip().upper() for part in text.split(";")]
        if "COMMIT" in statements or "ROLLBACK" in statements:
            commits += "COMMIT" in statements
            write_round_trips += open_transaction
            open_transaction = 0
    return commits, write_round_trips


def run(rui, admin):
    socket = os.environ.get(live_engines.MYSQL_SOCKET)
    password = os.environ.get(live_engines.MYSQL_ROOT_PASSWORD)
    if not socket or not password:
        assert "mysql" not in os.environ.get(live_engines.REQUIRE, "").split(","), "CI required MySQL but did not supply it"
        print("Store round trips: skipped (no RUI_TEST_MYSQL_* server)")
        return
    measure(rui, admin, socket, password, "Store round trips")
    name = f"rui-proxysql-{os.getpid()}"
    # Docker opens both bind sources in the host mount namespace.
    config = tempfile.NamedTemporaryFile(dir=os.path.dirname(socket), prefix="rui-proxysql-", suffix=".cnf")
    proxy = mysql_server.proxy_socket_path(socket, name)
    try:
        mysql_server.start_proxy(name, socket, password, config.name)
        measure(rui, admin, proxy, password, "Store round trips behind ProxySQL")
    except BaseException:
        host_process.dispose_all(lambda: print(mysql_server.docker("logs", name, capture_output=True).stderr[-4000:]))
        raise
    finally:
        host_process.dispose_all(
            lambda: mysql_server.docker("rm", "--force", "--volumes", name, capture_output=True),
            lambda: os.unlink(proxy) if os.path.lexists(proxy) else None,
            config.close)


def measure(rui, admin, socket, password, label):
    root = host_process.canonical_fixture_root(tempfile.mkdtemp(prefix="rui-store-rounds-"))

    def sql(text):
        return subprocess.run([admin], input=text, text=True, capture_output=True, check=True).stdout.strip()

    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", root / "key.pem", "-out", root / "cert.pem",
                    "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"], check=True, capture_output=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    endpoint = h2_fixture.Endpoint(tls, 1, sse=True)
    threading.Thread(target=endpoint.serve_forever, daemon=True).start()
    relay = Relay(str(root / "relay.sock"), socket)

    database = "rui_rounds_" + secrets.token_hex(6)
    ddl = subprocess.run([rui, "store", "schema", "--engine", "mysql"], check=True, capture_output=True, text=True).stdout
    sql(f"CREATE DATABASE {database} CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_bin;USE {database};" + ddl)
    runtime = root / "run"
    runtime.mkdir(mode=0o700)
    sock = runtime / "rui.sock"
    preset = {"model": "gpt-6.1-sol", "effort": "low", "compactAt": 100000, "tools": [], "permissionMode": "ask", "label": "Rounds"}
    value = {"store": {"mysql": {"url": {"value": f"mysql://root:{quote(password, safe='')}@{quote(str(root / 'relay.sock'), safe='')}/{database}"}}},
             "interface": {"dir": str(runtime), "lifetime": "stdin"},
             "presets": {"rounds": preset},
             "network": {"caFile": str(root / "cert.pem")},
             "providers": {"openai": {"endpoint": f"https://localhost:{endpoint.server_address[1]}/v1/responses", "key": {"value": "sk-rounds"}}}}
    env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR") if key in os.environ}
    host = subprocess.Popen([rui, "host", "serve", "--settings", "-", "--test-call-ceiling", "1"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=open(root / "host.err", "wb"), env=env)
    host.stdin.write(frame_host.frame(value))
    host.stdin.flush()
    measured = {}
    try:
        frame_host.wait_for_host(sock, "", host)
        store = frame_host.host_info(sock, "")["store"]

        def post(route, **fields):
            return frame_host.post(sock, route, {"version": WIRE, "kind": route.replace("-", "_"), "store": store, **fields})

        ready = time.monotonic()
        counts = {}

        def window_closed():
            elapsed = time.monotonic() - ready
            if elapsed >= IDLE_AFTER:
                counts.setdefault("start", relay.count())
            if elapsed >= IDLE_AFTER + IDLE_SECONDS:
                counts["end"] = relay.count()
            return "end" in counts

        host_process.wait_for(window_closed, "the idle window", timeout=IDLE_AFTER + IDLE_SECONDS + 5)
        measured["idle_round_trips"] = counts["end"] - counts["start"]

        configured = post("configure", key="config", session="", preset="rounds",
                          configuration={"label": None, "workspace": str(root)})
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["answer"]["session"]

        per_operation = []
        for index in range(OPERATIONS):
            start = relay.count()
            key = f"message-{index}"
            sent = frame_host.post(sock, "message", {"version": WIRE, "kind": "message", "store": store, "key": key, "session": session,
                                                     "text": {"state": "value", "value": f"rounds-{index}"}},
                                   extra=b"X-Rui-Environment-Bytes: 0\r\n")
            assert sent["answer"]["status"] == "accepted", sent
            since = None

            def completed():
                nonlocal since
                assert host.poll() is None, "the Host exited"
                reply = post("observe-command", key=key, since=since)
                since = reply.get("since")
                observed = reply.get("observation")
                result = observed.get("result") if observed is not None else None
                assert result is None or result["status"] == "completed", observed
                return result is not None

            host_process.wait_for(completed, f"operation {index} to finish", timeout=60, interval=0.05)
            queries = relay.since(start)
            commits, write_round_trips = shape(queries)
            parts = [part for query in queries for part in statements(query)]
            per_operation.append({"round_trips": len(queries), "commits": commits, "write_round_trips": write_round_trips,
                                  "statements": len(parts), "derived_statements": sum(map(derived, parts))})
        for name in ("round_trips", "commits", "write_round_trips", "statements", "derived_statements"):
            print(f"{label}: {name} per operation {[operation[name] for operation in per_operation]}")
        first, later = per_operation[0], per_operation[1:]
        measured["first_commits"] = first["commits"]
        measured["first_write_round_trips"] = first["write_round_trips"]
        for name in ("commits", "write_round_trips", "statements", "derived_statements"):
            values = {operation[name] for operation in later}
            assert len(values) == 1, f"later operations differ in {name}: {sorted(values)}"
            measured[name] = values.pop()
        measured["round_trips"] = max(operation["round_trips"] for operation in per_operation)
    finally:
        host_process.close_stdin(host)
        try:
            host.wait(timeout=30)
        except subprocess.TimeoutExpired:
            host.kill()
        try:
            sql(f"DROP DATABASE IF EXISTS {database}")
        except subprocess.CalledProcessError:
            pass
    print(f"{label}: " + json.dumps(measured))
    failures = []
    for name, bound in BUDGET.items():
        if measured[name] > bound:
            failures.append(f"{name} is {measured[name]}, above its budget {bound}")
        elif name in FALLING and measured[name] < bound:
            notice(f"{label}: {name} fell to {measured[name]}: lower its budget from {bound}")
    assert not failures, f"{label}: " + "; ".join(failures)
