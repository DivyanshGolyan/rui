#!/usr/bin/env python3
import copy
import contextlib
import http.client
import io
import json
import os
import pathlib
import socket
import sys
import tempfile
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import h2.connection
import h2.events
import h2.settings

import codex_h2_cases as codex_h2
import os_semantics
import control_fixture
import h2_fixture
import transport_h2_cases as transport
import host_process


class HostReply:
    sent = False
    released = False

    def __init__(self, body=b"{}", content_type=b"application/json"):
        self.body = body
        self.content_type = content_type

    def settimeout(self, timeout):
        pass

    def connect(self, path):
        pass

    def sendall(self, data):
        self.request = data

    def recv(self, size):
        if self.sent:
            self.released = True
            return b""
        self.sent = True
        return (b"HTTP/1.1 200 OK\r\nContent-Type: " + self.content_type
                + b"\r\nContent-Length: " + str(len(self.body)).encode() + b"\r\n\r\n" + self.body)

    def __enter__(self):
        return self

    def __exit__(self, *args):
        pass


class H2Peer:
    def __init__(self):
        self.client = h2.connection.H2Connection()
        self.client.initiate_connection()
        self.received = {}
        self.ended = []

    def run(self, endpoint, steps):
        self.steps = steps
        h2_fixture.StreamHandler(self, ("127.0.0.1", 1), endpoint)

    def selected_alpn_protocol(self):
        return "h2"

    def settimeout(self, timeout):
        pass

    def recv(self, size):
        next(self.steps, None)
        return self.client.data_to_send()

    def sendall(self, data):
        for event in self.client.receive_data(data):
            if isinstance(event, h2.events.DataReceived):
                self.received.setdefault(event.stream_id, bytearray()).extend(event.data)
                self.client.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, h2.events.StreamEnded):
                self.ended.append(event.stream_id)

    def request(self, stream, text=None, *, complete=True):
        self.client.send_headers(stream, [
            (":method", "GET" if text is None else "POST"), (":scheme", "https"),
            (":authority", "localhost"), (":path", "/v1/models" if text is None else "/responses"),
        ], end_stream=text is None)
        if text is not None:
            body = {"input": [{"role": "user", "content": [{"text": text}]}]}
            self.client.send_data(stream, json.dumps(body).encode(), end_stream=complete)


class TimedPeer(H2Peer):
    def __init__(self):
        super().__init__()
        self.now = 0
        self.deltas = {}

    def monotonic_ns(self):
        return self.now

    def settimeout(self, timeout):
        self.timeout = timeout

    def recv(self, size):
        data = super().recv(size)
        if data:
            return data
        self.now += round(self.timeout * 1_000_000_000)
        raise TimeoutError

    def sendall(self, data):
        super().sendall(data)
        for stream, body in self.received.items():
            sent = self.deltas.setdefault(stream, [])
            count = body.count(b'"type":"response.output_text.delta"')
            sent.extend([self.now] * (count - len(sent)))


class ChurnTests(unittest.TestCase):
    def test_only_paced_shapes_spread_the_deltas_over_six_seconds_after_all_arrivals(self):
        for paced in (False, True):
            with self.subTest(paced=paced), h2_fixture.Endpoint(None, 2, sse=True, observed_shape=True) as endpoint:
                peer = TimedPeer()
                endpoint.clock = peer
                if paced:
                    endpoint.delta_interval_ns = 125_000_000

                def exchange():
                    peer.request(1, "first")
                    yield
                    self.assertFalse(peer.received)
                    peer.now += 9_000_000_000
                    peer.request(3, "second")
                    yield

                peer.run(endpoint, exchange())
                self.assertCountEqual(peer.ended, [1, 3])
                expected = [9_000_000_000 + (tick * 125_000_000 if paced else 0) for tick in range(1, 49)]
                for stream, text in ((1, "first"), (3, "second")):
                    self.assertEqual(peer.deltas[stream], expected)
                    self.assertEqual(peer.received[stream], h2_fixture.observed_shape_sse(stream, text)[0])
                if paced:
                    self.assertEqual(endpoint.delta_times_ns, [tuple(at - 9_000_000_000 for at in expected)])

    def test_a_blocked_final_delta_counts_against_delivery_but_the_trailer_does_not(self):
        class BlockedWrite(TimedPeer):
            def sendall(self, data):
                super().sendall(data)
                if self.ended:
                    self.now += 9_000_000_000
                elif len(self.deltas.get(1, ())) == 48:
                    self.now += 3_000_000_000

        with h2_fixture.Endpoint(None, 1, sse=True, observed_shape=True) as endpoint:
            peer = BlockedWrite()
            endpoint.clock = peer
            endpoint.delta_interval_ns = 125_000_000
            peer.request(1, "slow")
            peer.run(endpoint, iter(()))
            self.assertEqual(peer.ended, [1])
            self.assertEqual(endpoint.delta_times_ns[0][-1], 9_000_000_000)

    def test_reset_leaves_the_paced_sibling_running_without_a_full_cohort_receipt(self):
        class ResetPeer(TimedPeer):
            def sendall(self, data):
                super().sendall(data)
                if len(self.deltas.get(1, ())) == 1 and not endpoint.resets:
                    self.client.reset_stream(1)

        with h2_fixture.Endpoint(None, 2, sse=True, observed_shape=True) as endpoint:
            peer = ResetPeer()
            endpoint.clock = peer
            endpoint.delta_interval_ns = 125_000_000
            peer.request(1, "reset")
            peer.request(3, "survivor")
            peer.run(endpoint, iter(()))
            self.assertEqual(peer.ended, [3])
            self.assertEqual(endpoint.resets, [1])
            self.assertEqual(len(peer.deltas[3]), 48)
            self.assertFalse(endpoint.delta_times_ns)

    def test_each_delta_and_peak_must_qualify_in_its_own_wave(self):
        paced = [i * 125_000_000 for i in range(1, 49)]
        peaks = [25_000_000] * 20
        deliveries = [paced] * 20
        transport.check_churn(deliveries, peaks)
        transport.check_churn([[elapsed + 124_999_999 for elapsed in paced]] * 20, peaks)
        for wave in (0, 9, 19):
            for peak in (25_000_001, None):
                with self.subTest(wave=wave, peak=peak), self.assertRaises(AssertionError):
                    transport.check_churn(deliveries, peaks[:wave] + [peak] + peaks[wave + 1:])
            for times in (None, [], paced[:-1], [10_000_000] * 48, paced[:-1] + [9_000_000_000],
                          paced[:-1] + [5_999_999_999], paced[:-1] + [6_125_000_000],
                          paced[:10] + [paced[11]] + paced[11:]):
                with self.subTest(wave=wave, times=times), self.assertRaises(AssertionError):
                    transport.check_churn(deliveries[:wave] + [times] + deliveries[wave + 1:], peaks)
        for waves, readings in ((deliveries[:-1], peaks), (deliveries, peaks[:-1])):
            with self.assertRaises(AssertionError):
                transport.check_churn(waves, readings)


class StreamLifetimeTests(unittest.TestCase):
    def test_matching_stream_numbers_have_independent_lifetimes(self):
        with h2_fixture.Endpoint(None, 2, sse=True) as endpoint:
            endpoint.models_release = threading.Event()
            first, second = H2Peer(), H2Peer()

            def holds():
                return endpoint.held_posts(), endpoint.held_listings(b"/v1/models")

            def overlap():
                second.request(1, "second")
                second.request(3)
                yield
                self.assertEqual(tuple(map(len, holds())), (2, 2))
                second.client.reset_stream(1)
                second.client.reset_stream(3)
                yield
                second.request(5, "sibling")
                yield

            def outer():
                first.request(1, "first")
                first.request(3)
                yield
                original = holds()
                self.assertEqual(tuple(map(len, original)), (1, 1))
                self.assertFalse(endpoint.held_listings(b"/api.json"))
                second.run(endpoint, overlap())
                self.assertEqual(holds(), original)

            first.run(endpoint, outer())
            self.assertEqual(second.ended, [5])
            self.assertEqual(holds(), (set(), set()))
            self.assertEqual(len(endpoint.streams), 3)
            self.assertEqual(len(endpoint.request_headers), 5)

    def test_goaway_preserves_receipts_and_resets_in_the_same_read(self):
        with h2_fixture.Endpoint(None, 2, sse=True) as endpoint:
            peer = H2Peer()

            def exchange():
                peer.request(1, "target")
                peer.request(3, "sibling")
                peer.client.reset_stream(1)
                peer.client.close_connection()
                yield

            peer.run(endpoint, exchange())
            self.assertEqual(len(endpoint.request_headers), 2)
            self.assertEqual([row[2] for row in endpoint.streams], ["target", "sibling"])
            self.assertEqual(endpoint.resets, [1])
            self.assertFalse(endpoint.held_posts())
            self.assertFalse(peer.received)

    def test_reset_in_the_same_read_as_the_last_arrival_cancels_only_its_own_reply(self):
        with h2_fixture.Endpoint(None, 2, sse=True) as endpoint:
            peer = H2Peer()

            def exchange():
                peer.request(1, "target")
                yield
                peer.request(3, "sibling")
                peer.client.reset_stream(1)
                yield

            peer.run(endpoint, exchange())
            self.assertEqual(peer.ended, [3])
            self.assertEqual(endpoint.resets, [1])
            self.assertNotIn(1, peer.received)

    def test_reset_spares_the_next_request_and_keeps_received_history(self):
        for phase in ("upload", "listing", "cohort", "prefix", "before flow release", "during flow"):
            with self.subTest(phase=phase), h2_fixture.Endpoint(
                None, 2 if phase == "cohort" else 1, sse=True, held=phase == "prefix", flow_probe=True,
            ) as endpoint:
                endpoint.models_release = threading.Event()
                endpoint.held_bytes = 16
                peer = H2Peer()

                def exchange():
                    text = "flow" if "flow" in phase else "target"
                    peer.request(1, None if phase == "listing" else text, complete=phase != "upload")
                    yield
                    if phase in ("cohort", "prefix"):
                        self.assertEqual(len(endpoint.held_posts()), 1)
                    if phase == "during flow":
                        endpoint.flow_release.set()
                        peer.client.ping(b"continue")
                        yield
                    peer.client.reset_stream(1)
                    yield
                    self.assertFalse(endpoint.held_posts())
                    self.assertFalse(endpoint.held_listings(b"/v1/models"))
                    endpoint.models_release.set()
                    endpoint.flow_release.set()
                    if endpoint.release is not None:
                        endpoint.release.set()
                    peer.request(3, "sibling")
                    yield

                peer.run(endpoint, exchange())
                self.assertEqual(endpoint.resets, [1])
                self.assertEqual(len(endpoint.request_headers), 2)
                self.assertEqual([row[1] for row in endpoint.streams], [3] if phase in ("upload", "listing") else [1, 3])
                self.assertEqual(peer.ended, [3])
                self.assertIn(b"sibling", peer.received[3])
                self.assertFalse(endpoint.flow_body_sent.is_set())
                if phase in ("prefix", "during flow"):
                    self.assertTrue(peer.received[1])
                else:
                    self.assertNotIn(1, peer.received)

    def test_release_preserves_the_unsent_part_of_a_flow_controlled_prefix(self):
        with h2_fixture.Endpoint(None, 1, sse=True, held=True) as endpoint:
            endpoint.held_bytes = 16
            peer = H2Peer()
            peer.client.update_settings({h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: 8})

            def exchange():
                peer.request(1, "target")
                yield
                self.assertEqual(len(peer.received[1]), 8)
                endpoint.release.set()
                peer.client.increment_flow_control_window(65535, 1)
                yield

            peer.run(endpoint, exchange())
            self.assertEqual(peer.ended, [1])
            self.assertEqual(len(peer.received[1]), endpoint.offered_bytes)

    def test_flow_success_follows_the_final_socket_write(self):
        with h2_fixture.Endpoint(None, 1, sse=True, flow_probe=True) as endpoint:
            class FlowPeer(H2Peer):
                def sendall(peer, data):
                    super().sendall(data)
                    if 1 in peer.ended:
                        self.assertFalse(endpoint.flow_body_sent.is_set())

            peer = FlowPeer()

            def exchange():
                peer.request(1, "flow")
                yield
                endpoint.flow_release.set()
                peer.client.ping(b"continue")
                yield

            peer.run(endpoint, exchange())
            self.assertEqual(peer.ended, [1])
            self.assertEqual(len(peer.received[1]), endpoint.offered_bytes)
            self.assertTrue(endpoint.flow_body_sent.is_set())


class RoundTripHistoryTests(unittest.TestCase):
    def setUp(self):
        self.streams = []
        self.answers = {}
        histories = [[], []]
        self.sessions = ["k7m2qx", "k7m2qy"]
        for wave in range(3):
            for index in range(2):
                text = f"h2-2-{wave}-{index}"
                stream = len(self.streams) * 2 + 1
                user = {"role": "user", "content": [{"type": "input_text", "text": text}]}
                prompt = transport.dispatch.model_instructions(store=None, session=self.sessions[index], model="gpt-6-sol")
                baseline = {"role": "developer", "content": [{"type": "input_text", "text": prompt}]}
                request = {"input": [baseline, *histories[index], user], "tools": []}
                self.streams.append(("connection", stream, text, json.dumps(request).encode()))
                answer = h2_fixture.observed_shape_answer(text)
                self.answers[text] = answer.encode()
                _, reasoning, message = transport.dispatch.sse_answer(
                    f"response-{stream}", f"reasoning-{stream}", f"message-{stream}", answer,
                )
                del reasoning["created_by"]
                histories[index] = [*request["input"][1:], reasoning, message]

    def test_independent_histories_require_distinct_sessions(self):
        first, second = self.sessions
        streams = [(address, stream, text, body.replace(second.encode(), first.encode()))
                   for address, stream, text, body in self.streams]
        with self.assertRaises(AssertionError):
            transport.assert_round_trip_history(streams, 2, 3, self.answers, [first, first])

    def test_history_rejects_a_provider_tool_without_a_grant(self):
        address, stream, text, body = self.streams[-1]
        request = json.loads(body)
        request["tools"].append({"type": "web_search"})
        self.streams[-1] = (address, stream, text, json.dumps(request).encode())
        with self.assertRaisesRegex(AssertionError, "unexpected tools"):
            transport.assert_round_trip_history(self.streams, 2, 3, self.answers, self.sessions)

    def test_ci_82_round_trip_history_oracle_rejects_corruption(self):
        transport.assert_round_trip_history(self.streams, 2, 3, self.answers, self.sessions)
        baseline, *original = json.loads(self.streams[-1][3])["input"]
        mutations = {
            "unexpected_tools": [*original, {"type": "additional_tools", "tools": []}],
            "omit_all_history": original[-1:],
            "omit_oldest_turn": original[3:],
            "duplicate_item": [original[0], *original],
            "reorder_output": [original[0], original[2], original[1], *original[3:]],
            "other_session": [json.loads(self.streams[-2][3])["input"][1], *original[1:]],
            "extra_item": [*original, original[1]],
        }
        for name, position, field in (("alter_answer", 2, "content"), ("alter_reasoning", 1, "encrypted_content")):
            changed = copy.deepcopy(original)
            changed[position][field] = [] if field == "content" else "wrong-private-reasoning"
            mutations[name] = changed
        for name, items in mutations.items():
            with self.subTest(name=name):
                latest = next(item["content"][0]["text"] for item in reversed(items) if item.get("role") == "user")
                self.assertEqual(latest, self.streams[-1][2])
                corrupted = list(self.streams)
                address, stream, text, _ = corrupted[-1]
                corrupted[-1] = (address, stream, text, json.dumps({"input": [baseline, *items], "tools": []}).encode())
                with self.assertRaisesRegex(AssertionError, "history"):
                    transport.assert_round_trip_history(corrupted, 2, 3, self.answers, self.sessions)

        for replacement in ([], [json.loads(self.streams[-2][3])["input"][0]]):
            corrupted = list(self.streams)
            address, stream, text, body = corrupted[-1]
            corrupted[-1] = (address, stream, text, json.dumps({"input": [*replacement, *json.loads(body)["input"][1:]], "tools": []}).encode())
            with self.assertRaisesRegex(AssertionError, "history"):
                transport.assert_round_trip_history(corrupted, 2, 3, self.answers, self.sessions)


class ShapedWorkTests(unittest.TestCase):
    def test_every_caller_waits_for_peer_eof(self):
        for kind in ("configure", "message", "observe_command", "read_result", "inspect_session"):
            with self.subTest(kind=kind):
                reply = HostReply(content_type=b"text/plain" if kind == "read_result" else b"application/json")
                fields = {"key": "send", "session": "abc123", "text": {"state": "value", "value": "hello"}} if kind == "message" else {}
                with patch.object(os_semantics, "unix_stream", return_value=reply):
                    transport.closed_host_request("/fixture/socket", pathlib.Path("/fixture"), kind, **fields)
                self.assertTrue(reply.released, "caller returned before peer EOF")
                headers, body = reply.request.split(b"\r\n\r\n", 1)
                self.assertNotIn(b"x-rui-environment-bytes", headers.lower())
                self.assertIn(f"Content-Length: {len(body)}".encode(), headers.split(b"\r\n"))
                self.assertEqual(json.loads(body), {
                    "version": host_process.WIRE_VERSION, "kind": kind, "store": str(pathlib.Path("/fixture").resolve()), **fields,
                })

    def test_per_stream_shape_rejects_compensated_event_loss(self):
        payload, _ = h2_fixture.observed_shape_sse(1, "h2-2-0-0")
        h2_fixture.assert_observed_shape_work(payload)
        records = payload.split(b"\n\n")
        dropped = b"\n\n".join(records[:5] + records[6:])
        doubled = b"\n\n".join(records[:5] + [records[5]] + records[5:])
        self.assertEqual(len(dropped) + len(doubled), 2 * len(payload))
        for corrupted in (dropped, doubled):
            with self.assertRaisesRegex(AssertionError, "shape"):
                h2_fixture.assert_observed_shape_work(corrupted)
        changed = payload.replace(b'"synthetic_padding":"', b'"synthetic_padding":"x', 1)
        with self.assertRaisesRegex(AssertionError, "shape lifecycle bytes"):
            h2_fixture.assert_observed_shape_work(changed)

    def test_idle_counts_exclude_only_the_hosts_sqlite_directory(self):
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        unrelated = root / "other"
        unrelated.mkdir()
        for inherited in (None, str(unrelated)):
            with self.subTest(inherited=inherited), patch.dict(os.environ):
                if inherited is None:
                    os.environ.pop("SQLITE_TMPDIR", None)
                else:
                    os.environ["SQLITE_TMPDIR"] = inherited
                rows, directory = self.later_wave_failure(root)
                self.assertEqual(os.environ.get("SQLITE_TMPDIR"), inherited)
                self.assertEqual(directory, str(root / "sqlite-temp"))
                self.assertTrue(pathlib.Path(directory).is_dir())
                self.assertEqual(rows[0]["completed_idle_fds"], 3)
                self.assertEqual(rows[1]["completed_idle_fds"], [3])

    def test_later_wave_failure_preserves_completed_evidence(self):
        with tempfile.TemporaryDirectory() as temporary:
            rows, _ = self.later_wave_failure(pathlib.Path(temporary).resolve())
        self.assertEqual(len(rows), 2, "completed wave and failure evidence must both survive")
        self.assertEqual(rows[0]["round"], 1)
        self.assertEqual(rows[0]["host_physical_peak_bytes"], 123456)
        self.assertEqual(rows[1]["status"], "failed")
        self.assertEqual(rows[1]["host_physical_peaks_by_round"], [123456])

    def later_wave_failure(self, root):
        endpoint = SimpleNamespace(server_address=("localhost", 1), streams=[("connection", 1, "h2-1-0-0", b"")],
                                   answers={"h2-1-0-0": b"answer"}, observed_shape=True)
        calls = []
        reports = []

        def request(socket_path, store, kind, **fields):
            calls.append(kind)
            reports.append(kind)
            if kind == "message" and calls.count(kind) == 2:
                raise RuntimeError("wave 2 failed")
            if kind == "read_result":
                self.assertEqual(fields.get("deadline"), 45.0,
                                 "exact result read must retain the original result deadline")
            return {
                "configure": {"answer": {"status": "accepted", "session": "abc123"}},
                "message": {"answer": {"status": "accepted"}},
                "observe_command": {"observation": {"result": {"status": "completed"}}},
                "read_result": b"answer",
                "inspect_session": {"execution": {"dispatch_fenced": False, "custody_occupied": "0", "scratch_used_bytes": "0"}},
            }[kind]

        def census(deadline, routes):
            self.assertEqual(deadline, 20.0)
            self.assertEqual(routes, ["configure", "message", "observe", "read_result", "inspect"])
            reports.clear()

        def descriptors(pid):
            self.assertFalse(reports, "H2 caller report remains open after EOF at idle sample")
            return [f"{root}/sqlite-temp/etilqs_temp", f"{root}/sqlite-temp/#123 (deleted)",
                    f"{root}/sqlite-temp-other/file", f"{root}/other/etilqs_temp", f"{root}/other/etilqs_more"]

        output = io.StringIO()
        with contextlib.ExitStack() as stack:
            stack.enter_context(contextlib.redirect_stdout(output))
            stack.enter_context(patch.object(transport.time, "monotonic", return_value=0.0))
            ready = {"socket": "/fixture/socket"}
            start = stack.enter_context(patch.object(transport.dispatch, "start_ready_process",
                return_value=(SimpleNamespace(pid=123, rui_ready_fields=ready), ready)))
            stack.enter_context(patch.object(transport, "HostDiagnostics", return_value=SimpleNamespace(
                observations=SimpleNamespace(plan="transport"),
                borrower_census=census)))
            stop = stack.enter_context(patch.object(transport.dispatch, "stop_host"))
            stack.enter_context(patch.object(transport, "closed_host_request", side_effect=request))
            stack.enter_context(patch.object(transport.dispatch, "wait_for", side_effect=lambda predicate, *args, **kwargs: predicate()))
            stack.enter_context(patch.multiple(transport.os_semantics, open_descriptor_names=descriptors,
                                               physical_footprint_peak=lambda pid: 123456))
            with self.assertRaisesRegex(RuntimeError, "wave 2 failed"):
                transport.round_trip(root, endpoint, 1, root / "ca")
            stop.assert_called_once()
        self.assertEqual(calls, ["configure", "message", "observe_command",
                                 "read_result", "inspect_session", "message"])
        env = start.call_args.kwargs.get("env") or os.environ
        return [json.loads(line) for line in output.getvalue().splitlines()], env.get("SQLITE_TMPDIR")


class MessageObservationTests(unittest.TestCase):
    def test_inspect_as_of_is_canonical_and_within_the_call(self):
        observation = {
            "kind": "message", "state": "queued",
            "queue": {"admission": "1", "admitted_at": "90"},
            "work": {"state": {"kind": "pending", "since": "90"}, "first_action": None,
                     "actions": {"stop": True, "interrupt": None, "decide": None, "retry_offer": None}},
        }
        with patch.object(transport.dispatch, "command") as command, \
                patch.object(transport.dispatch.time, "time") as clock:
            for as_of in ("100", "101", "0100", "99", "102", 100, "１００"):
                with self.subTest(as_of=as_of):
                    command.return_value = {"as_of": as_of, "observation": observation}
                    clock.side_effect = (100.9, 101.1)
                    if as_of in ("100", "101"):
                        self.assertIs(transport.dispatch.observe("/store", "key"), observation)
                    else:
                        with self.assertRaises(AssertionError):
                            transport.dispatch.observe("/store", "key")

            work = {"state": {"kind": "approval", "since": "90"}, "first_action": None,
                    "actions": {"stop": True, "interrupt": None, "decide": None, "retry_offer": None}}
            cases = [("complete", None)] + [("work", name) for name in work] + [
                ("actions", name) for name in work["actions"]]
            for state, kind in (("queued", "pending"), ("processing", "working"), ("waiting_for_permission", "approval")):
                for owner, missing in cases:
                    with self.subTest(state=state, owner=owner, missing=missing):
                        candidate = copy.deepcopy(work)
                        candidate["state"]["kind"] = kind
                        if missing is not None:
                            del (candidate["actions"] if owner == "actions" else candidate)[missing]
                        observed = {"kind": "message", "state": state, "work": candidate}
                        command.return_value = {"as_of": "100", "observation": observed}
                        clock.side_effect = (100.1, 100.9)
                        if missing is None:
                            self.assertIs(transport.dispatch.observe("/store", "key"), observed)
                        else:
                            with self.assertRaises(AssertionError):
                                transport.dispatch.observe("/store", "key")

    def test_completed_reader_uses_host_state_not_binding_or_result(self):
        for state in ("queued", "processing", "waiting_for_permission", "completed", "failed", "cancelled", "rejected"):
            observation = {"state": state, "binding": {"turn": "1", "operation": "2", "attempt": "1"},
                           "result": {"status": "completed"}}
            with self.subTest(state=state), patch.object(transport.dispatch, "observe", return_value=observation):
                self.assertEqual(transport.dispatch.completed_observation("/store", "key"),
                                 observation if state == "completed" else None)

    def test_terminal_reader_uses_host_state_including_rejection(self):
        for state in ("queued", "processing", "waiting_for_permission", "completed", "failed", "cancelled", "rejected"):
            observation = {"state": state, "binding": {"turn": "1", "operation": "2", "attempt": "1"}}
            terminal = state in ("completed", "failed", "cancelled", "rejected")

            def wait(predicate, *args, **kwargs):
                self.assertEqual(predicate(), observation if terminal else None)
                if not terminal:
                    raise TimeoutError("still pending")
                return observation

            with self.subTest(state=state), contextlib.ExitStack() as patches:
                patches.enter_context(patch.object(transport.dispatch, "observe", return_value=observation))
                patches.enter_context(patch.object(transport.dispatch, "wait_for", side_effect=wait))
                read = patches.enter_context(patch.object(transport.dispatch, "read_result", return_value=b"answer"))
                patches.enter_context(patch.object(transport.dispatch, "wait_for_execution_release", return_value={"released": True}))
                if terminal:
                    value, answer, execution = transport.dispatch.wait_for_result_release("/store", "key", "abc123", 100)
                    self.assertIs(value, observation)
                    self.assertEqual(answer, b"answer" if state == "completed" else None)
                    self.assertEqual(execution, {"released": True})
                    self.assertEqual(read.call_count, int(state == "completed"))
                else:
                    with self.assertRaisesRegex(TimeoutError, "still pending"):
                        transport.dispatch.wait_for_result_release("/store", "key", "abc123", 100)
                    read.assert_not_called()


class ManagedDescriptorTests(unittest.TestCase):
    def test_managed_transfer_cannot_renew_result_read_or_release_budget(self):
        cases = ((platform, inherited, observed)
                 for platform, inherited in (("linux", 3), ("darwin", 3), ("darwin", 4))
                 for observed in (False, True))
        for platform, inherited, observed in cases:
            for late in (None, "read", "release", "preparation_completed", "codex_transfer",
                         "preparation_completed_at_deadline", "codex_transfer_at_deadline"):
                with self.subTest(platform=platform, inherited=inherited, observed=observed, late=late), tempfile.TemporaryDirectory() as temporary:
                    root = pathlib.Path(temporary) / "managed"
                    root.mkdir()
                    clock = [0.0]
                    launches = []
                    headers = {b":path": b"/responses", b"content-length": b"2", b"accept-encoding": b"identity",
                               b"content-type": b"application/json", b"accept": b"text/event-stream", b"session-id": b"a" * 32,
                               b"originator": b"rui", b"authorization": ("Bearer " + codex_h2.codex.ACCESS).encode(),
                               b"chatgpt-account-id": codex_h2.codex.ACCOUNT.encode(), b"user-agent": b"rui/test-revision"}
                    prompt = codex_h2.fixture.model_instructions(store=None, session="abc123", model="gpt-6-sol")
                    body = json.dumps({"text": {"verbosity": "low"}, "parallel_tool_calls": True, "instructions": prompt}).encode()
                    endpoint = SimpleNamespace(server_address=("localhost", 1), serve_forever=lambda: None,
                        shutdown=lambda: None, server_close=lambda: None,
                        streams=[("connection", index, None, body) for index in (1, 3, 5)], connections=["connection"],
                        request_headers=[headers, headers, {**headers, b"x-openai-fedramp": b"true"}])
                    identities = [dict(turn=str(7 + index), operation=str(11 + index), attempt="2") for index in range(3)]
                    transfers = [{"rui_test_phase": "codex_transfer", "operation": identities[index]["operation"],
                                  "new_connections": str(index == 0 and 1 or 0), "replays": "0"}
                                 for index in range(3)]
                    preparations = [dict(identity, rui_test_phase="preparation_completed") for identity in identities]
                    observation_index = [0]
                    forwarded = []

                    def matching(phase, **fields):
                        if fields:
                            forwarded.append((phase, fields))
                            if late == phase + "_at_deadline":
                                clock[0] = 20.0
                            elif phase == late:
                                clock[0] = 20.1
                        return [row for row in [*transfers, *preparations]
                                if row["rui_test_phase"] == phase and all(row.get(name) == value for name, value in fields.items())]

                    diagnostics = SimpleNamespace(records=[*transfers, *preparations], wait=lambda *args, **kwargs: transfers,
                        matching=matching)

                    def command(resource, operation, *args, **kwargs):
                        if (resource, operation) == ("session", "configure"):
                            return {"answer": {"status": "accepted", "session": "abc123"}}
                        if (resource, operation) == ("request", "inspect"):
                            clock[0] += 14.9
                            identity = identities[observation_index[0]]
                            observation_index[0] += 1
                            return {"as_of": str(int(transport.dispatch.time.time())),
                                    "observation": {"state": "completed", "result": {"status": "completed"}, "binding": identity}}
                        clock[0] += 0.2 if late == "release" else 0.01
                        return {"execution": {"custody_occupied": "0", "scratch_used_bytes": "0", "dispatch_fenced": False}}

                    def process(args, **kwargs):
                        if args[0] == "openssl":
                            return SimpleNamespace(returncode=0)
                        if args[0] == "sh":
                            fixed, authentication = os_semantics.HOST_FIXED_DESCRIPTORS, os_semantics.AUTHENTICATION_DESCRIPTORS
                            required = inherited + fixed + codex_h2.DEFAULT_CLIENT_DESCRIPTORS + 10 + authentication + 2 + codex_h2.LINE_DESCRIPTORS
                            limit = int(args[4])
                            launches.append(limit)
                            if limit >= required:
                                return SimpleNamespace(returncode=0, stdout="ready ", stderr="")
                            return SimpleNamespace(returncode=1, stdout="", stderr=(
                                "descriptor capacity insufficient: "
                                f"required={required} soft_limit={limit} inherited={inherited} fixed_host={fixed} "
                                f"clients={codex_h2.DEFAULT_CLIENT_DESCRIPTORS} execution=10 authentication={authentication} self_wake=2 lines={codex_h2.LINE_DESCRIPTORS}"))
                        clock[0] += 5.2 if late == "read" else 4.95
                        key = args[-1]
                        text = "managed-federal" if key == "federal" else f"managed-{key[-1]}"
                        answer = "L" * 8192 + text if key == "message-1" else f"answer-{text}"
                        return SimpleNamespace(returncode=0, stdout=answer.encode(), stderr=b"")

                    def start(args, **kwargs):
                        fixed, authentication = os_semantics.HOST_FIXED_DESCRIPTORS, os_semantics.AUTHENTICATION_DESCRIPTORS
                        full = inherited + fixed + codex_h2.DEFAULT_CLIENT_DESCRIPTORS + 10 + authentication + 2 + codex_h2.LINE_DESCRIPTORS
                        limit = full + (2 if observed else 0)
                        self.assertEqual(int(args[4]), limit)
                        self.assertEqual(kwargs["required_fields"]["intake_capacity"], "100")
                        self.assertEqual(kwargs["required_fields"]["descriptor_requirement"], str(limit))
                        self.assertEqual(kwargs["required_fields"]["descriptor_limit"], str(limit))
                        below_default = full - inherited + 3 - 1
                        self.assertEqual(launches, [below_default] + ([full - 1] if inherited == 4 else []))
                        return SimpleNamespace(pid=1), {}

                    with contextlib.ExitStack() as stack:
                        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                        stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
                        stack.enter_context(patch.dict(codex_h2.os.environ))
                        stack.enter_context(os_semantics.simulate(platform))
                        stack.enter_context(patch.object(transport.time, "monotonic", side_effect=lambda: clock[0]))
                        stack.enter_context(patch.object(codex_h2.tempfile, "mkdtemp", return_value=str(root)))
                        stack.enter_context(patch.object(codex_h2.ssl, "SSLContext"))
                        stack.enter_context(patch.object(codex_h2.h2_fixture, "Endpoint", return_value=endpoint))
                        thread = stack.enter_context(patch.object(codex_h2.threading, "Thread"))
                        thread.return_value.is_alive.return_value = False
                        stack.enter_context(patch.object(codex_h2, "start_ready_process", side_effect=start))
                        stack.enter_context(patch.object(codex_h2, "HostDiagnostics", return_value=diagnostics))
                        stack.enter_context(patch.object(codex_h2.fixture, "command", side_effect=command))
                        stack.enter_context(patch.object(codex_h2.fixture, "message"))
                        stack.enter_context(patch.object(codex_h2.fixture, "stop_host"))
                        stack.enter_context(patch.object(codex_h2.codex, "expected_user_agent", return_value="rui/test-revision"))
                        stack.enter_context(patch.object(codex_h2.subprocess, "run", side_effect=process))
                        if late is None or (not observed and late not in ("read", "release")):
                            codex_h2.run(observed=observed)
                            if observed:
                                self.assertEqual(forwarded, [entry for identity in identities for entry in (
                                    ("preparation_completed", identity), ("codex_transfer", {"operation": identity["operation"]}))])
                        else:
                            with self.assertRaisesRegex(AssertionError, "original deadline|preparation_completed|codex_transfer"):
                                codex_h2.run(observed=observed)

    def test_inherited_allocator_descriptor_preserves_exact_managed_boundary(self):
        with os_semantics.simulate("darwin"):
            fixed, authentication = os_semantics.HOST_FIXED_DESCRIPTORS, os_semantics.AUTHENTICATION_DESCRIPTORS
        for inherited in (3, 4):
            required = inherited + fixed + codex_h2.DEFAULT_CLIENT_DESCRIPTORS + 10 + authentication + 2 + codex_h2.LINE_DESCRIPTORS
            with self.subTest(inherited=inherited):
                rejected = SimpleNamespace(returncode=1, stdout="", stderr=(
                    "rui: descriptor capacity insufficient: "
                    f"required={required} soft_limit=84 inherited={inherited} "
                    f"fixed_host={fixed} clients={codex_h2.DEFAULT_CLIENT_DESCRIPTORS} execution=10 authentication={authentication} self_wake=2 lines={codex_h2.LINE_DESCRIPTORS}\n"))
                with os_semantics.simulate("darwin"):
                    self.assertEqual(codex_h2.assert_managed_descriptor_rejection(rejected, 84), required)

    def test_wrong_owner_populations_cannot_be_accepted_as_inherited_variation(self):
        with os_semantics.simulate("darwin"):
            fixed, authentication = os_semantics.HOST_FIXED_DESCRIPTORS, os_semantics.AUTHENTICATION_DESCRIPTORS
        required = 4 + fixed + codex_h2.DEFAULT_CLIENT_DESCRIPTORS + 10 + authentication + 2 + codex_h2.LINE_DESCRIPTORS
        correct = ("rui: descriptor capacity insufficient: "
                   f"required={required} soft_limit=85 inherited=4 fixed_host={fixed} clients={codex_h2.DEFAULT_CLIENT_DESCRIPTORS} "
                   f"execution=10 authentication={authentication} self_wake=2 lines={codex_h2.LINE_DESCRIPTORS}\n")
        rejected = SimpleNamespace(returncode=1, stdout="", stderr=correct)
        with os_semantics.simulate("darwin"):
            self.assertEqual(codex_h2.assert_managed_descriptor_rejection(rejected, 85), required)
        for before, after in ((f"required={required}", f"required={required - 1}"),
                              (f"authentication={authentication}", f"authentication={authentication - 1}"),
                              ("inherited=4", "inherited=5"), ("soft_limit=85", "soft_limit=84")):
            with self.subTest(before=before):
                rejected = SimpleNamespace(returncode=1, stdout="", stderr=correct.replace(before, after))
                with os_semantics.simulate("darwin"):
                    with self.assertRaises(AssertionError):
                        codex_h2.assert_managed_descriptor_rejection(rejected, 85)


class HeldResponseBoundaryTests(unittest.TestCase):
    def test_complete_response_does_not_wait_for_handler_retirement(self):
        tail_entered = threading.Event()
        release_tail = threading.Event()

        class HeldTail(transport.HeldHandler):
            def __setattr__(self, name, value):
                super().__setattr__(name, value)
                if (name == "close_connection" and value is True
                        and getattr(self, "requestline", "").startswith("POST")
                        and getattr(self, "_headers_buffer", None) == []
                        and not tail_entered.is_set()):
                    tail_entered.set()
                    assert release_tail.wait(5), "post-response handler tail was not released"

        with patch.object(transport, "HeldHandler", HeldTail), \
                patch.object(socket, "getfqdn", side_effect=OSError("reverse DNS unavailable")):
            endpoint = transport.HeldEndpoint()
        endpoint.release_first.set()
        endpoint.start()
        try:
            for text in ("first", "second"):
                connection = http.client.HTTPConnection("127.0.0.1", endpoint.server_port, timeout=3)
                try:
                    body = json.dumps({"input": [{"role": "user", "content": [{"text": text}]}]})
                    connection.request("POST", "/responses", body)
                    response = connection.getresponse()
                    expected, _, _ = transport.dispatch.sse_answer(
                        f"response-{text}", f"reasoning-{text}", f"message-{text}", f"answer-{text}")
                    self.assertEqual(response.status, 200)
                    self.assertEqual(response.read(), expected)
                finally:
                    connection.close()
                self.assertTrue(tail_entered.wait(1))
                self.assertFalse(release_tail.is_set())
            with endpoint.lock:
                self.assertEqual([text for text, _ in endpoint.requests], ["first", "second"])
                self.assertEqual(endpoint.maximum_active, 1)
                self.assertEqual(endpoint.active, 0)
        finally:
            release_tail.set()
            endpoint.retire()


class HeldPopulationCleanupTests(unittest.TestCase):
    def test_actual_caller_preserves_body_error_and_attempts_every_disposal(self):
        self.run_caller("held_population", fail_body=True)

    def test_successful_body_reports_cleanup_failure_after_every_disposal(self):
        self.run_caller("held_population", fail_body=False)

    def test_startup_failure_still_disposes_endpoint(self):
        self.run_caller("held_population", fail_body=False, fail_start=True)

    def test_actual_body_requires_every_caller_eof_before_first_idle_sample(self):
        self.run_caller("held_population", fail_body=False, eof_oracle=True)
        for kind in ("configure", "message", "observe_command", "read_result", "inspect_session"):
            with self.subTest(omitted_eof=kind):
                self.run_caller("held_population", fail_body=False, eof_oracle=True, omitted_eof=kind)

    def test_idle_samples_require_report_retirement_after_every_caller_eof(self):
        for kind in ("configure", "message", "observe_command", "read_result", "inspect_session"):
            with self.subTest(held_report=kind):
                self.run_caller("held_population", fail_body=False, eof_oracle=True, held_report=kind)

    def test_native_retirement_does_not_excuse_a_retained_descriptor(self):
        self.run_caller("held_population", fail_body=False, eof_oracle=True, leaked_descriptor=True)

    def run_caller(self, caller, *, fail_body, fail_start=False, eof_oracle=False, omitted_eof=None, held_report=None, leaked_descriptor=False):
        calls = []
        primary = AssertionError("original held population body failure")
        secondary = RuntimeError("endpoint retirement failure")
        endpoint = SimpleNamespace(server_port=1, lock=contextlib.nullcontext(),
            first_ready=SimpleNamespace(wait=lambda timeout: True), requests=[],
            connections=[], active=1, maximum_active=1, h2_connections=1, start=lambda: None)
        released = [False]

        def release():
            calls.append("release")
            released[0] = True

        endpoint.release_first = SimpleNamespace(set=release)

        def retire():
            calls.append("retire")
            if not eof_oracle:
                raise secondary

        endpoint.retire = retire

        def start(store, *args, env, **kwargs):
            self.assertEqual(env["SQLITE_TMPDIR"], str(store.parent / "sqlite-temp"))
            if fail_start:
                raise primary
            return SimpleNamespace(pid=1, rui_ready_fields={"socket": "/fixture/socket"})

        def message(root, store, key, session, text):
            if fail_body:
                raise primary
            endpoint.requests.append((text, b""))
            endpoint.connections.append(text)

        def observe(store, key, **kwargs):
            if not kwargs:
                return {"binding": {"attempt": "1"}}
            return {"state": "completed", "result": {"status": "completed"}}

        def drain(*args):
            endpoint.active = 0

        reads = []

        def read(store, key, **kwargs):
            reads.append(key)
            text = key.replace("held-message-", "held-")
            return ("answer-" + text).encode()

        replies = []
        samples = []
        real_request = transport.closed_host_request

        def request(socket_path, store, kind, **fields):
            if kind == "message":
                self.assertEqual(fields["session"], "abc123")
                message(None, store, fields["key"], fields["session"], fields["text"]["value"])
            if kind == "observe_command":
                value = {"observation": observe(store, fields["key"],
                         **({"deadline": fields["deadline"]} if "deadline" in fields else {}))}
            elif kind == "read_result":
                value = read(store, fields["key"], deadline=fields["deadline"])
            elif kind == "inspect_session":
                self.assertEqual(fields["session"], "abc123")
                value = {"execution": {"dispatch_fenced": False, "scratch_used_bytes": "0",
                         "custody_occupied": "0" if released[0] else "1"}}
                if released[0]:
                    endpoint.active = 0
            else:
                if kind == "configure":
                    self.assertEqual(fields["session"], "", "wire creation must not request a caller-chosen Session")
                value = {"answer": {"status": "accepted", "session": "abc123"}}
            if not eof_oracle:
                return value
            reply = HostReply(body=value if isinstance(value, bytes) else json.dumps(value).encode(),
                              content_type=b"text/plain" if kind == "read_result" else b"application/json")
            reply.report_released = kind != held_report
            replies.append((kind, reply))
            with patch.object(os_semantics, "unix_stream", return_value=reply):
                if kind == omitted_eof:
                    _, body = control_fixture.read_http_response(reply)
                    return body if kind == "read_result" else json.loads(body)
                return real_request(socket_path, store, kind, **fields)

        def descriptors(pid):
            samples.append(len(replies))
            if eof_oracle and len(samples) >= 2:
                self.assertTrue(all(reply.released for _, reply in replies),
                                "caller has not reached EOF at first idle sample")
                self.assertTrue(all(reply.report_released for _, reply in replies),
                                "caller report remains open after EOF at idle sample")
            count = 11 if leaked_descriptor and len(samples) == 3 else 10
            return [f"{root}/sqlite-temp/#123 (deleted)"] + ["socket"] * count

        def census(deadline, routes):
            if not eof_oracle:
                return
            expected = [{"observe_command": "observe", "inspect_session": "inspect"}.get(kind, kind)
                        for kind, _ in replies]
            self.assertEqual(routes, expected)
            for _, reply in replies:
                reply.report_released = True

        with contextlib.ExitStack() as stack:
            for owner, name, value in (
                    (transport, "HeldEndpoint", lambda **kwargs: endpoint),
                    (transport.time, "sleep", lambda _: None),
                    (transport.subprocess, "check_output", lambda *a, **k: "0"),
                    (transport.os_semantics, "open_descriptor_names", descriptors),
                    (transport, "closed_host_request", request),
                    (transport, "HostDiagnostics", lambda _: SimpleNamespace(
                        observations=SimpleNamespace(plan="transport"), borrower_census=census)),
                    (transport.dispatch, "start_host", start),
                    (transport.dispatch, "configure", lambda *a: "abc123"),
                    (transport.dispatch, "message", message),
                    (transport.dispatch, "observe", observe),
                    (transport.dispatch, "wait_for", lambda predicate, *a, **k: predicate()),
                    (transport.dispatch, "read_result", read),
                    (transport.dispatch, "command", lambda *a, **k:
                     {"execution": {"custody_occupied": "1"}}),
                    (transport, "wait_for_drain", transport.wait_for_drain if eof_oracle else drain),
                    (transport.dispatch, "stop_host", lambda _: calls.append("stop"))):
                stack.enter_context(patch.object(owner, name, side_effect=value))
            output = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
            root = pathlib.Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
            expected = primary if fail_body or fail_start else secondary
            if leaked_descriptor:
                with self.assertRaisesRegex(AssertionError, r"\[10, 11\]"):
                    getattr(transport, caller)(root)
                self.assertEqual(len(samples), 3)
            elif eof_oracle and omitted_eof is None:
                getattr(transport, caller)(root)
                self.assertEqual(len(samples), 3)
                self.assertEqual({kind for kind, _ in replies},
                                 {"configure", "message", "observe_command", "read_result", "inspect_session"})
            elif eof_oracle:
                with self.assertRaisesRegex(AssertionError, "caller has not reached EOF at first idle sample"):
                    getattr(transport, caller)(root)
                self.assertEqual(len(samples), 2, "counterexample must fail at the first idle sample")
            else:
                with self.assertRaises(type(expected)) as raised:
                    getattr(transport, caller)(root)
                self.assertIs(raised.exception, expected)
        order = ["release", "stop"]
        if fail_start:
            order.remove("stop")
        expected_disposals = [*order, "retire"]
        self.assertEqual(calls[-len(expected_disposals):], expected_disposals)
        if not fail_body and not fail_start:
            self.assertEqual(len(endpoint.requests), 8 if omitted_eof else 16)
            if not omitted_eof and not leaked_descriptor:
                self.assertEqual(json.loads(output.getvalue())["requests"], 16)


class OpenAiBaseUrlCleanupTests(unittest.TestCase):
    def test_body_failure_stays_primary_and_every_disposal_runs(self):
        self.run_case(fail_body=True, fail_shutdown=True)

    def test_successful_body_reports_cleanup_failure_after_every_disposal(self):
        self.run_case(fail_body=False, fail_shutdown=True)

    def test_startup_failure_still_disposes_endpoint(self):
        self.run_case(fail_body=False, fail_shutdown=False, fail_start=True)

    def test_clean_run_removes_its_root(self):
        self.run_case(fail_body=False, fail_shutdown=False)

    def test_delayed_discovery_is_observed_before_configuration_while_response_stays_held(self):
        for catalog_available in (False, True):
            with self.subTest(catalog_available=catalog_available):
                self.run_case(fail_body=False, fail_shutdown=False, delay_get=True,
                              catalog_available=catalog_available)

    def run_case(self, *, fail_body, fail_shutdown, fail_start=False, delay_get=False, catalog_available=False):
        calls = []
        primary = AssertionError("original OpenAI base URL body failure")
        secondary = RuntimeError("endpoint shutdown failure")
        bearer = ("Bearer " + codex_h2.codex.OPENAI_KEY).encode()
        get = {b":method": b"GET", b":path": b"/custom/v1/models", b":authority": b"localhost:1", b"authorization": bearer}
        post = {b":method": b"POST", b":path": b"/custom/v1/responses", b":authority": b"localhost:1", b"authorization": bearer}
        requests = [] if delay_get else [get, post]
        phases = []
        original_wait = codex_h2.fixture.wait_for
        binding = {"connection": "openai", "catalog_provider": None}
        listed = {"connections": [{**binding, "source": "live", "models": [
            codex_h2.unknown_model("gpt-6-sol"), codex_h2.unknown_model("custom-model")]}]}
        pending = {"connections": [{**binding, "source": "pending", "models": []}]}
        fallback = {"connections": [{**binding, "source": "catalog_fallback", "models": []}]}
        host_models = {}
        discovery_calls = []

        def shutdown():
            calls.append("shutdown")
            if fail_shutdown:
                raise secondary

        endpoint = SimpleNamespace(server_address=("localhost", 1), request_headers=requests,
                                   lock=threading.Lock(),
                                   connections=["list", "message", "catalog"] if catalog_available else ["list", "message"],
                                   serve_forever=lambda: None, shutdown=shutdown,
                                   server_close=lambda: calls.append("close"))
        thread = SimpleNamespace(start=lambda: None, is_alive=lambda: False,
                                 join=lambda *, timeout: calls.append("join"))

        def start(*args, **kwargs):
            if fail_start:
                raise primary
            host = SimpleNamespace(pid=len(host_models) + 1)
            socket = f"/fixture/socket/{host.pid}"
            payload = json.loads(endpoint.models)
            if "error" in payload:
                self.assertEqual(payload, {"error": "model list unavailable"})
                host_models[socket] = fallback
            else:
                self.assertIn("data", payload)
                host_models[socket] = listed
            return host, {"socket": socket}

        def configure(*args):
            self.assertEqual(discovery_calls, ["refresh", "refresh", "observe", "observe", "observe", "stale"])
            if delay_get:
                self.assertTrue(any(headers[b":method"] == b"GET" and headers[b":path"] == b"/custom/v1/models"
                                    for headers in requests), "configure preceded the discovery GET")
                self.assertEqual(phases, ["pending", "wait", "GET", "observed"])
                phases.append("configure")
            self.assertFalse(endpoint.models_release.is_set(), "discovery response released before configure")
            return {"answer": {"status": "accepted", "session": "s"}}

        def message(*args):
            if fail_body:
                raise primary
            self.assertFalse(endpoint.models_release.is_set(), "discovery response released before POST")
            if delay_get:
                self.assertEqual(phases, ["pending", "wait", "GET", "observed", "configure"])
                requests.append(post)
                phases.append("POST")

        def completed(*args):
            self.assertFalse(endpoint.models_release.is_set(), "discovery response released before Message completed")
            if delay_get:
                self.assertEqual(phases, ["pending", "wait", "GET", "observed", "configure", "POST"])
                phases.append("completed")
            return {"result": {"status": "completed"}}, b"answer-custom-base", None

        def model_list(socket, store, operation, *, mode=None, connection=None, instance=None, generation=None):
            self.assertIn(socket, host_models)
            self.assertEqual(store, root / "store")
            self.assertEqual(operation, "model_list")
            if mode == "refresh":
                self.assertEqual((connection, instance, generation), ("openai", None, None))
                if endpoint.models_release.is_set():
                    self.assertTrue(catalog_available)
                    requests.append({b":method": b"GET", b":path": b"/api.json",
                                     b"if-none-match": b'"catalog-v1"', b"accept-encoding": b"identity"})
                    return {"status": "accepted", "instance": "11" * 16, "generation": 1, "catalog_status": "pending"}
                discovery_calls.append("refresh")
                return {"status": "accepted", "instance": "11" * 16, "generation": 1}
            if mode == "observe":
                self.assertEqual((connection, generation), ("openai", 1))
                if instance == "00" * 16:
                    self.assertFalse(endpoint.models_release.is_set())
                    discovery_calls.append("stale")
                    return {"status": "stale_instance"}
                self.assertEqual(instance, "11" * 16)
                if endpoint.models_release.is_set():
                    discovery_calls.append("succeeded")
                    return {"status": "succeeded", "catalog_status": "validated", **host_models[socket]}
                discovery_calls.append("observe")
                return {"status": "pending"}
            self.assertEqual((mode, connection, instance, generation), (None, None, None, None))
            if endpoint.models_release.is_set():
                requests.append(get.copy())
                return {"catalog_status": "validated", **host_models[socket]}
            if delay_get:
                phases.append("pending")
            return pending

        def wait_for(predicate, description, *args, **kwargs):
            if not delay_get or description != "the initial OpenAI models GET":
                return original_wait(predicate, description, *args, **kwargs)
            self.assertEqual(kwargs.get("timeout"), 20)
            self.assertEqual(phases, ["pending"])
            phases.append("wait")
            self.assertFalse(predicate(), "pending does not prove discovery GET receipt")
            for method, path in ((b"GET", b"/api.json"), (b"POST", b"/custom/v1/models"),
                                 (b"GET", b"/custom/v1/other")):
                with endpoint.lock:
                    requests.append({**get, b":method": method, b":path": path})
                self.assertFalse(predicate(), (method, path))
                with endpoint.lock:
                    requests.pop()

            def receive_get():
                self.assertEqual(phases, ["pending", "wait"])
                with endpoint.lock:
                    requests.append(get)
                phases.append("GET")

            hooks = [*host_process.WAIT_HOOKS, (receive_get, lambda: [])]
            with patch.object(host_process, "WAIT_HOOKS", hooks):
                observed = original_wait(predicate, description, *args, **kwargs)
            self.assertIs(observed, True)
            self.assertEqual(phases, ["pending", "wait", "GET"])
            phases.append("observed")
            return observed

        with tempfile.TemporaryDirectory() as parent, contextlib.ExitStack() as stack:
            root = pathlib.Path(parent) / "root"
            root.mkdir()
            root = root.resolve()
            retained = []
            removed = []
            for owner, name, value in (
                    (codex_h2.tempfile, "mkdtemp", lambda **kwargs: str(root)),
                    (codex_h2.subprocess, "run", lambda *a, **k: None),
                    (codex_h2.ssl, "SSLContext", lambda *a: SimpleNamespace(
                        load_cert_chain=lambda *a: None, set_alpn_protocols=lambda *a: None)),
                    (codex_h2.h2_fixture, "Endpoint", lambda *a, **k: endpoint),
                    (codex_h2.threading, "Thread", lambda **kwargs: thread),
                    (codex_h2, "start_ready_process", start),
                    (codex_h2.h2_fixture, "closed_host_request", model_list),
                    (codex_h2.fixture, "wait_for", wait_for),
                    (codex_h2.fixture, "command", configure),
                    (codex_h2.fixture, "message", message),
                    (codex_h2.fixture, "wait_for_result_release", completed),
                    (codex_h2.fixture, "stop_host", lambda host: calls.append(("stop_host", host.pid))),
                    (codex_h2, "retain_failure_state", lambda label, state: retained.append(state)),
                    (codex_h2.shutil, "rmtree", lambda path: removed.append(path))):
                stack.enter_context(patch.object(owner, name, value))
            stack.enter_context(os_semantics.simulate("linux"))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            expected = primary if fail_body or fail_start else secondary if fail_shutdown else None
            if expected is None:
                codex_h2.openai_base_url_run(catalog_available=catalog_available)
            else:
                with self.assertRaises(type(expected)) as raised:
                    codex_h2.openai_base_url_run(catalog_available=catalog_available)
                self.assertIs(raised.exception, expected)
            disposals = ["shutdown", "close", "join"]
            hosts = [] if fail_start else [1] if fail_body else [1, 2]
            self.assertEqual(list(host_models), [f"/fixture/socket/{pid}" for pid in hosts])
            self.assertEqual(calls, [("stop_host", pid) for pid in hosts] + disposals)
            if not fail_body and not fail_start:
                self.assertEqual(discovery_calls[-1], "succeeded")
            if expected is None:
                self.assertEqual((retained, removed), ([], [root]))
            else:
                self.assertEqual((retained, removed), ([root], []))
            if fail_shutdown and expected is primary:
                self.assertTrue(any("Fixture disposal 2 failed" in note for note in primary.__notes__))


class ObservationDeadlineTests(unittest.TestCase):
    def test_caller_populations_and_final_release_keep_original_budget(self):
        class Released(Exception):
            pass

        cases = (("round_trip", 45, 2), ("held_population", 40, 8),
                 ("held_streams", 45, 100),
                 ("write_failure_isolated", 20, 20), ("isolated_bad_header", 20, 2),
                 ("connection_failure", 20, 2), ("isolated_terminal_stream", 20, 2))
        for name, budget, population in cases:
            phases = ("release",) if name in ("isolated_bad_header", "connection_failure") else ("read", "release")
            for late in (None, *phases):
                for boundary in (0, 0.1) if late else (0,):
                    with self.subTest(caller=name, late=late, boundary=boundary), tempfile.TemporaryDirectory() as temporary:
                        clock = [100.0]
                        observations = [0]
                        released = [name != "isolated_terminal_stream"]
                        start = 100.0
                        clean = {"custody_occupied": "0", "scratch_used_bytes": "0", "dispatch_fenced": False}
                        endpoint = SimpleNamespace(server_address=("localhost", 1), observed_shape=False,
                            ready=SimpleNamespace(wait=lambda timeout: True), connections=["connection"],
                            streams=[("connection", 1, "isolation-target", b""), ("connection", 3, "isolation-sibling", b"")],
                            resets=[1], stream_ids={"isolation-target": 1, "held-0": 1}, answers={},
                            held=SimpleNamespace(wait=lambda timeout: True),
                            held_prefix_bytes=0, held_prefixes={"held-0": 0},
                            release=SimpleNamespace(set=lambda: None, is_set=lambda: False),
                            isolation_release=SimpleNamespace(set=lambda: released.__setitem__(0, True)))
                        if name == "round_trip":
                            endpoint.answers = {f"h2-2-0-{i}": b"answer" for i in range(2)}
                        elif name in ("held_streams", "write_failure_isolated"):
                            prefix = {"held_streams": "held", "write_failure_isolated": "isolated"}[name]
                            endpoint.streams = [None] * population
                            endpoint.answers = {f"{prefix}-{i}": b"answer" for i in range(population)}
                            endpoint.answers["isolated-after"] = b"answer"
                        endpoint.server_port = 1
                        endpoint.first_ready = endpoint.ready
                        endpoint.release_first = SimpleNamespace(set=lambda: None)
                        endpoint.lock = contextlib.nullcontext()
                        endpoint.requests = [(f"held-0-{i}", b"") for i in range(population)]
                        endpoint.active, endpoint.h2_connections = 1, 1
                        endpoint.start = endpoint.retire = lambda: None

                        def observe(store, key, *, deadline=None):
                            if deadline is None:
                                return {"binding": {"turn": "1", "operation": "1", "attempt": "1"}}
                            observations[0] += 1
                            if observations[0] == 1:
                                clock[0] += budget * 0.6
                            status, code = "completed", None
                            if name == "held_streams" and observations[0] == 1:
                                status = "cancelled"
                            if name == "write_failure_isolated" and observations[0] == 1:
                                status, code = "failed", "response_write_failed"
                            if name == "isolated_bad_header":
                                status, code = "failed", ("invalid_provider_headers" if observations[0] == 1 else "provider_http_422")
                            if name == "connection_failure":
                                status, code = "failed", "provider_http_422"
                            if name == "isolated_terminal_stream" and observations[0] == 1:
                                status, code = "failed", "response_scratch_exhausted"
                            assert clock[0] < deadline, "observation exceeded original deadline"
                            return {"state": status, "result": {"status": status, "code": code}}

                        def read(store, key, *, deadline):
                            if late == "read" and observations[0] == population:
                                clock[0] = start + budget + boundary
                            assert clock[0] < deadline, "read exceeded original deadline"
                            if name == "held_population":
                                return f"answer-held-0-{key.rsplit('-', 1)[1]}".encode()
                            return b"unaffected sibling" if name == "isolated_terminal_stream" else b"answer"

                        def command(resource, operation, *args, **kwargs):
                            if (resource, operation) == ("session", "inspect"):
                                if "timeout" not in kwargs:
                                    return {"execution": {**clean, "custody_occupied": str(population) if name == "held_streams" else "1"}}
                                if late == "release" and released[0]:
                                    clock[0] = start + budget + boundary
                                return {"execution": clean}
                            return {"answer": {"status": "accepted", "session": "abc123"}}

                        def request(socket_path, store, kind, **fields):
                            if kind == "observe_command":
                                return {"observation": observe(store, fields["key"], deadline=fields.get("deadline"))}
                            if kind == "read_result":
                                return read(store, fields["key"], deadline=fields["deadline"])
                            if kind == "inspect_session" and "timeout" not in fields:
                                return command("session", "inspect")
                            operation = {"configure": ("session", "configure"), "message": ("session", "send"),
                                         "inspect_session": ("session", "inspect")}[kind]
                            return command(*operation, timeout=fields.get("timeout"))

                        real_drain = transport.wait_for_drain

                        def drain(inspect, deadline):
                            real_drain(inspect, deadline)
                            raise Released()

                        diagnostics = SimpleNamespace(observations=SimpleNamespace(plan="transport"),
                            wait=lambda *args, **kwargs: [{}],
                            matching=lambda *args: [{}], records=[], dispose_interrupt=lambda *args, **kwargs: None)
                        if name == "connection_failure":
                            endpoint.streams = [("connection", i, f"drop-{i % 2}", b"") for i in range(4)]
                        with contextlib.ExitStack() as stack:
                            for owner, attribute, value in (
                                (transport.time, "monotonic", lambda: clock[0]), (transport.time, "sleep", lambda _: None),
                                (transport.dispatch, "start_host", lambda *a, **k:
                                 SimpleNamespace(pid=1, rui_ready_fields={"socket": "socket"})),
                                (transport.dispatch, "stop_host", lambda *a: None),
                                (transport.dispatch, "configure", lambda *a: "abc123"), (transport.dispatch, "message", lambda *a: None),
                                (transport.dispatch, "observe", observe), (transport.dispatch, "read_result", read),
                                (transport.dispatch, "command", command), (transport, "closed_host_request", request),
                                (transport, "wait_for_drain", drain), (transport, "HostDiagnostics", lambda *a: diagnostics),
                                (transport, "HeldEndpoint", lambda: endpoint),
                                (transport.os_semantics, "open_descriptor_names", lambda pid: ["socket"] * 10),
                                (transport.subprocess, "check_output", lambda *a, **k: "0")):
                                stack.enter_context(patch.object(owner, attribute, side_effect=value))
                            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                            with self.assertRaisesRegex(AssertionError, "original deadline") if late else self.assertRaises(Released):
                                root = pathlib.Path(temporary)
                                if name == "round_trip":
                                    transport.round_trip(root, endpoint, 2, root / "ca", rounds=1)
                                elif name == "held_population":
                                    transport.held_population(root)
                                elif name == "isolated_terminal_stream":
                                    transport.isolated_terminal_stream(root, endpoint, "capture")
                                else:
                                    getattr(transport, name)(root, endpoint)

    def test_shared_terminal_result_read_and_release_use_one_deadline(self):
        clean = {"custody_occupied": "0", "scratch_used_bytes": "0", "dispatch_fenced": False}
        for status, durations, accepted in (
                ("failed", (0.1, 0, 0.1), True),
                ("cancelled", (0.1, 0, 0.1), True),
                ("completed", (0.4, 0.3, 0.2), True),
                ("completed", (1, 0, 0), False),
                ("completed", (0.4, 0.6, 0), False),
                ("completed", (0.4, 0.3, 0.3), False)):
            with self.subTest(status=status, durations=durations):
                clock = [0.0]
                observation = {"state": status, "result": {"status": status}}

                def command(resource, operation, *args, timeout, **kwargs):
                    observing = (resource, operation) == ("request", "inspect")
                    clock[0] += durations[0] if observing else durations[2]
                    return {"as_of": str(int(transport.dispatch.time.time())), "observation": observation} if observing else {"execution": clean}

                def read(*args, timeout, **kwargs):
                    self.assertEqual(status, "completed", "terminal failure must not request answer bytes")
                    clock[0] += durations[1]
                    return SimpleNamespace(returncode=0, stdout=b"exact answer", stderr=b"")

                with patch.object(transport.dispatch.time, "monotonic", side_effect=lambda: clock[0]), \
                        patch.object(transport.dispatch, "command", side_effect=command), \
                        patch.object(transport.dispatch.subprocess, "run", side_effect=read):
                    if accepted:
                        result = transport.dispatch.wait_for_result_release(pathlib.Path("/fixture"), "key", "abc123", 1)
                        self.assertEqual(result, (observation, b"exact answer" if status == "completed" else None, clean))
                        self.assertAlmostEqual(clock[0], sum(durations))
                    else:
                        with self.assertRaises(AssertionError):
                            transport.dispatch.wait_for_result_release(pathlib.Path("/fixture"), "key", "abc123", 1)

    def test_result_exchanges_keep_caps_and_reject_late_or_exhausted_evidence(self):
        for kind in ("observe", "read_result"):
            for remaining, elapsed in ((None, 0.1), (0, 0), (0.25, 0.1), (0.25, 0.25), (0.25, 1), (20, 0.1), (20, 16)):
                with self.subTest(kind=kind, remaining=remaining, elapsed=elapsed):
                    clock = [10.0]
                    budgets = []

                    def exchange(*args, timeout, **kwargs):
                        budgets.append(timeout)
                        clock[0] += elapsed
                        return ({"as_of": str(int(transport.dispatch.time.time())),
                                 "observation": {"state": "completed", "result": {"status": "completed"}}} if kind == "observe"
                                else SimpleNamespace(returncode=0, stdout=b"exact answer", stderr=b""))

                    with patch.object(transport.time, "monotonic", side_effect=lambda: clock[0]), \
                            patch.object(transport.dispatch, "command", side_effect=exchange), \
                            patch.object(transport.dispatch.subprocess, "run", side_effect=exchange):
                        operation = getattr(transport.dispatch, kind)
                        if remaining is not None and min(15, remaining) <= elapsed:
                            with self.assertRaisesRegex(AssertionError, "original deadline"):
                                operation(pathlib.Path("/fixture"), "key", deadline=10 + remaining)
                        else:
                            result = operation(pathlib.Path("/fixture"), "key", deadline=None if remaining is None else 10 + remaining)
                            self.assertEqual(result, {"state": "completed", "result": {"status": "completed"}} if kind == "observe" else b"exact answer")
                    self.assertEqual(budgets, [] if remaining == 0 else [15 if remaining is None else min(15, remaining)])

    def test_fragmented_result_and_eof_share_one_exchange_budget(self):
        class TimedReply(HostReply):
            def __init__(self, clock, arrivals):
                super().__init__(content_type=b"text/plain")
                self.clock, self.arrivals = clock, iter(arrivals)
                self.chunks = iter((b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 6\r\n\r\n", b"answer", b""))
                self.request = None

            def settimeout(self, timeout):
                self.timeout = timeout

            def sendall(self, data):
                self.request = data

            def recv(self, size):
                arrival = next(self.arrivals)
                if arrival - self.clock[0] >= self.timeout:
                    raise TimeoutError("remaining socket credit exhausted")
                self.clock[0] = arrival
                chunk = next(self.chunks)
                self.released = not chunk
                return chunk

        for deadline, arrivals, timely in ((1, (0.2, 0.7, 0.9), True), (1, (0.2, 1, 1.1), False),
                                           (1, (0.2, 0.7, 1), False), (45, (8, 16, 16.1), False)):
            with self.subTest(deadline=deadline, arrivals=arrivals):
                clock = [0.0]
                reply = TimedReply(clock, arrivals)
                with patch.object(transport.time, "monotonic", side_effect=lambda: clock[0]), \
                        patch.object(os_semantics, "unix_stream", return_value=reply):
                    if timely:
                        self.assertEqual(transport.closed_host_request("/fixture/socket", pathlib.Path("/fixture"),
                                                                       "read_result", deadline=deadline), b"answer")
                        self.assertTrue(reply.released)
                        self.assertNotIn(b'"deadline"', reply.request)
                    else:
                        with self.assertRaises((TimeoutError, AssertionError)):
                            transport.closed_host_request("/fixture/socket", pathlib.Path("/fixture"),
                                                          "read_result", deadline=deadline)


if __name__ == "__main__":
    host_process.enter()
    unittest.main(argv=[sys.argv[0]])
