import json
import os_semantics
import socketserver
import threading
import time
from collections import deque
from dataclasses import dataclass
from typing import NamedTuple

import h2.config
import h2.connection
import h2.errors
import h2.events
import h2.settings

import control_fixture as control
import fixture_socket
import host_process
import model_fixture as dispatch
from product_defaults import compaction_trigger


SHAPE_DELTAS = 48


class NamedAnswer(NamedTuple):
    payload: bytes
    request_id: str


class Listing(NamedTuple):
    headers: dict


class WaitingPost(NamedTuple):
    text: str


@dataclass
class Reply:
    body: bytes
    release: threading.Event | None = None
    prefix: int = 0
    sent: threading.Event | None = None
    remaining_batches: deque[bytes] | None = None


class DeltaWave:
    def __init__(self, server):
        self.server = server
        self.sent_ns = []
        self.next_ns = None

    def after_write(self, streams):
        replies = [work for work in streams.values() if isinstance(work, Reply) and work.remaining_batches]
        if not replies or any(work.body for work in replies):
            return None
        now = self.server.clock.monotonic_ns()
        if self.next_ns is None:
            self.sent_ns.append(now)
            if len(self.sent_ns) <= SHAPE_DELTAS:
                interval = self.server.delta_interval_ns
                self.next_ns = self.sent_ns[0] + len(self.sent_ns) * interval
                if self.next_ns <= now:
                    self.next_ns = now + interval
            elif len(replies) == self.server.population:
                offsets = tuple(at - self.sent_ns[0] for at in self.sent_ns[1:])
                with self.server.lock:
                    self.server.delta_times_ns.append(offsets)
        if self.next_ns is not None and now < self.next_ns:
            return (self.next_ns - now) / 1_000_000_000
        for reply in replies:
            reply.body = reply.remaining_batches.popleft()
        self.next_ns = None
        return 0


class Endpoint(host_process.ServerThread, socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, tls, population, refuse_at=None, dead_reuse=False, bad_header=False, drop_once=False, sse=False, isolation=None, after_progress=False, early_protocol_error=False, eager_sse=False, observed_shape=False, held=False, flow_probe=False, named_answers=False, script=None):
        super().__init__(("127.0.0.1", 0), StreamHandler)
        self.tls = tls
        self.population = population
        self.connections = []
        self._active = {}
        self.streams = []
        self.request_headers = []
        self.refuse_at = refuse_at
        self.refused = False
        self.dead_reuse = dead_reuse
        self.bad_header = bad_header
        self.drop_once = drop_once
        self.dropped = False
        self.sse = sse
        self.after_progress = after_progress
        self.early_protocol_error = early_protocol_error
        self.eager_sse = eager_sse
        self.observed_shape = observed_shape
        self.delta_interval_ns = None
        self.delta_times_ns = []
        self.clock = time
        self.answers = {}
        self.models = None
        self.catalog = None
        self.catalog_etag = '"catalog-v1"'
        self.catalog_release = None
        self.catalog_responses = []
        self.models_release = None
        self.max_streams = None
        self.isolation = isolation
        self.stream_ids = {}
        self.resets = []
        self.offered_bytes = 0
        self.release = threading.Event() if held else None
        self.held_bytes = 0
        self.held_prefix_bytes = 0
        self.held_prefixes = {}
        self.held = threading.Event()
        self.flow_probe = flow_probe
        self.named_answers = named_answers
        self.script_headers = []
        self.script = script
        self.flow_release = threading.Event()
        self.flow_ping_acked = threading.Event()
        self.flow_body_sent = threading.Event()
        self.isolation_release = threading.Event()
        self.ready = threading.Event()
        self.lock = threading.Lock()

    def held_posts(self):
        return self._held(lambda work: isinstance(work, WaitingPost) or (
            isinstance(work, Reply) and work.release is not None))

    def held_listings(self, path):
        return self._held(lambda work: isinstance(work, Listing) and work.headers[b":path"] == path)

    def _held(self, matches):
        with self.lock:
            return frozenset((connection, stream) for connection, requests in self._active.items()
                             for stream, work in requests.items() if matches(work))

    def get_request(self):
        sock, address = super().get_request()
        return self.tls.wrap_socket(sock, server_side=True), address


def observed_shape_answer(text):
    return "x" * (SHAPE_DELTAS * 32 - len(text)) + text


def observed_shape_sse(stream, text):
    answer = observed_shape_answer(text)
    response_id = f"response-{stream}"
    body, _, _ = dispatch.sse_answer(response_id, f"reasoning-{stream}", f"message-{stream}", answer)
    events = [json.loads(record[6:]) for record in body.split(b"\n\n") if record.startswith(b"data: {")]

    def padded(event, container, field, size):
        container[field] = ""
        remaining = size - len(json.dumps(event, separators=(",", ":")).encode())
        assert remaining >= 0
        container[field] = "x" * remaining
        assert len(json.dumps(event, separators=(",", ":")).encode()) == size
        return event

    response = {"id": response_id, "status": "in_progress", "output": [], "metadata": {}}
    created = padded({"type": "response.created", "response": response}, response["metadata"], "synthetic_padding", 37_217)
    progress = {"type": "response.in_progress", "response": response}
    assert len(json.dumps(progress, separators=(",", ":")).encode()) == 37_221
    deltas = []
    for index in range(0, len(answer), 32):
        delta = {"type": "response.output_text.delta", "item_id": f"message-{stream}",
                 "output_index": 1, "content_index": 0, "delta": answer[index:index + 32]}
        deltas.append(padded(delta, delta, "obfuscation", 218))
    assert len(deltas) == SHAPE_DELTAS
    completed = events[-1]
    completed["response"]["metadata"] = {}
    padded(completed, completed["response"]["metadata"], "synthetic_padding", 39_316)
    return dispatch.encode_sse([created, progress, *events[:3], *deltas, *events[3:]]), answer


def assert_observed_shape_work(payload):
    records = payload.split(b"\n\n")
    assert records[-2:] == [b"data: [DONE]", b""], "shape terminal framing"
    values = [record.removeprefix(b"data: ") for record in records[:-2]]
    events = [json.loads(value) for value in values]
    expected = ["response.created", "response.in_progress", "response.output_item.added",
                "response.output_item.done", "response.output_item.added"]
    deltas = slice(len(expected), len(expected) + SHAPE_DELTAS)
    expected += ["response.output_text.delta"] * SHAPE_DELTAS
    expected += ["response.output_item.done", "response.completed"]
    assert [event["type"] for event in events] == expected, "shape per-stream event sequence"
    for index, size in [(0, 37_217), (1, 37_221), (-1, 39_316)]:
        assert len(values[index]) == size, "shape lifecycle bytes"
    assert all(len(value) == 218 for value in values[deltas]), "shape delta bytes"
    return records[:deltas.start], records[deltas], records[deltas.stop:]


class StreamHandler(socketserver.BaseRequestHandler):
    def handle(self):
        sock = self.request
        assert sock.selected_alpn_protocol() == "h2"
        sock.settimeout(45)
        conn = h2.connection.H2Connection(config=h2.config.H2Configuration(client_side=False))
        conn.initiate_connection()
        if self.server.max_streams is not None:
            conn.update_settings({h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS: self.server.max_streams})
        if self.server.refuse_at == "headers" and not self.server.refused:
            conn.update_settings({h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: 0})
        sock.sendall(conn.data_to_send())
        streams: dict[int, bytearray | Listing | WaitingPost | Reply] = {}
        with self.server.lock:
            connection = len(self.server.connections)
            self.server.connections.append(self.client_address)
            self.server._active[connection] = streams
        try:
            self.exchange(conn, streams)
        finally:
            with self.server.lock:
                del self.server._active[connection]

    def exchange(self, conn, streams):
        sock = self.request
        arrivals = 0
        wave = None
        isolation_target = None
        polling = False

        def queue_reply(stream, reply):
            with self.server.lock:
                streams[stream] = reply

        while True:
            read = fixture_socket.read_once(sock)
            if read.kind == fixture_socket.CLOSED or (read.kind == fixture_socket.TIMEOUT and not polling):
                return
            events = conn.receive_data(read.data) if read.data else ()
            terminated = any(isinstance(event, h2.events.ConnectionTerminated) for event in events)
            resets = {event.stream_id for event in events if isinstance(event, h2.events.StreamReset)}
            for event in events:
                if isinstance(event, h2.events.RequestReceived):
                    headers = dict(event.headers)
                    with self.server.lock:
                        self.server.request_headers.append(headers)
                        refuse = self.server.refuse_at == "headers" and not self.server.refused
                        if refuse:
                            self.server.refused = True
                            self.server.streams.append((self.client_address, event.stream_id, None, b""))
                        elif headers[b":method"] != b"GET":
                            streams[event.stream_id] = bytearray()
                        elif not terminated and event.stream_id not in resets:
                            streams[event.stream_id] = Listing(headers)
                    if refuse and not terminated:
                        if event.stream_id not in resets:
                            conn.reset_stream(event.stream_id, error_code=h2.errors.ErrorCodes.REFUSED_STREAM)
                        conn.update_settings({h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: 65535})
                elif isinstance(event, h2.events.DataReceived):
                    if isinstance(streams.get(event.stream_id), bytearray):
                        streams[event.stream_id].extend(event.data)
                    if not terminated:
                        conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                elif isinstance(event, h2.events.StreamEnded):
                    if not isinstance(streams.get(event.stream_id), bytearray):
                        continue
                    body = bytes(streams[event.stream_id])
                    request = json.loads(body)
                    text = next(
                        item["content"][0]["text"]
                        for item in reversed(request["input"] if "input" in request else request["messages"])
                        if item.get("role") == "user"
                    )
                    with self.server.lock:
                        if not terminated and event.stream_id not in resets:
                            streams[event.stream_id] = WaitingPost(text)
                        self.server.streams.append((self.client_address, event.stream_id, text, body))
                        self.server.stream_ids[text] = event.stream_id
                        if self.server.sse:
                            if self.server.observed_shape:
                                answer = observed_shape_answer(text)
                            elif self.server.flow_probe and text == "flow":
                                answer = "F" * 256 * 1024
                            elif self.server.after_progress and text == "held-0":
                                answer = "L" * 80_000 + text
                            elif self.server.named_answers:
                                answer = f"answer-{text}"
                            else:
                                answer = f"answer-{text}" if len(self.server.streams) % 2 else "L" * 8192 + text
                            self.server.answers[text] = answer.encode()
                        refuse = self.server.refuse_at == "upload" and not self.server.refused
                        if refuse:
                            self.server.refused = True
                        dead = self.server.dead_reuse and len(self.server.streams) == 2
                    if terminated:
                        continue
                    if dead:
                        return
                    if event.stream_id in resets and (
                        self.server.script is not None or refuse or self.server.early_protocol_error or self.server.eager_sse
                    ):
                        continue
                    if self.server.script is not None:
                        payload = self.server.script(request, event.stream_id)
                        status, content_type, headers = "200", "text/event-stream", self.server.script_headers
                        if isinstance(payload, NamedAnswer):
                            payload, headers = payload.payload, [*headers, ("x-request-id", payload.request_id)]
                        elif isinstance(payload, tuple):
                            status, payload = payload
                            content_type = "application/json"
                        if payload is not None:
                            conn.send_headers(event.stream_id, [
                                (":status", status), ("content-type", content_type),
                                ("content-length", str(len(payload))), *headers,
                            ])
                            queue_reply(event.stream_id, Reply(payload))
                        continue
                    if refuse:
                        conn.reset_stream(event.stream_id, error_code=h2.errors.ErrorCodes.REFUSED_STREAM)
                        with self.server.lock:
                            del streams[event.stream_id]
                        continue
                    if self.server.early_protocol_error:
                        sock.sendall(b"\x00\x00\x01\x00\x00\x00\x00\x00\x00x")
                        return
                    if self.server.eager_sse:
                        payload, _, _ = dispatch.sse_answer(
                            f"response-{event.stream_id}", f"reasoning-{event.stream_id}",
                            f"message-{event.stream_id}", self.server.answers[text].decode(),
                        )
                        conn.send_headers(event.stream_id, [
                            (":status", "200"), ("content-type", "text/event-stream"),
                            ("content-length", str(len(payload))),
                        ])
                        queue_reply(event.stream_id, Reply(payload))
                        if len(self.server.streams) == self.server.population:
                            self.server.ready.set()
                        continue
                    arrivals += 1
                    if arrivals != self.server.population:
                        continue
                    arrivals = 0
                    self.server.ready.set()
                    with self.server.lock:
                        drop = self.server.drop_once and not self.server.dropped
                        if drop:
                            self.server.dropped = True
                    if drop:
                        return
                    cohort = [(stream, post.text) for stream, post in streams.items()
                              if isinstance(post, WaitingPost) and stream not in resets]
                    if self.server.delta_interval_ns is not None:
                        wave = DeltaWave(self.server)
                    for index, (stream, text) in enumerate(cohort):
                        if self.server.isolation:
                            conn.send_headers(stream, [(":status", "200"), ("content-type", "text/event-stream")])
                            if text == "isolation-target":
                                isolation_target = stream
                                payload = b""
                                if self.server.isolation == "capture":
                                    payload, _, _ = dispatch.sse_answer("large", "reasoning-large", "message-large", "L" * 40_000)
                                queue_reply(stream, Reply(payload))
                            else:
                                payload, _, _ = dispatch.sse_answer(
                                    "sibling", "reasoning-sibling", "message-sibling", "unaffected sibling",
                                )
                                queue_reply(stream, Reply(payload, self.server.isolation_release))
                        elif self.server.sse:
                            queue_reply(stream, self.answer_sse(conn, stream, text))
                        else:
                            headers = [
                                (":status", "422"),
                                ("content-length", "3"),
                                ("x-request-id", f"fixture-{stream}"),
                            ]
                            if self.server.bad_header and index == 0:
                                headers.append(("x-request-id", "contradictory"))
                            conn.send_headers(stream, headers)
                            queue_reply(stream, Reply(b"bad"))
                elif isinstance(event, h2.events.PingAckReceived):
                    if event.ping_data == b"rui-flow":
                        self.server.flow_ping_acked.set()
                elif isinstance(event, h2.events.StreamReset):
                    with self.server.lock:
                        streams.pop(event.stream_id, None)
                        self.server.resets.append(event.stream_id)

            if terminated:
                return
            while True:
                polling = self.flush(conn, streams, isolation_target)
                delay = wave.after_write(streams) if wave is not None else None
                if delay != 0:
                    break
            if delay is None:
                sock.settimeout(0.05 if polling else 45)
            else:
                sock.settimeout(delay)
                polling = True

    def answer_models(self, conn, stream_id, headers):
        is_catalog = headers[b":path"] == b"/api.json"
        with self.server.lock:
            models = self.server.catalog if is_catalog else self.server.models
            etag = self.server.catalog_etag if is_catalog else None
        unchanged = etag is not None and headers.get(b"if-none-match") == etag.encode()
        payload = b"" if unchanged else models if models is not None else b"{}"
        status = "304" if unchanged else "200" if models is not None else "404"
        if is_catalog:
            with self.server.lock:
                self.server.catalog_responses.append({"headers": headers, "status": status, "etag": etag})
        fields = [(":status", status), ("content-type", "application/json")]
        if etag is not None:
            fields.append(("etag", etag))
        if not unchanged:
            fields.append(("content-length", str(len(payload))))
        conn.send_headers(stream_id, fields, end_stream=not payload)
        return Reply(payload)

    def answer_sse(self, conn, stream, text):
        if self.server.observed_shape:
            payload, answer = observed_shape_sse(stream, text)
            assert answer.encode() == self.server.answers[text]
            opening, deltas, closing = assert_observed_shape_work(payload)
        else:
            payload, _, _ = dispatch.sse_answer(
                f"response-{stream}", f"reasoning-{stream}",
                f"message-{stream}", self.server.answers[text].decode(),
            )
        with self.server.lock:
            self.server.offered_bytes += len(payload)
        conn.send_headers(stream, [
            (":status", "200"), ("content-type", "text/event-stream"),
            ("content-length", str(len(payload))),
        ])
        if self.server.flow_probe and text == "flow":
            return Reply(payload, self.server.flow_release, sent=self.server.flow_body_sent)
        if self.server.release is not None and not self.server.release.is_set():
            prefix = min(self.server.held_bytes, len(payload) - 1)
            with self.server.lock:
                self.server.held_prefix_bytes += prefix
                self.server.held_prefixes[text] = prefix
            return Reply(payload, self.server.release, prefix)
        if self.server.observed_shape and self.server.delta_interval_ns is not None:
            remaining_batches = deque(delta + b"\n\n" for delta in deltas)
            remaining_batches.append(b"\n\n".join(closing))
            return Reply(b"\n\n".join(opening) + b"\n\n", remaining_batches=remaining_batches)
        return Reply(payload)

    def flush(self, conn, streams, isolation_target):
        polling = held = blocked = False
        completed = []
        for stream, work in list(streams.items()):
            if isinstance(work, Listing):
                release = self.server.models_release
                if work.headers[b":path"] == b"/api.json" and self.server.catalog_release is not None:
                    release = self.server.catalog_release
                if release is not None and not release.is_set():
                    polling = True
                    continue
                work = self.answer_models(conn, stream, work.headers)
                with self.server.lock:
                    streams[stream] = work
            if not isinstance(work, Reply):
                continue
            if work.release is not None:
                if work.release is self.server.isolation_release and isolation_target in streams:
                    continue
                if work.release.is_set():
                    if work.release is self.server.flow_release:
                        conn.ping(b"rui-flow")
                    with self.server.lock:
                        work.release = None
                else:
                    polling = True
                    held = held or work.release is self.server.release
            final_batch = not work.remaining_batches and stream != isolation_target
            available = work.prefix if work.release is not None else len(work.body)
            while available:
                credit = min(conn.local_flow_control_window(stream), conn.max_outbound_frame_size, available)
                if credit <= 0:
                    blocked = True
                    break
                end = final_batch and credit == len(work.body)
                conn.send_data(stream, work.body[:credit], end_stream=end)
                work.body = work.body[credit:]
                available -= credit
                if end and work.sent is not None:
                    completed.append(work.sent)
            if work.release is not None:
                work.prefix = available
            if final_batch and not work.body:
                with self.server.lock:
                    del streams[stream]
        outgoing = conn.data_to_send()
        if outgoing:
            self.request.settimeout(45)
            self.request.sendall(outgoing)
            for signal in completed:
                signal.set()
        if held and not blocked:
            self.server.held.set()
        return polling


def closed_host_request(socket_path, store, kind, *, timeout=15, deadline=None, environment=b"", profile=None, **fields):
    if deadline is not None:
        deadline = min(deadline, time.monotonic() + timeout)
    identity = store if isinstance(store, str) else str(store.resolve())
    payload = environment + json.dumps({"version": host_process.WIRE_VERSION, "kind": kind, "store": identity,
                          **fields}, separators=(",", ":")).encode()
    with os_semantics.unix_stream() as connection:
        def set_timeout():
            remaining = timeout if deadline is None else min(timeout, deadline - time.monotonic())
            assert remaining > 0, "Host request exhausted original deadline"
            connection.settimeout(remaining)

        set_timeout()
        connection.connect(socket_path)
        set_timeout()
        connection.sendall(
            f"POST /v1/{kind.replace('_', '-')} HTTP/1.1\r\n".encode()
            + b"Content-Type: application/json\r\nX-Rui-Wire-Version: " + host_process.WIRE_VERSION.encode() + b"\r\n"
            + (f"X-Rui-Environment-Bytes: {len(environment)}\r\n".encode() if kind == "message" else b"")
            + (b"X-Rui-Profile: 1\r\nX-Rui-Memory: 1\r\n" if profile is not None else b"")
            + f"Content-Length: {len(payload)}\r\n\r\n".encode() + payload
        )
        head, body = control.read_http_response(connection, timeout=timeout, deadline=deadline)
        assert b" 200 " in head, (head, body)
        headers = dict(line.lower().split(b":", 1) for line in head.split(b"\r\n")[1:])
        if profile is not None:
            profile.extend(map(int, headers[b"x-rui-memory"].split(b",")))
        assert len(body) == int(headers[b"content-length"]), "truncated Host response"
        expected_type = b"text/plain" if kind == "read_result" else b"application/json"
        assert headers[b"content-type"].strip().startswith(expected_type), head
        set_timeout()
        assert connection.recv(1) == b"", "Host must close after its response"
    result = body if kind == "read_result" else json.loads(body)
    assert deadline is None or time.monotonic() < deadline, "Host request exceeded original deadline"
    return result


def codex_wait_configuration(workspace) -> dict:
    return {"workspace": str(workspace), "connection": "codex", "model": "gpt-6-sol", "tools": ["bash"],
            "permissionMode": "ask", "compactAt": compaction_trigger("codex", "gpt-6-sol"), "effort": "medium"}
