#!/usr/bin/env python3
import asyncio
from concurrent.futures import Future
from contextlib import contextmanager
import json
import os
import secrets
import socket
import ssl
import subprocess
import tempfile
import threading
import time
from urllib.parse import quote

import os_semantics
import host_process
import live_engines
import settings_fixture as frame_host
import mysql_server

WIRE = frame_host.WIRE
OPERATIONS = 4
IDLE_AFTER = 2
IDLE_SECONDS = 5
IDLE_SAMPLE_TIMEOUT = 12
RELAY_START_TIMEOUT = 10

BUDGET = {
    "statements": 53,
    "derived_statements": 14,
    "first_commits": 4,
    "first_write_round_trips": 10,
    "commits": 3,
    "write_round_trips": 8,
    "round_trips": 24,
    "idle_round_trips": 0,
}
VARYING = ("round_trips",)


class Relay:

    def __init__(self, listen, upstream):
        self.listen, self.upstream = listen, upstream
        self.queries = []
        self.lock = threading.Lock()
        self.ready = Future()
        self.stop = Future()
        self.failure = None
        self.thread = threading.Thread(target=self._run, daemon=True)

    def start(self):
        self.thread.start()
        try:
            self.ready.result(timeout=RELAY_START_TIMEOUT)
        except TimeoutError as error:
            raise AssertionError(f"the MySQL relay did not start within {RELAY_START_TIMEOUT} s") from error
        except Exception as error:
            raise RuntimeError(f"the MySQL relay could not listen on {self.listen}") from error

    def _record_failure(self, error):
        if self.failure is None:
            self.failure = error
        elif self.failure is not error:
            self.failure.add_note(host_process.cleanup_failure(error))
            for note in getattr(error, "__notes__", ()):
                self.failure.add_note(note)

    def _run(self):
        try:
            asyncio.run(self._listen())
        except BaseException as error:
            if self.ready.done():
                self._record_failure(error)
            else:
                self.ready.set_exception(error)

    async def _listen(self):
        server = await asyncio.wait_for(os_semantics.start_unix_server(self._serve, self.listen), timeout=RELAY_START_TIMEOUT)
        try:
            self.ready.set_result(None)
            await asyncio.wrap_future(self.stop)
        finally:
            server.close()

    def close(self):
        if self.thread.ident is None:
            return
        self.stop.set_result(None)
        self.thread.join(timeout=5)
        assert not self.thread.is_alive(), "the MySQL relay thread did not retire"
        if self.failure is not None:
            raise self.failure

    def count(self):
        with self.lock:
            return len(self.queries)

    def since(self, start):
        with self.lock:
            return list(self.queries[start:])

    def _abort(self, writer):
        transport = writer.transport
        if writer.is_closing() and not transport.get_write_buffer_size():
            return

        def unblock():
            if transport.get_write_buffer_size():
                writer.get_extra_info("socket").shutdown(socket.SHUT_RDWR)

        try:
            transport.abort()
        except BaseException as error:
            host_process.dispose_all(unblock, writer.close)
            self._record_failure(error)

    async def _serve(self, client_reader, client_writer):
        buffer = b""

        def observe(data):
            nonlocal buffer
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

        async def forward(reader, writer, inspect=None):
            while data := await reader.read(65536):
                if inspect is not None:
                    inspect(data)
                writer.write(data)
                await writer.drain()
            writer.close()

        writers = [client_writer]
        try:
            async with asyncio.TaskGroup() as directions:
                server_reader, server_writer = await os_semantics.open_unix_connection(self.upstream)
                writers.append(server_writer)
                directions.create_task(forward(client_reader, server_writer, observe))
                directions.create_task(forward(server_reader, client_writer))
            for writer in writers:
                try:
                    await writer.wait_closed()
                except Exception as error:
                    self._record_failure(error)
        except BaseExceptionGroup as failures:
            for error in failures.exceptions:
                self._record_failure(error)
        finally:
            for writer in writers:
                self._abort(writer)


def statements(text):
    # MySQL (NO_BACKSLASH_ESCAPES): '' escapes a quote inside a literal.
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


def plumbing(statement):
    # MySQL: a text-protocol EXECUTE takes its parameters from user variables that a SET assigns.
    words = " ".join(statement.upper().split())
    return words.startswith("PREPARE ") or words.startswith("SET @")


def prepared_names(queries, known):
    for part in (part for query in queries for part in statements(query)):
        words = part.split()
        if len(words) > 3 and words[0].upper() == "PREPARE":
            known[words[1]] = derived(part.split("'", 1)[1].replace("''", "'"), known)


def derived(statement, prepared):
    # MySQL: statements beyond a point or range SELECT, a literal INSERT and an UPDATE by key are planned
    # per statement and cost 0.5-5 ms where a plain one costs 0.1-0.3 ms.
    words = " ".join(statement.upper().split())
    if words.startswith("EXECUTE "):
        return prepared[statement.split()[1]]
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


def idle_round_trips(count, clock):
    def sample_after(seconds, description):
        started = clock.monotonic()
        host_process.wait_for(lambda: clock.monotonic() - started >= seconds, description,
                              timeout=IDLE_SAMPLE_TIMEOUT, clock=clock)
        return count()

    baseline = sample_after(IDLE_AFTER, "the idle warmup")
    return sample_after(IDLE_SECONDS, "the idle window") - baseline


def wait_for_host_exit(host, timeout):
    status = host.wait(timeout=timeout)
    assert status == 0, f"the Host exited with status {status} after stdin closed"


@contextmanager
def round_trip_fixture(rui, admin, socket, password, *, parent=None, exit_timeout=30):
    import h2_fixture

    database = "rui_rounds_" + secrets.token_hex(6)

    def sql(text):
        return subprocess.run([admin], input=text, text=True, capture_output=True, check=True).stdout.strip()

    def drop_database():
        try:
            sql(f"DROP DATABASE IF EXISTS {database}")
        except subprocess.CalledProcessError as error:
            error.add_note(f"Failed to drop the round-trip database {database}")
            raise

    directory = tempfile.TemporaryDirectory(prefix="rui-store-rounds-", dir=parent)
    disposals = [directory.cleanup]
    try:
        root = host_process.canonical_fixture_root(directory.name)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", root / "key.pem", "-out", root / "cert.pem",
                        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"], check=True, capture_output=True)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(root / "cert.pem", root / "key.pem")
        tls.set_alpn_protocols(["h2"])
        endpoint = h2_fixture.Endpoint(tls, 1, sse=True)
        disposals.append(endpoint.retire)
        endpoint.daemon_threads = False
        endpoint.start()
        relay = Relay(str(root / "relay.sock"), socket)
        disposals.append(relay.close)
        relay.start()

        ddl = subprocess.run([rui, "store", "schema", "--engine", "mysql"], check=True, capture_output=True, text=True).stdout
        sql(f"CREATE DATABASE {database} CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_bin")
        disposals.append(drop_database)
        sql(f"USE {database};" + ddl)
        runtime = root / "run"
        runtime.mkdir(mode=0o700)
        sock = runtime / "rui.sock"
        preset = {"model": "gpt-6.1-sol", "effort": "low", "compactAt": 100000, "tools": [], "permissionMode": "ask", "label": "Rounds"}
        value = {"store": {"mysql": {"url": {"value": f"mysql://root:{quote(password, safe='')}@{quote(relay.listen, safe='')}/{database}"}}},
                 "interface": {"dir": str(runtime), "lifetime": "stdin"},
                 "presets": {"rounds": preset},
                 "network": {"caFile": str(root / "cert.pem")},
                 "providers": {"openai": {"endpoint": f"https://localhost:{endpoint.server_address[1]}/v1/responses", "key": {"value": "sk-rounds"}}}}
        env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR") if key in os.environ}
        log = open(root / "host.err", "wb")
        disposals.append(log.close)
        host = subprocess.Popen([rui, "host", "serve", "--settings", "-", "--test-call-ceiling", "1"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=log, env=env)
        disposals.append(lambda: host_process.stop_process(host))
        disposals.append(lambda: wait_for_host_exit(host, exit_timeout))
        disposals.append(lambda: host_process.close_stdin(host))
        host.stdin.write(frame_host.frame(value))
        host.stdin.flush()
        frame_host.wait_for_host(sock, "", host)

        def completed(reference):
            assert host.poll() is None, "the Host exited"
            outcome = sql(f"SELECT t.outcome_code FROM {database}.admission a JOIN {database}.turn t "
                          f"ON t.turn_id=a.turn_id WHERE a.admission_id={reference} AND t.outcome_code IS NOT NULL")
            assert outcome in ("", "completed"), outcome
            return outcome

        yield root, sock, relay, completed
    finally:
        host_process.dispose_all(*reversed(disposals))


def measure(rui, admin, socket, password, label):
    with round_trip_fixture(rui, admin, socket, password) as (root, sock, relay, completed):
        measured = {}
        store = frame_host.host_info(sock, "")["store"]

        def post(route, **fields):
            return frame_host.post(sock, route, {"version": WIRE, "kind": route.replace("-", "_"), "store": store, **fields})

        measured["idle_round_trips"] = idle_round_trips(relay.count, time)

        configured = post("configure", key="config", session="", preset="rounds",
                          configuration={"label": None, "workspace": str(root)})
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["answer"]["session"]

        per_operation = []
        prepared = {}
        prepared_names(relay.since(0), prepared)
        for index in range(OPERATIONS):
            start = relay.count()
            key = f"message-{index}"
            sent = frame_host.post(sock, "message", {"version": WIRE, "kind": "message", "store": store, "key": key, "session": session,
                                                     "text": {"state": "value", "value": f"rounds-{index}"}},
                                   extra=b"X-Rui-Environment-Bytes: 0\r\n")
            assert sent["answer"]["status"] == "accepted", sent
            reference = sent["answer"]["admission"]
            host_process.wait_for(lambda: completed(reference), f"operation {index} to finish", timeout=60, interval=0.05)
            queries = relay.since(start)
            commits, write_round_trips = shape(queries)
            prepared_names(queries, prepared)
            parts = [part for query in queries for part in statements(query) if not plumbing(part)]
            per_operation.append({"round_trips": len(queries), "commits": commits, "write_round_trips": write_round_trips,
                                  "statements": len(parts), "derived_statements": sum(derived(part, prepared) for part in parts)})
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
        failures = []
        for name, bound in BUDGET.items():
            if measured[name] > bound:
                failures.append(f"{name} is {measured[name]}, above its budget {bound}")
            elif name not in VARYING and measured[name] < bound:
                failures.append(f"{name} fell to {measured[name]}: lower its budget from {bound} so the saving stays")
        assert not failures, f"{label}: " + "; ".join(failures)
    print(f"{label}: " + json.dumps(measured))
