"""Run under mysql_native.py run --root ROOT -- python3 THIS --rui LANES BIN [--rui LANES BIN]."""

import argparse
from contextlib import ExitStack, contextmanager
import json
import multiprocessing
import os
from pathlib import Path
import re
import selectors
import shlex
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from urllib.parse import quote, urlsplit

import h2_fixture
import host_process
import live_engines
import model_fixture
import os_semantics

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
from loop_cost import Mysql


RELEASE = ("delayed", "vanished")
FOREIGN = ("foreign", "unproved")
LOST_COMMIT = ("commit", "unproved")
FENCES = ("exhaust", "reload-error") + FOREIGN
SIBLINGS = ("greeting", "backpressure")
MULTI = SIBLINGS + ("reload-query", "reload-result")
MOMENTS = ("before", "commit", "result", "reconnect", "acquire") + RELEASE + FENCES + MULTI


class Link:
    def __init__(self, client, server):
        self.client = client
        self.server = server
        self.lane = None
        self.unsaved = 0
        self.connection_id = None
        self.buffers = {client: bytearray(), server: bytearray()}

    def packets(self, source):
        data = self.buffers[source]
        block = source.recv(65536)
        if not block:
            raise EOFError
        data.extend(block)
        while len(data) >= 4:
            end = 4 + int.from_bytes(data[:3], "little")
            if len(data) < end:
                break
            yield bytes(data[:end])
            del data[:end]


PRESSURE_BYTES = 256 * 1024


class Cut:
    def __init__(self, moment, mysql, control, loop):
        self.control = control
        self.loop = loop
        self.pending = None
        self.predecessor = None
        self.exclusion = None
        self.held = None
        self.moment = moment
        self.mysql = mysql
        self.target = None
        self.opened = set()
        self.events = []

    def commit_without_reply(self, server, packet):
        fence = re.search(rb"UPDATE store_lane SET commit_seq=IF\(commit_seq=(\d+)[^;]* WHERE lane=(\d+);", packet)
        assert fence, "COMMIT missing its lane fence"
        previous, lane = map(int, fence.groups())
        server.sendall(packet)
        server.shutdown(socket.SHUT_WR)
        while server.recv(65536):
            pass
        saved = self.mysql.sql(f"SELECT commit_seq FROM {self.mysql.database}.store_lane WHERE lane={lane}")
        assert int(saved) == previous + 1, (lane, previous, saved)
        self.events.append("commit")

    def hold(self, link, greeting=None):
        self.loop.unregister(link.client)
        self.held = link, greeting
        self.events.append(self.moment)
        self.control.send(self.target.lane)

    def resume(self):
        link, greeting = self.held
        if greeting:
            link.client.sendall(greeting)
        else:
            data = link.buffers[link.client]
            remaining = 4 + int.from_bytes(data[:3], "little") - len(data)
            queued = link.client.recv(remaining, socket.MSG_PEEK)
            assert 0 < len(queued) < remaining, ("Expected blocked replay", len(queued), remaining)
        self.loop.register(link.client, selectors.EVENT_READ, link)
        self.held = None

    def check_pressure(self, link):
        if self.moment != "backpressure" or self.pending is not link:
            return
        data = link.buffers[link.client]
        if len(data) >= 4 and int.from_bytes(data[:3], "little") > PRESSURE_BYTES:
            self.pending = None
            self.hold(link)

    def exclusion_query(self, link, sql, packet):
        if self.events == ["before", "acquire", "reconnect"] and sql.startswith(b"KILL "):
            session = self.predecessor.connection_id
            assert sql.startswith(f"KILL {session};".encode()), sql[:40]
            self.exclusion = link
            self.events.append(self.moment)
            if self.moment == "vanished":
                self.mysql.sql(f"KILL {session}")
            else:
                body = f"KILL {session};SELECT {session}".encode()
                return (len(body) + 1).to_bytes(3, "little") + packet[3:5] + body
        elif self.exclusion and sql.startswith(b"SELECT IS_USED_LOCK("):
            assert link is self.exclusion, "Expected the rechecks on the final session"
            self.events.append("rechecked")
            self.exclusion = None
        return packet

    def inserts_run(self, sql):
        for action in re.finditer(rb"INSERT INTO action_operation\([^)]+\) VALUES\(\d+,\d+,\d+,([^,]+),", sql):
            session = action[1]
            if session in self.opened:
                return True
            self.opened.add(session)
        return False

    def query(self, link, packet):
        sql = packet[5:]
        if self.moment in RELEASE:
            packet = self.exclusion_query(link, sql, packet)
        if link.lane is None and (owner := re.search(rb"JOIN store_lane l ON l.lane=(\d+)", sql)):
            link.lane = int(owner[1])
        chosen = self.moment != "backpressure" or link.unsaved > PRESSURE_BYTES
        link.unsaved = 0 if b"COMMIT;" in sql else link.unsaved + len(sql)
        if self.target is None and self.inserts_run(sql) and chosen:
            self.target = link
            if self.moment not in (*LOST_COMMIT, "result"):
                self.events.append("before")
                return False
        if link is self.target and self.moment in LOST_COMMIT and b";COMMIT;" in sql:
            self.commit_without_reply(link.server, packet)
            return False
        if self.events == ["before"] and link.lane == self.target.lane:
            if self.moment in ("acquire", *RELEASE) and b"GET_LOCK(" in sql and b"l.commit_seq" in sql:
                self.pending = link
            if b" AS ceiling," in sql and b" FROM store_lane m) AS mark" in sql:
                if self.moment == "reload-query":
                    link.server.sendall(packet[:len(packet) // 2])
                    self.events.append(self.moment)
                    return False
                if self.moment == "reload-error":
                    self.events.append(self.moment)
                    packet = packet.replace(b"FROM store_lane m", b"FROM no_such_db m", 1)
                if self.moment in ("reload-result", "backpressure"):
                    self.pending = link
        link.server.sendall(packet)
        return True

    def forward(self, link, source, packet):
        if source is link.client:
            if packet[3:5] == b"\x00\x03":
                return self.query(link, packet)
            link.server.sendall(packet)
            return True
        body = packet[4:]
        if link.connection_id is None and packet[3:5] == b"\x00\x0a":
            assert self.held is None, "Host replaced the stalled connection before release"
            offset = body.index(0, 1) + 1
            link.connection_id = int.from_bytes(body[offset:offset + 4], "little")
            if (self.events == ["before"] and self.moment in ("greeting", "foreign") or
                    self.events == ["commit"] and self.moment == "unproved"):
                self.hold(link, packet)
                return True
            if (self.moment in RELEASE and self.events == ["before", "acquire"] or
                    self.moment == "exhaust" and self.events or self.moment == "reconnect" and len(self.events) == 1):
                link.client.sendall(packet[:8])
                self.events.append("reconnect")
                return False
        if self.pending is link and self.moment in ("acquire", *RELEASE):
            if b"commit_seq" not in body:
                return True
            holder = self.mysql.sql(f"SELECT IS_USED_LOCK({lock_name(self.mysql, link.lane)})")
            assert int(holder) == link.connection_id, (holder, link.connection_id)
            self.predecessor = link
            self.pending = None
            self.events.append("acquire")
            return False
        truncate = (link is self.target and self.moment == "result" or
                    link is self.pending and self.moment == "reload-result")
        if truncate and body.startswith(b"\x03def"):
            link.client.sendall(packet[:len(packet) // 2])
            self.events.append(self.moment)
            return False
        link.client.sendall(packet)
        return True


def scripted_reply(request, root, large):
    items = request["input"]
    tag = next(item["content"][-1]["text"] for item in items if item.get("role") == "user")
    outputs = [item for item in items if item.get("type") == "function_call_output"]
    setup = tag + "-open"
    marker = tag + "-call"
    if not outputs:
        return h2_fixture.NamedAnswer(
            model_fixture.sse_tool_calls(tag + "-setup", [model_fixture.shell_open(setup, root)]), tag + "-setup")
    if len(outputs) == 1:
        args = {"description": "Record this call"}
        if large and tag == "loss-0":
            args["stdin"] = "\x01" * (80 * 1024)
        call = model_fixture.shell_run(marker, model_fixture.shell_id(request, setup),
                                       f"echo {marker} >> runs && echo {marker}", **args)
        return h2_fixture.NamedAnswer(model_fixture.sse_tool_calls(tag + "-tool", [call]), tag + "-tool")
    assert [item["call_id"] for item in outputs] == [setup, marker] and marker in str(outputs[1]["output"]), outputs
    return h2_fixture.NamedAnswer(
        model_fixture.sse_answer(tag + "-answer", tag + "-r", tag + "-m", tag)[0], tag + "-answer")


def serve(control, address, upstream, certs, moment, mysql, root):
    release = threading.Event()
    provider_errors = []
    lock = threading.Lock()

    def reply(request, stream):
        try:
            assert release.wait(10), "Messages were never released"
            return scripted_reply(request, root, moment == "backpressure")
        except Exception as error:
            with lock:
                provider_errors.append(f"provider stream {stream}: {error!r}")
            raise

    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(certs / "cert", certs / "key")
    tls.set_alpn_protocols(["h2"])
    with (selectors.DefaultSelector() as loop, os_semantics.unix_stream() as listener,
          h2_fixture.Endpoint(tls, 1, script=reply) as endpoint):
        cut = Cut(moment, mysql, control, loop)
        listener.bind(address)
        listener.listen()
        for owner in (control, listener, endpoint):
            loop.register(owner, selectors.EVENT_READ)
        control.send(endpoint.server_address[1])
        while True:
            for key, _ in loop.select():
                source = key.fileobj
                if source is control:
                    command = control.recv()
                    if command == "resume":
                        cut.resume()
                    elif command == "release":
                        release.set()
                    else:
                        with lock:
                            control.send((cut.events, provider_errors))
                        return
                elif source is endpoint:
                    endpoint.handle_request()
                elif source is listener:
                    client, _ = listener.accept()
                    server = os_semantics.unix_stream()
                    server.connect(upstream)
                    link = Link(client, server)
                    for peer in link.buffers:
                        peer.settimeout(3)
                        loop.register(peer, selectors.EVENT_READ, link)
                elif source.fileno() >= 0:
                    link = key.data
                    try:
                        for packet in link.packets(source):
                            if not cut.forward(link, source, packet):
                                break
                        else:
                            if source is link.client:
                                cut.check_pressure(link)
                            continue
                    except (EOFError, ConnectionError):
                        pass
                    for peer in link.buffers:
                        loop.unregister(peer)
                        if link is not cut.predecessor or peer is not link.server:
                            peer.close()


@contextmanager
def proxy(*args):
    parent, child = multiprocessing.Pipe()
    process = multiprocessing.get_context("spawn").Process(target=serve, args=(child, *args))
    with parent, child:
        process.start()
        child.close()
        try:
            assert parent.poll(5), "Proxy startup timed out"
            yield parent, parent.recv()
        finally:
            if process.is_alive():
                process.kill()
            process.join()
            process.close()


def messages(ready, lanes, deadline):
    def request(kind, **fields):
        return h2_fixture.closed_host_request(ready["socket"], ready["store"], kind,
                                              deadline=deadline, **fields)["answer"]

    config = dict(h2_fixture.codex_wait_configuration(), tools=["shell"], permissionMode="bypass")
    sessions = {}
    for i in range(4 * lanes):
        tag = f"loss-{i}"
        sessions[tag] = request("configure", session="", key="configure-" + tag, configuration=config)["session"]
    accepted = []
    for tag, session in sessions.items():
        answer = request("message", session=session, key=tag, text={"state": "value", "value": tag})
        assert answer["status"] == "accepted", answer
        accepted.append((tag, session, str(answer["admission"])))
    return accepted


def rows(mysql, query):
    result = mysql.sql(f"USE {mysql.database};{query}")
    return sorted(tuple(line.split("\t")) for line in result.splitlines())


def wait_for_turns(mysql, accepted, deadline):
    expected = sorted(accepted)

    def completed():
        return rows(mysql, "SELECT a.command_key,t.session_ref,a.admission_id FROM admission a "
                    "JOIN turn t ON t.turn_id=a.turn_id AND t.session_ref=a.session_ref "
                    "WHERE t.outcome_code='completed'")

    host_process.wait_for(completed, "all accepted Messages to complete", deadline=deadline,
                          ready=lambda observed: observed == expected)


def runs(root):
    path = root / "runs"
    return path.read_text().splitlines() if path.exists() else []


def saved(mysql, root, accepted):
    checks = {
        "admissions": (rows(mysql, "SELECT command_key,session_ref,admission_id FROM admission"), accepted),
        "turns": (rows(mysql, "SELECT session_ref,outcome_code FROM turn"),
                  [(session, "completed") for _, session, _ in accepted]),
        "calls": (rows(mysql, "SELECT session_ref,request_id,resolution_code FROM model_call"),
                  [(session, tag + suffix, code) for tag, session, _ in accepted
                   for suffix, code in (("-setup", "tool_proposals"), ("-tool", "tool_proposals"), ("-answer", "answer"))]),
        "actions": (rows(mysql, "SELECT a.session_ref,m.request_id,a.resolution_code,a.resolution_content_id IS NOT NULL "
                                "FROM action_operation a LEFT JOIN model_call m ON m.operation_id=a.parent_operation_id"),
                    [(session, tag + suffix, "succeeded", "1") for tag, session, _ in accepted for suffix in ("-setup", "-tool")]),
        "runs": (sorted(runs(root)),
                 [tag + "-call" for tag, _, _ in accepted]),
    }
    return [f"{name}: {actual} expected {sorted(expected)}" for name, (actual, expected) in checks.items()
            if actual != sorted(expected)]


def home(session, lanes):
    value = 0xcbf29ce484222325
    for byte in session.encode():
        value = ((value ^ byte) * 0x100000001b3) % (1 << 64)
    return value % lanes


def check_unproved(mysql, root, accepted, lanes, blocked):
    admitted = set(rows(mysql, "SELECT a.session_ref,m.request_id FROM action_operation a "
                        "JOIN model_call m ON m.operation_id=a.parent_operation_id WHERE a.attempt_ordinal > 0"))
    held = {tag + "-call" for tag, session, _ in accepted
            if (session, tag + "-tool") in admitted and home(session, lanes) == blocked}
    assert held, "No Bash attempt was saved on the lost connection"
    unexpected = held.intersection(runs(root))
    assert not unexpected, f"Bash ran without proof of its save: {unexpected}"


def exercise_sibling(ready, accepted, lanes, blocked, deadline):
    session = next(session for _, session, _ in accepted if home(session, lanes) != blocked)
    for _ in range(2):
        result = h2_fixture.closed_host_request(ready["socket"], ready["store"], "inspect_session",
                                                session=session, deadline=deadline)
        assert result["session"]["reference"] == session, result


def lock_name(mysql, lane):
    name = f"'{mysql.database}'"
    return f"SHA2(CONCAT({name},'#{lane}'),224)" if lane else name


@contextmanager
def foreign_owner(mysql, lane):
    with subprocess.Popen([*mysql.command, "--unbuffered"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as owner:
        try:
            owner.stdin.write(f"SELECT GET_LOCK({lock_name(mysql, lane)}, 3);\n")
            owner.stdin.flush()
            assert owner.stdout.readline().strip() == "1", "Foreign session did not acquire the lock"
            yield
        finally:
            host_process.close_stdin(owner)


def run_case(binary, lanes, moment, certs, url, client, upstream):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="loss-"))).resolve()
        runtime = stack.enter_context(host_process.short_interface_directory())
        address = str(runtime / "mysql.sock")
        store = root / "store"
        store.mkdir(mode=0o700)
        (root / ".git").mkdir()
        mysql = Mysql(url, client)
        mysql.create(binary)
        stack.callback(mysql.drop)
        control, port = stack.enter_context(proxy(address, upstream, certs, moment, mysql, root))
        env = dict(os.environ, HOME=str(root), RUI_LOSS_URL=f"mysql://root:{urlsplit(url).password}"
                   f"@{quote(address, safe='')}/{mysql.database}")

        def cli(*args, timeout=5):
            result = subprocess.run([binary, *args], env=env, text=True, capture_output=True, timeout=timeout)
            assert result.returncode == 0, (args, result.stderr)
            return result.stdout

        cli("host", "set", "--store", store, "store.mysql.url", "env:RUI_LOSS_URL")
        cli("host", "set", "--store", store, "interface.dir", runtime)
        args = [binary, "host", "serve", "--store", store, "--set", "providers={}",
                "--set", f"providers.codex.endpoint=https://localhost:{port}/responses",
                "--set", "providers.codex.unauthenticated=true", "--set", f"network.caFile={certs}/cert",
                "--set", f"interface.dir={runtime}"]
        host, ready = host_process.start_ready_process(args, env=env, required_fields={"execution": "enabled"})
        stack.callback(host_process.stop_process, host)
        diagnostics = host_process.HostDiagnostics(host)

        def commits():
            return [int(value) for value in mysql.sql(
                f"SELECT commit_seq FROM {mysql.database}.store_lane ORDER BY lane").splitlines()]

        deadline = time.monotonic() + (20 if moment == "backpressure" else 7)
        accepted = messages(ready, lanes, deadline)
        before = commits()
        assert len(before) == lanes, (lanes, before)
        control.send("release")
        problems = []
        try:
            if moment in SIBLINGS or moment in FOREIGN:
                assert control.poll(5), f"Never reached {moment}"
                blocked = control.recv()
                assert blocked in range(lanes), blocked
                if moment in FOREIGN:
                    stack.enter_context(foreign_owner(mysql, blocked))
                else:
                    exercise_sibling(ready, accepted, lanes, blocked, min(deadline, time.monotonic() + 3))
                control.send("resume")
            if moment in FENCES:
                assert host.wait(timeout=10) == 1
                output = host.stdout.read()
                assert json.loads(output)["rui_start_error"]["code"] == "store_fenced", output
                if moment == "unproved":
                    check_unproved(mysql, root, accepted, lanes, blocked)
            else:
                wait_for_turns(mysql, accepted, deadline)
                cli("host", "pause", "--store", store)
                assert host.wait(timeout=3) == 0
        except (AssertionError, subprocess.TimeoutExpired, TimeoutError) as error:
            problems.append(f"Host status {host.poll()}, {error}, {bytes(diagnostics.stderr_tail[-1800:])}")
        control.send("finish")
        assert control.poll(3), "Proxy did not finish"
        events, provider_errors = control.recv()
        problems.extend(provider_errors)
        expected = [moment] if moment in ("before", "commit", "result") else ["before", moment]
        if moment == "unproved":
            expected = ["commit", moment]
        if moment in RELEASE:
            expected = ["before", "acquire", "reconnect", moment, "rechecked"]
        if moment == "exhaust":
            expected = ["before"] + ["reconnect"] * 3
        if events != expected:
            problems.append(f"unexpected cuts {events}, expected {expected}")
        if moment not in FENCES:
            after = commits()
            if len(after) != lanes or any(b >= a for b, a in zip(before, after)):
                problems.append(f"inactive lane {before} -> {after}")
            problems.extend(saved(mysql, root, accepted))
        assert not problems, "\n".join(problems)


def main(client):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rui", nargs=2, action="append", required=True, metavar=("LANES", "BIN"))
    parser.add_argument("--moment", choices=MOMENTS)
    args = parser.parse_args()
    binaries = [(int(lanes), Path(binary)) for lanes, binary in args.rui]
    if args.moment in MULTI and all(lanes == 1 for lanes, _ in binaries):
        parser.error("this case requires a binary with more than one lane")
    socket_path, password = (os.environ.get(name) for name in live_engines.MYSQL_START[:2])
    if not socket_path or not password:
        assert "mysql" not in os.environ.get(live_engines.REQUIRE, "").split(","), "CI required MySQL but did not supply it"
        print("MySQL connection loss: skipped (no RUI_TEST_MYSQL_* server)")
        return
    started = time.monotonic()
    failed = []
    with tempfile.TemporaryDirectory() as folder:
        certs = Path(folder)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", certs / "key",
                        "-out", certs / "cert", "-days", "1", "-subj", "/CN=localhost", "-addext",
                        "subjectAltName=DNS:localhost"], capture_output=True, check=True)
        login = certs / "client.cnf"
        login.touch(mode=0o600)
        login.write_text(f'[client]\nuser=root\npassword="{password}"\nsocket="{socket_path}"\n')
        client = client or shlex.join(
            ["mysql", f"--defaults-extra-file={login}", "--batch", "--skip-column-names"])
        native = f"mysql://root:{password}@localhost/", client, socket_path
        for lanes, binary in binaries:
            for moment in ([args.moment] if args.moment else MOMENTS):
                if moment in MULTI and lanes == 1:
                    continue
                start = time.monotonic()
                try:
                    run_case(binary.resolve(), lanes, moment, certs, *native)
                except Exception:
                    failed.append((lanes, moment))
                    traceback.print_exc()
                    print("FAIL", lanes, moment, file=sys.stderr, flush=True)
                else:
                    print("PASS", lanes, moment, round(time.monotonic() - start, 2), flush=True)
    print(f"Matrix finished in {time.monotonic() - started:.2f}s", flush=True)
    if failed:
        sys.exit(f"Failed cases: {failed}")


if __name__ == "__main__":
    supplied_client = os.environ.get("RUI_MYSQL_CLIENT")
    host_process.enter()
    with live_engines.mysql_lease(os.environ):
        main(supplied_client)
