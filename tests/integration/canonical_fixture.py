import collections
import json
import os
import pathlib
import re
import os_semantics
import socket
import socketserver
import subprocess
import threading
import types

import host_process
import model_fixture as fixture


ERROR = {"version": host_process.WIRE_VERSION, "type": "invocation_error", "code": "canonical_store_failure"}


ERROR_BYTES = json.dumps(ERROR, separators=(",", ":")).encode()


def invoke(home, *args, input=None):
    return subprocess.run([str(fixture.RUI), *map(str, args)],
        env={**os.environ, "HOME": str(home)}, capture_output=True, text=True, timeout=20, input=input)


def announced(result):
    first = result.stderr.splitlines()[0] if result.stderr else ""
    match = re.fullmatch(r"request: (\S+) \(wait: rui request wait \1; if unconfirmed: rui request recover \1\)", first)
    assert match, result
    assert result.stderr.count("request: ") == 1, result
    return match[1]


Rule = collections.namedtuple("Rule", "route rewrite before_forward match_record beside exchanges mutations")


class ReplyProxy(socketserver.ThreadingMixIn, os_semantics.UnixStreamServer):
    def __init__(self, host, route=None, rewrite=None, *, before_forward=None, match_record=None, beside=None):
        self.path = pathlib.Path(host.rui_ready_fields["socket"])
        self.backend = self.path.with_name("=" + self.path.name[1:])
        self.rule_lock = threading.Lock()
        self.arm(route, rewrite, before_forward=before_forward, match_record=match_record, beside=beside)
        self.lines = set()
        self.lines_lock = threading.Lock()
        staging = self.path.with_name("~" + self.path.name[1:])
        os.link(self.path, self.backend)
        bound = False
        try:
            super().__init__(str(staging), Exchange)
            bound = True
            os.chmod(staging, 0o600)
            os.rename(staging, self.path)
        except BaseException:
            for cleanup in ((self.server_close,) if bound else ()) + (
                    lambda: staging.unlink(missing_ok=True), self.backend.unlink):
                try:
                    cleanup()
                except OSError:
                    pass
            raise
        self.thread = threading.Thread(target=self.serve_forever)
        self.thread.start()

    def arm(self, route, rewrite=None, *, before_forward=None, match_record=None, beside=None):
        rule = Rule(route, rewrite, before_forward, match_record, beside or {}, [], [])
        with self.rule_lock:
            self._rule = rule
        return types.SimpleNamespace(exchanges=rule.exchanges, mutations=rule.mutations)

    def retarget(self, route, rewrite=None):
        with self.rule_lock:
            self._rule = self._rule._replace(route=route, rewrite=rewrite)

    def disarm(self):
        self.arm(None)

    def rule(self):
        with self.rule_lock:
            return self._rule

    @property
    def exchanges(self):
        return self.rule().exchanges

    @property
    def mutations(self):
        return self.rule().mutations

    def close(self, *, after_restore=None):
        restored = self.path.with_suffix(".canonical-restore")
        os.link(self.backend, restored)
        os.rename(restored, self.path)
        try:
            if after_restore is not None:
                after_restore()
        finally:
            host_process.dispose_all(self.shutdown, self.cut_lines, self.server_close,
                                     lambda: self.thread.join(timeout=5), self.backend.unlink)
            assert not self.thread.is_alive(), "reply proxy did not join"

    def cut_lines(self):
        with self.lines_lock:
            lines = list(self.lines)
        for side in lines:
            try:
                side.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


class Exchange(socketserver.BaseRequestHandler):
    def splice(self, first):
        self.request.settimeout(None)
        with os_semantics.unix_stream() as backend:
            backend.connect(str(self.server.backend))
            backend.sendall(first)

            def pump(source, sink):
                try:
                    while part := source.recv(65536):
                        sink.sendall(part)
                except OSError:
                    pass
                for side in (source, sink):
                    try:
                        side.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass

            with self.server.lines_lock:
                self.server.lines.update((self.request, backend))
            try:
                back = threading.Thread(target=pump, args=(backend, self.request))
                back.start()
                pump(self.request, backend)
                back.join(timeout=5)
            finally:
                with self.server.lines_lock:
                    self.server.lines.difference_update((self.request, backend))

    def handle(self):
        self.request.settimeout(15)
        data = b""
        while b"\r\n\r\n" not in data:
            part = self.request.recv(4096)
            assert part, "truncated request head"
            data += part
        head, body = data.split(b"\r\n\r\n", 1)
        rule = self.server.rule()
        fields = dict(line.split(b": ", 1) for line in head.split(b"\r\n")[1:])
        assert all(key.lower() != b"x-rui-environment-bytes" for key in fields), "retired environment header"
        if b"Upgrade" in fields:
            return self.splice(head + b"\r\n\r\n" + body)
        length = int(fields[b"Content-Length"])
        while len(body) < length:
            part = self.request.recv(length - len(body))
            assert part, "truncated request body"
            body += part
        route = head.split(b" ")[1].decode()
        record = body
        if route in ("/v1/message", "/v1/control/permission-decision"):
            rule.mutations.append((route, record))
        gate, after = rule.beside.get(route, (None, None))
        if route == rule.route:
            gate = rule.before_forward
        if gate is not None and not gate(record):
            return
        with os_semantics.unix_stream() as backend:
            backend.settimeout(15)
            backend.connect(str(self.server.backend))
            backend.sendall(head + b"\r\n\r\n" + body)
            response = b""
            while True:
                part = backend.recv(65536)
                if not part:
                    break
                response += part
        if after is not None:
            response = after(response)
        selected = route == rule.route
        if selected and rule.match_record is not None:
            requested = json.loads(record)
            selected = all(requested.get(field) == value
                for field, value in rule.match_record.items())
        if selected:
            rule.exchanges.append((record, response))
            if rule.rewrite is not None:
                response = rule.rewrite(response)
            else:
                response = (b"HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\n"
                    b"X-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\nConnection: close\r\nContent-Length: "
                    + str(len(ERROR_BYTES)).encode() + b"\r\n\r\n" + ERROR_BYTES)
        if response is not None:
            self.request.sendall(response)
