#!/usr/bin/env python3
"""Measure what one model call costs the Host loop, and the MySQL server, at many agents.

    loop_cost.py measure --rui BIN --engine sqlite --out run.json
    loop_cost.py measure --rui BIN --engine mysql --mysql-url URL --mysql-sql CMD --out run.json
    loop_cost.py compare --base a.json [b.json] --head c.json [d.json]

With --profile isolated-trace --agents 1, a single Session alternates a no-delay Bash call and an answer.
With --profile mixed, agents continuously submit seeded turns for a timed diagnostic.
For the fixed profiles every agent runs TURNS turns of a profile's calls per turn; each call but the last asks for a
Bash tool that sleeps TOOL_SLEEP seconds. The fake model streams its reply in 4-byte deltas,
first token after 2.4 s, 34 tokens/s. Profile "bench" (the default, what the gate compares)
sends ~430 B replies and ~350 B tool output. Profile "real" sends 1.5 KB replies and 12 KiB tool
output (under the Bash excerpt limit, so all of it enters history), 8 calls per turn: with
--turns 4 a Session's request grows to ~400 KB (p50 ~200 KB over a run), the size of the owner's Store in Nov-Dec 2026
(p50 339 KB). A run records the request bodies the fake model received (request_kb_p50/max).

The loop is the Host thread that used the most CPU; it is the thread every call passes
through. MySQL server cost comes from performance_schema (statement CPU, read before and
after the run, for this run's database only). Each MySQL statement is also matched to the target
call's statement list (verb and first table in plain shape: no WITH, no subquery, no
INSERT ... SELECT, at most one JOIN; schema setup is not counted): off_list_statements_per_call is the input every v3.1 PR must lower, and
compare prints it beside its target of 0. on_list_cpu_ms_per_call is the server CPU the listed statements
still cost, and commits_per_call counts COMMITs (passes) per call, which batching must keep low. --mysql-sql names a command that reads SQL
on stdin and prints tab-separated rows, for example `docker exec -i db mysql -uroot -pPW -N`.

Use --mysql-metrics-dir only with a matching instrumented binary and a dedicated MySQL server.
It enables server-wide Performance Schema stage timers. See docs/verification/gates.md.
The same counters say how wide a batch of chats at one step could be. Each loop pass samples the chats ready for
each step: ready_<step>_p50/p95 over passes that had any (17 means more than 16), ready_<step>_busy_share the share
of passes that had any. trips_<transition>_per_call and same_pass_<transition>_p95 (runs of it in one pass) come from
the transition driver; trips_outside_transitions_per_call is the rest. A transition that runs in cohorts also reports
cohorts_<transition>_per_call and the chats admitted per cohort: cohort_<transition>_mean, _p50 and _p95, where a
partial cohort counts at its real size. redos_per_call and group_rollbacks_per_call count rewound passes and held
groups rolled back. homes_<name>_per_call split each commit by the lane homes its Sessions span: changed,
everything, no_session, one_session, many_one_home2 and span_home2 partition the commits, span_home4 is independent
of that partition: it counts multi-Session commits whose Sessions span more than one home at 4 lanes.

Run on an otherwise idle Linux machine with 4 or more CPUs: the Host gets the lower half of
the CPUs and this script the upper half. Compare base and head on the same machine only.
"""
import argparse
import concurrent.futures
import contextlib
import json
import os
import re
import secrets
import shlex
import shutil
import socketserver
import sqlite3
import ssl
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import NamedTuple
from urllib.parse import urlsplit, urlunsplit

import bash_timing
import mixed_workload
import mysql_cost

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))

TOLERANCE = 0.10
TARGET = {"connection_ms_per_call": 10.0, "statements_per_call": 24.0, "off_list_statements_per_call": 0.0,
          "round_trips_per_call": 5.0, "commits_per_call": 0.35}
GATED = ("loop_ms_per_call", "server_cpu_ms_per_call", "connection_ms_per_call")
COUNTED = ("statements_per_call", "off_list_statements_per_call")
STATEMENT_SLACK = 0.5
TARGET_STATEMENTS = (
    ("SELECT", "session_state"), ("SELECT", "session"), ("SELECT", "session_revision"),
    ("SELECT", "conversation_entry"), ("SELECT", "content_chunk"), ("SELECT", "model_call"),
    ("SELECT", "session_inbox"), ("SELECT", "command"),
    ("INSERT", "model_call"), ("INSERT", "conversation_entry"), ("INSERT", "content"), ("INSERT", "content_chunk"),
    ("INSERT", "action_operation"), ("INSERT", "command"), ("INSERT", "admission"), ("INSERT", "turn"),
    ("INSERT", "session"), ("INSERT", "session_revision"), ("INSERT", "session_state"),
    ("UPDATE", "session_state"), ("UPDATE", "model_call"), ("UPDATE", "action_operation"), ("UPDATE", "store"),
    ("UPDATE", "session_inbox"), ("UPDATE", "turn"))
STATEMENT_VERB = re.compile(r"\s*(SELECT|INSERT INTO|UPDATE|START TRANSACTION|COMMIT|WITH|DELETE|SAVEPOINT|RELEASE|ROLLBACK|SET|"
                            r"CREATE|ALTER|DROP|TRUNCATE|SHOW|USE)\b", re.I)
FIRST_TABLE = {"SELECT": re.compile(r"\bFROM\s+`?(\w+)`?", re.I), "INSERT": re.compile(r"INSERT INTO\s+`?(\w+)`?", re.I),
               "UPDATE": re.compile(r"UPDATE\s+`?(\w+)`?", re.I)}
PREPARED_PLUMBING = re.compile(r"\s*(PREPARE\b|SET\s+@)", re.I)
SCHEMA_VERBS = ("CREATE", "ALTER", "DROP", "TRUNCATE", "SHOW", "USE")
TOOL_SLEEP_S = 2
DELTA_BYTES = 4
FIRST_TOKEN_S = 2.4
TOKENS_PER_S = 34
STREAMS_PER_CONNECTION = 100
RECEIVE_WINDOW = 1 << 30
QUIET_S = 2.0
DRAIN_S = 120
CLIENTS = 32
MEMORY_SAMPLE_S = 1.0

REPLY_LINE = "Reviewed the module and updated the failing case; the assertion now covers the boundary path. "
TOOL_LINE = "test result: ok. 148 passed; 0 failed; 3 ignored; finished in 21.38s"
AGENT_MARK = b"re-run the affected tests for agent-"


class Profile(NamedTuple):
    calls_per_turn: int
    reply_bytes: int
    output_bytes: int

    @property
    def reply(self):
        return (REPLY_LINE * (self.reply_bytes // len(REPLY_LINE) + 1))[:self.reply_bytes]

    @property
    def command(self):
        if self.output_bytes == 0:
            return f"sleep {TOOL_SLEEP_S}; printf '%s' '{TOOL_LINE * 5}'"
        return f"sleep {TOOL_SLEEP_S}; yes '{TOOL_LINE}' | head -c {self.output_bytes}"


PROFILES = {"bench": Profile(calls_per_turn=4, reply_bytes=430, output_bytes=0),
            "real": Profile(calls_per_turn=8, reply_bytes=1500, output_bytes=12 * 1024)}


def user_text(agent, turn):
    return (f"Turn {turn}: re-run the affected tests for agent-{agent} and summarize any failures "
            f"along with the modules they belong to.")


class Request(NamedTuple):
    agent: int | None
    last_call: bool


def classify(body: bytes, calls_per_turn: int) -> Request:
    at = body.rfind(AGENT_MARK)
    if at < 0:
        return Request(None, False)
    digits = body[at + len(AGENT_MARK):at + len(AGENT_MARK) + 12]
    agent = int(digits[:len(digits) - len(digits.lstrip(b"0123456789"))] or b"-1")
    return Request(agent, body.count(b'"function_call_output"', at) >= calls_per_turn - 1)


def sse_events(response_id, with_tool, profile, mixed=None):
    text = profile.reply
    message = {"type": "message", "id": f"{response_id}-m", "status": "completed", "role": "assistant",
               "phase": "commentary" if with_tool else "final_answer",
               "content": [{"type": "output_text", "text": text, "annotations": []}]}
    payloads = [{"type": "response.output_item.added", "output_index": 0, "item": {"type": "message", "id": message["id"]}}]
    payloads += [{"type": "response.output_text.delta", "sequence_number": k, "output_index": 0, "item_id": message["id"],
                  "content_index": 0, "delta": text[k:k + DELTA_BYTES], "logprobs": []}
                 for k in range(0, len(text), DELTA_BYTES)]
    payloads.append({"type": "response.output_item.done", "output_index": 0, "item": message})
    output = [message]
    if with_tool:
        call = {"type": "function_call", "id": f"{response_id}-c", "status": "completed", "name": mixed.tool if mixed else "bash",
                "call_id": f"{response_id}-call",
                "arguments": json.dumps(mixed.arguments if mixed else {"cmd": profile.command, "timeout_ms": None, "description": "Run tests"},
                                        separators=(",", ":"))}
        payloads += [{"type": "response.output_item.added", "output_index": 1, "item": {"type": "function_call", "id": call["id"]}},
                     {"type": "response.output_item.done", "output_index": 1, "item": call}]
        output.append(call)
    payloads.append({"type": "response.completed", "response": {
        "id": response_id, "status": "completed", "model": "model-a-served", "output": output,
        "usage": {"input_tokens": 7, "output_tokens": 11, "total_tokens": 18}}})
    return [b"data: " + json.dumps(p, separators=(",", ":")).encode() + b"\n\n" for p in payloads] + [b"data: [DONE]\n\n"]


def on_target_list(statement: str) -> bool | None:
    if PREPARED_PLUMBING.match(statement):
        return None
    found = STATEMENT_VERB.match(statement)
    if not found:
        return False
    verb = found.group(1).upper().split()[0]
    if verb in SCHEMA_VERBS:
        return None
    if verb in ("START", "COMMIT"):
        return True
    if verb not in FIRST_TABLE:
        return False
    rest = statement[found.end():]
    if re.search(r"\(\s*SELECT\b", rest, re.I) or (verb == "INSERT" and re.search(r"\bSELECT\b", rest, re.I)):
        return False
    if len(re.findall(r"\bJOIN\b", statement, re.I)) > 1:
        return False
    table = FIRST_TABLE[verb].search(statement)
    return table is not None and (verb, table.group(1).lower()) in TARGET_STATEMENTS


def digests_delta(before: list, after: list) -> list:
    earlier = {d['digest']: d for d in before}
    delta = []
    for d in after:
        start = earlier.get(d['digest'], {})
        if d['count'] > start.get('count', 0):
            totals = {k: d[k] - start.get(k, 0) for k in ('count', 'cpu_ms', 'elapsed_ms', 'rows_examined')}
            delta.append(totals | {'digest': d['digest'], 'statement': d['statement']})
    return delta


def off_list(digests: list, count=15) -> dict:
    off = [d for d in digests if on_target_list(d["statement"]) is False]
    off.sort(key=lambda d: -d["cpu_ms"])
    return {"statements": sum(d["count"] for d in off), "cpu_ms": sum(d["cpu_ms"] for d in off),
            "top": [{"count": d["count"], "cpu_ms": round(d["cpu_ms"], 1), "statement": d["statement"][:160]}
                    for d in off[:count]]}


def plumbing(digests: list) -> int:
    return sum(d["count"] for d in digests if PREPARED_PLUMBING.match(d["statement"]))


def commits(digests: list) -> int:
    return sum(d["count"] for d in digests if d["statement"].strip().upper() == "COMMIT")


def due_events(sent_at, now, count):
    if now < sent_at + FIRST_TOKEN_S:
        return 0
    return min(count, int((now - sent_at - FIRST_TOKEN_S) * TOKENS_PER_S) + 1)


def loop_thread(threads: dict) -> tuple[str, float]:
    tid = max(threads, key=lambda t: threads[t])
    return tid, threads[tid]


def per_call(run: dict) -> dict:
    calls = run["calls"]
    row = {"calls": calls, "elapsed_s": round(run["elapsed_s"], 1),
           "calls_per_s": round(calls / run["elapsed_s"], 1),
           "loop_ms_per_call": round(run["loop_cpu_s"] * 1000 / calls, 3),
           "host_ms_per_call": round(run["host_cpu_s"] * 1000 / calls, 3)}
    if run.get("server") is not None:
        server = run["server"]
        row |= {"connection_ms_per_call": round(run["elapsed_s"] * 1000 / calls, 3),
                "server_cpu_ms_per_call": round(server["cpu_ms"] / calls, 3),
                "server_wait_ms_per_call": round(server["wait_ms"] / calls, 3),
                "statements_per_call": round((server["statements"] - run.get("plumbing", 0)) / calls, 1)}
        if run.get("plumbing") is not None:
            row["prepared_plumbing_per_call"] = round(run["plumbing"] / calls, 1)
    if run.get("off_list") is not None:
        row |= {"off_list_statements_per_call": round(run["off_list"]["statements"] / calls, 1),
                "off_list_cpu_ms_per_call": round(run["off_list"]["cpu_ms"] / calls, 3)}
        if run.get("server") is not None:
            row["on_list_cpu_ms_per_call"] = round((run["server"]["cpu_ms"] - run["off_list"]["cpu_ms"]) / calls, 3)
    if run.get("commits") is not None:
        row["commits_per_call"] = round(run["commits"] / calls, 2)
    if "mysql_cost" in run:
        cost = run["mysql_cost"]
        row.update(mysql_cost.per_call(cost, calls))
        elapsed_ms = run["elapsed_s"] * 1000
        row["outside_queries_ms_per_call"] = round((elapsed_ms - cost["query_ms"]) / calls, 4)
        row["query_gap_ms_per_call"] = round((cost["query_ms"] - run["server"]["wait_ms"]) / calls, 4)
        if run.get("added_rtt_ms") == 0.5:
            row["modeled_3ms_commit_ms_per_call"] = round((elapsed_ms - cost["commit_ms"] + 3 * run["commits"]) / calls, 4)
    if 'window' in run:
        window = run['window']
        row.pop('connection_ms_per_call', None)
        row.pop('modeled_3ms_commit_ms_per_call', None)
        row['flush_overlaps'] = sum(window.get('flush_overlaps', {}).values())
        row['window_agents'] = window['agents']
        row['window_calls_per_s'] = window['calls_per_s']
        row['provider_late_ms_p95'] = window['provider_late_ms']['p95']
        for name, times in window['turnaround_ms'].items():
            row.update({f'{name}_turnaround_ms_{q}': value for q, value in times.items()})
        row.update(run.get('window_cost', {}))
        if window.get('bash_overhead_ms'):
            row.update({f'bash_overhead_ms_{q}': value for q, value in window['bash_overhead_ms'].items()})
    if "host_private_dirty_kib" in run:
        row["host_private_dirty_peak_kib"] = run["host_private_dirty_kib"]["peak"]
    return row


def server_delta(before: dict, after: dict) -> dict:
    # MySQL: performance_schema digest totals are cumulative since the server started.
    return {k: after[k] - before[k] for k in ("statements", "cpu_ms", "wait_ms")}


def digest_totals(text: str) -> dict:
    statements, cpu_ps, wait_ps = (int(v) if v not in ("", "NULL") else 0 for v in text.strip().split("\t"))
    return {"statements": statements, "cpu_ms": cpu_ps / 1e9, "wait_ms": wait_ps / 1e9}


def workload(run: dict) -> tuple:
    return run["engine"], run.get("profile", "bench"), run["agents"], run["turns"], "mysql_cost" in run, run.get("added_rtt_ms")


class Comparison(NamedTuple):
    lines: list
    regressed: list


def compare(base: list, head: list, tolerance=TOLERANCE) -> Comparison:
    workloads = {workload(r) for r in base + head}
    if len(workloads) != 1:
        raise ValueError(f"base and head runs must share one engine and workload, got {sorted(workloads, key=str)}")
    mixed = base[0].get('profile') in mixed_workload.TIMED
    rows = [per_call(r) for r in base], [per_call(r) for r in head]
    keys = dict.fromkeys(key for side in rows for row in side for key in row)
    width = max(26, max(map(len, keys)) + 1)
    duration = 'timed window' if mixed else f"{base[0]['turns']} turns"
    lines = [(f"{base[0]['engine']}, {base[0].get('profile', 'bench')} profile, "
              f"{base[0]['agents']} agents x {duration}, "
             f"{len(base)} base and {len(head)} head runs (medians)"),
             f"{'measure':<{width}}{'base':>10}{'head':>10}{'change':>9}"]
    regressed = []
    for key in keys:
        b, h = (statistics.median(row[key] for row in side) if all(key in row for row in side) else None
                for side in rows)
        if b is None or h is None:
            values = ''.join(f"{value:>10g}" if value is not None else f"{'n/a':>10}" for value in (b, h))
            lines.append(f"{key:<{width}}{values}{'n/a':>9}")
            continue
        change = (h - b) / b if b else 0.0
        flag = ""
        if not mixed and ((key in GATED and change > tolerance) or (key in COUNTED and h > b + STATEMENT_SLACK)):
            regressed.append(key)
            flag = "  regressed"
        target = f"  target {TARGET[key]:g}" if not mixed and key in TARGET else ""
        lines.append(f"{key:<{width}}{b:>10g}{h:>10g}{change:>+8.1%}{flag}{target}")
    return Comparison(lines, regressed)


class Model(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 1024

    def __init__(self, tls, profile, window=None):
        self.window = window
        super().__init__(("127.0.0.1", 0), Stream)
        self.tls = tls
        self.profile = profile
        self.lock = threading.Lock()
        self.calls = 0
        self.request_bytes = []
        self.turn_done = {}
        self.failure = None

    def get_request(self):
        sock, address = super().get_request()
        return self.tls.wrap_socket(sock, server_side=True), address

    def response(self, body, started):
        request = classify(body, self.profile.calls_per_turn)
        with self.lock:
            self.calls += 1
            self.request_bytes.append(len(body))
            response_id = f"r{self.calls}"
            call = None
            if self.window:
                if request.agent not in self.turn_done:
                    raise ValueError('mixed request has no active agent')
                call = self.window.request(request.agent, started, response_id)
                request = Request(request.agent, call.tool is None)
        profile = Profile(1, call.reply_bytes, 0) if call else self.profile
        events = sse_events(response_id, not request.last_call, profile, call)
        return response_id, [events, 0, b'', request, started if call else time.monotonic(), call]

    def answered(self, request, call, started, flushed=None):
        with self.lock:
            if call:
                self.window.sent(request.agent, call, started, flushed)
            done = self.turn_done.get(request.agent)
        if request.last_call and done is not None:
            done.set()

    def expect(self, agent):
        done = threading.Event()
        with self.lock:
            self.turn_done[agent] = done
            if self.failure is not None:
                done.set()
        return done

    def fail(self, reason):
        with self.lock:
            if self.failure is None:
                self.failure = reason
            for done in self.turn_done.values():
                done.set()


class Stream(socketserver.BaseRequestHandler):
    def handle(self):
        import h2.config
        import h2.connection
        import h2.settings
        sock = self.request
        self.conn = h2.connection.H2Connection(config=h2.config.H2Configuration(client_side=False))
        self.conn.initiate_connection()
        self.conn.update_settings({h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS: STREAMS_PER_CONNECTION,
                                   h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: RECEIVE_WINDOW})
        self.conn.increment_flow_control_window(RECEIVE_WINDOW)
        sock.sendall(self.conn.data_to_send())
        self.bodies, self.pending, self.began = {}, {}, {}
        try:
            cause = self.serve()
        except Exception as error:
            self.lost(repr(error))
            raise
        self.lost(cause)

    def lost(self, cause):
        if self.bodies or self.pending:
            self.server.fail(f"port {self.server.server_address[1]}: connection ended with {len(self.pending)} replies "
                             f"in flight and {len(self.bodies)} requests unfinished ({cause})")

    def reset(self, event):
        now = time.monotonic()
        if event.stream_id in self.pending:
            _, _, _, request, started, _ = self.pending.pop(event.stream_id)
            who = f"agent {request.agent}"
        elif event.stream_id in self.bodies:
            body = bytes(self.bodies.pop(event.stream_id))
            started = self.began.pop(event.stream_id)
            who = f"agent {classify(body, self.server.profile.calls_per_turn).agent}"
        else:
            return
        self.server.fail(f"{who} stream {event.stream_id} was reset by the Host after {now - started:.1f}s "
                         f"with error code {event.error_code}")

    def serve(self):
        import fixture_socket
        import h2.events
        conn, sock, server = self.conn, self.request, self.server
        bodies, pending, began = self.bodies, self.pending, self.began
        while True:
            now, wake = time.monotonic(), None
            finished = []
            for stream_id, response in list(pending.items()):
                events, sent, unsent, request, started, call = response
                if call:
                    due, at = call.delivery(started, now, len(events))
                else:
                    due = due_events(started, now, len(events))
                    at = started + FIRST_TOKEN_S + due / TOKENS_PER_S if due < len(events) else None
                unsent += b"".join(events[sent:due])
                if at is not None:
                    wake = at if wake is None else min(wake, at)
                while unsent:
                    k = min(len(unsent), conn.local_flow_control_window(stream_id), conn.max_outbound_frame_size)
                    if k <= 0:
                        break
                    conn.send_data(stream_id, unsent[:k])
                    unsent = unsent[k:]
                response[1], response[2] = due, unsent
                if not unsent and due == len(events):
                    conn.end_stream(stream_id)
                    del pending[stream_id]
                    if call:
                        finished.append((request, call, started))
                    elif request.last_call:
                        server.answered(request, call, started)
            if out := conn.data_to_send():
                sock.sendall(out)
            if finished:
                flushed = time.monotonic()
                for result in finished:
                    server.answered(*result, flushed)
            sock.settimeout(None if wake is None else max(0.001, wake - time.monotonic()))
            read = fixture_socket.read_once(sock)
            if read.kind in (fixture_socket.TIMEOUT, fixture_socket.RETRY):
                continue
            if read.kind == fixture_socket.CLOSED:
                return read.reason
            for event in conn.receive_data(read.data):
                if isinstance(event, h2.events.RequestReceived):
                    bodies[event.stream_id] = bytearray()
                    began[event.stream_id] = time.monotonic()
                elif isinstance(event, h2.events.DataReceived):
                    bodies.setdefault(event.stream_id, bytearray()).extend(event.data)
                    conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                elif isinstance(event, h2.events.StreamEnded):
                    body = bytes(bodies.pop(event.stream_id))
                    began.pop(event.stream_id, None)
                    response_id, pending[event.stream_id] = server.response(body, time.monotonic())
                    conn.send_headers(event.stream_id, [(":status", "200"), ("content-type", "text/event-stream"),
                                                        ("x-request-id", response_id), ("openai-model", "model-a-served")])
                elif isinstance(event, h2.events.StreamReset):
                    self.reset(event)


def model_tls(root):
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", root / "key.pem",
                    "-out", root / "cert.pem", "-days", "1", "-subj", "/CN=localhost",
                    "-addext", "subjectAltName=DNS:localhost"], capture_output=True, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    return tls


def thread_cpu_s(pid) -> dict:
    ticks = os.sysconf("SC_CLK_TCK")
    threads = {}
    for tid in os.listdir(f"/proc/{pid}/task"):
        try:
            fields = Path(f"/proc/{pid}/task/{tid}/stat").read_text().rsplit(")", 1)[1].split()
        except OSError:
            continue
        threads[tid] = (int(fields[11]) + int(fields[12])) / ticks
    return threads


def drain(stream, path):
    with open(path, "wb") as sink:
        shutil.copyfileobj(stream, sink)


def quiet(pid):
    import host_process
    used = []

    def settled():
        used.append(sum(thread_cpu_s(pid).values()))
        return len(used) > 1 and used[-1] - used[-2] < 0.02

    host_process.wait_for(settled, "the Host to stop using CPU after the last turn", timeout=600, interval=QUIET_S)


class Mysql:
    def __init__(self, url, sql_command):
        self.command = shlex.split(sql_command)
        self.database = "rui_loop_cost_" + secrets.token_hex(4)
        parts = urlsplit(url)
        self.url = urlunsplit(parts._replace(path="/" + self.database))

    def sql(self, text):
        return subprocess.run(self.command, input=text, text=True, capture_output=True, check=True, timeout=120).stdout

    def create(self, rui):
        ddl = subprocess.run([rui, "store", "schema", "--engine", "mysql"], text=True, capture_output=True,
                             check=True, timeout=60).stdout
        self.sql(f"CREATE DATABASE {self.database} CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_bin;"
                 f"USE {self.database};{ddl}")
        self.sql("UPDATE performance_schema.setup_consumers SET ENABLED='YES' WHERE NAME='events_statements_cpu';")

    def totals(self):
        return digest_totals(self.sql(
            "SELECT IFNULL(SUM(COUNT_STAR),0), IFNULL(SUM(SUM_CPU_TIME),0), IFNULL(SUM(SUM_TIMER_WAIT),0) "
            f"FROM performance_schema.events_statements_summary_by_digest WHERE SCHEMA_NAME='{self.database}';"))

    def commit_ms(self):
        return float(self.sql(
            "SELECT IFNULL(SUM(SUM_TIMER_WAIT),0) FROM performance_schema.events_statements_summary_by_digest "
            f"WHERE SCHEMA_NAME='{self.database}' AND DIGEST_TEXT='COMMIT';")) / 1e9

    def top(self, count=15):
        rows = self.sql(
            "SELECT COUNT_STAR, ROUND(SUM_CPU_TIME/1e9,1), LEFT(DIGEST_TEXT,160) "
            f"FROM performance_schema.events_statements_summary_by_digest WHERE SCHEMA_NAME='{self.database}' "
            f"ORDER BY SUM_CPU_TIME DESC LIMIT {count};")
        return [dict(zip(("count", "cpu_ms", "statement"), line.split("\t"))) for line in rows.splitlines()]

    def digests(self):
        rows = self.sql(
            "SELECT DIGEST, COUNT_STAR, SUM_CPU_TIME/1e9, SUM_TIMER_WAIT/1e9, SUM_ROWS_EXAMINED, "
            "REPLACE(REPLACE(DIGEST_TEXT, CHAR(9), ' '), CHAR(10), ' ') "
            f"FROM performance_schema.events_statements_summary_by_digest WHERE SCHEMA_NAME='{self.database}';")
        return [dict(digest=digest, count=int(n), cpu_ms=float(cpu), elapsed_ms=float(elapsed),
                     rows_examined=int(examined), statement=text)
                for digest, n, cpu, elapsed, examined, text in (line.split('\t', 5) for line in rows.splitlines())]

    def drop(self):
        self.sql(f"DROP DATABASE IF EXISTS {self.database};")


def cpu_halves():
    cpus = sorted(os.sched_getaffinity(0))
    if len(cpus) < 4:
        raise SystemExit(f"loop_cost needs 4 or more CPUs to keep the Host apart from the workload; this has {len(cpus)}")
    return set(cpus[:len(cpus) // 2]), set(cpus[len(cpus) // 2:])


def outcomes_sql(prefix=""):
    return (f"SELECT m.response_id,m.resolution_code,COALESCE(a.resolution_code,'-') FROM {prefix}model_call m "
            f"LEFT JOIN {prefix}action_operation a ON a.parent_operation_id=m.operation_id")


def sqlite_rows(path, sql):
    with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as database:
        return "".join("\t".join("NULL" if value is None else str(value) for value in row) + "\n" for row in database.execute(sql))


def smaps_rollup(pid, metric):
    for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
        if line.startswith(f"{metric}:"):
            return int(line.split()[1])
    raise ValueError(f"/proc/{pid}/smaps_rollup has no {metric}")


def memory_summary(samples: list) -> dict:
    if not samples:
        raise ValueError("no Host Private_Dirty sample: the Host exited before the first read")
    return {"peak": max(samples), "end": samples[-1]}


class MemorySampler:

    def __init__(self, pid):
        self.pid = pid
        self.samples = []
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.thread.start()
        return self

    def run(self):
        while not self.stopped.wait(MEMORY_SAMPLE_S):
            self.read()

    def read(self):
        try:
            self.samples.append(smaps_rollup(self.pid, "Private_Dirty"))
        except (OSError, ValueError):
            pass

    def stop(self):
        self.stopped.set()
        self.thread.join()

    def finish(self):
        self.stop()
        self.read()
        return memory_summary(self.samples)


def measure(rui, engine, agents, turns, cpus, mysql=None, scratch=None, profile="bench", mysql_metrics_dir=None):
    sys.argv = [sys.argv[0], str(rui)]
    import h2_fixture
    import host_process

    with contextlib.ExitStack() as cleanup:
        root = Path(tempfile.mkdtemp(prefix="rui-loop-cost-", dir=scratch))
        cleanup.callback(shutil.rmtree, root, ignore_errors=True)
        store = root / "store"
        store.mkdir(mode=0o700)
        host_cpus, workload_cpus = cpus
        trace = profile.endswith('-trace')
        if trace and mysql is None:
            raise ValueError('mixed tracing requires MySQL')
        window = mixed_workload.Window(agents, profile=profile) if profile in mixed_workload.TIMED else None
        model = Model(model_tls(root), PROFILES['bench'] if window else PROFILES[profile], window)
        cleanup.callback(model.server_close)
        env = dict(os.environ)
        if mysql is not None:
            cleanup.callback(mysql.drop)
            mysql.create(rui)
            if mysql_metrics_dir is not None:
                mysql_cost.enable(mysql)
            env["RUI_LOOP_COST_MYSQL_URL"] = mysql.url
            subprocess.run([rui, "host", "set", "--store", store, "store.mysql.url", "env:RUI_LOOP_COST_MYSQL_URL"],
                           capture_output=True, check=True, timeout=30)
        args = [rui, "host", "serve", "--store", store, "--set", "providers={}",
                "--set", f"providers.codex.endpoint=https://localhost:{model.server_address[1]}/responses",
                "--set", "providers.codex.unauthenticated=true", "--set", f"network.caFile={root / 'cert.pem'}"]
        if host_cpus is not None:
            os.sched_setaffinity(0, host_cpus)
        try:
            host, ready = host_process.start_ready_process(args, env=env, required_fields={"execution": "enabled"},
                                                           observations="mixed_timing" if trace else None, timeout=60)
        finally:
            if workload_cpus is not None:
                os.sched_setaffinity(0, workload_cpus)
        serving = cleanup.enter_context(contextlib.ExitStack())
        serving.callback(host_process.stop_process, host, timeout=120)
        memory = MemorySampler(host.pid).start()
        cleanup.callback(memory.stop)
        for stream, name in ((host.stdout, "stdout"), (host.stderr, "stderr")):
            threading.Thread(target=drain, args=(stream, root / f"host.{name}"), daemon=True).start()
        threading.Thread(target=model.serve_forever, daemon=True).start()
        cleanup.callback(model.shutdown)
        configuration = {**h2_fixture.codex_wait_configuration(root), "permissionMode": "bypass"}
        if window:
            (root / '.git').mkdir()
            configuration['tools'] = ['bash', 'skill', 'read_transcript']
            demo = root / '.agents/skills/demo'
            demo.mkdir(parents=True)
            (demo / 'SKILL.md').write_text('---\nname: demo\ndescription: Demo\n---\nSynthetic check\n')
        clients = threading.Semaphore(CLIENTS)

        def ask(kind, **fields):
            with clients:
                answer = h2_fixture.closed_host_request(ready["socket"], ready["store"], kind, timeout=120, **fields)
            assert answer["answer"]["status"] == "accepted", answer
            return answer["answer"]

        def configure(index):
            return ask("configure", key=f"c{index}", session="", configuration=configuration)["session"]

        if window:
            with concurrent.futures.ThreadPoolExecutor(CLIENTS) as pool:
                sessions = list(pool.map(configure, range(agents)))

        cancelled = threading.Event()

        def agent(index):
            session = sessions[index] if window else configure(index)
            if window and cancelled.wait(max(0, started + window.offsets[index] - time.monotonic())):
                return
            turn = 0
            while (time.monotonic() < window.end if window else turn < turns):
                done = model.expect(index)
                ask("message", key=f"m{index}-{turn}", session=session,
                    text={"state": "value", "value": user_text(index, turn)})
                if not done.wait(600):
                    raise AssertionError(f"agent {index} turn {turn} was never answered")
                if model.failure:
                    raise AssertionError(model.failure)
                turn += 1

        if mysql_metrics_dir is not None:
            if os.sched_getaffinity(host.pid) != host_cpus:
                raise ValueError("Host CPU affinity does not match requested allocation")
            stages_before = mysql_cost.snapshot(mysql)
            commit_before = mysql.commit_ms()
        before_threads = thread_cpu_s(host.pid)
        before_server = mysql.totals() if mysql else None
        before_digests = mysql.digests() if mysql else None
        if mysql_metrics_dir is not None:
            wire_before = mysql_cost.read_wire(mysql_metrics_dir, host.pid)
        started = time.monotonic()
        if window:
            window.start(started)
        samples = []
        if window and mysql_metrics_dir is not None:
            def sample(at):
                if not cancelled.wait(max(0, at - time.monotonic())):
                    samples.append({'at': time.monotonic(), 'wire': mysql_cost.read_wire(mysql_metrics_dir, host.pid),
                                    'stages': mysql_cost.snapshot(mysql), 'wait_ms': mysql.totals()['wait_ms']})

            sampler = threading.Thread(target=lambda: (sample(window.begin), sample(window.end)), daemon=True)
            sampler.start()
        with concurrent.futures.ThreadPoolExecutor(agents) as pool:
            futures = [pool.submit(agent, i) for i in range(agents)]
            try:
                for future in concurrent.futures.as_completed(futures):
                    future.result()
            finally:
                cancelled.set()
        if window:
            def outstanding():
                with model.lock:
                    if model.failure:
                        raise AssertionError(model.failure)
                    return window.outstanding()
            drain_started = time.monotonic()
            host_process.wait_for(outstanding, "every tool follow-up and model reply to finish", timeout=DRAIN_S,
                                  interval=0.1, ready=lambda missing: not missing)
            drain_s = time.monotonic() - drain_started
        quiet(host.pid)
        elapsed = time.monotonic() - started
        if mysql_metrics_dir is not None:
            wire_after = mysql_cost.read_wire(mysql_metrics_dir, host.pid)
        after_threads = thread_cpu_s(host.pid)
        used = {tid: after_threads[tid] - before_threads.get(tid, 0.0) for tid in after_threads}
        tid, loop_cpu = loop_thread(used)
        run = {"engine": engine, "profile": profile, "agents": agents, "turns": turns, "rui": str(rui), "calls": model.calls,
               "elapsed_s": elapsed, "loop_cpu_s": loop_cpu, "host_cpu_s": sum(used.values()),
               "loop_tid_rank": sorted(after_threads, key=int).index(tid),
               "request_kb_p50": round(statistics.median(model.request_bytes) / 1024, 1),
               "request_kb_max": round(max(model.request_bytes) / 1024, 1),
               "host_private_dirty_kib": memory.finish()}
        if window:
            run['turns'] = None
            run['window'] = window.result()
            run['drain_s'] = round(drain_s, 3)
            expected = window.responses
        else:
            expected = agents * turns * PROFILES[profile].calls_per_turn
        assert model.calls == expected, f"{model.calls} model calls, expected {expected}"
        if window and not mysql:
            serving.close()
            window.verify(sqlite_rows(store / "rui.sqlite3", outcomes_sql()))
        if mysql:
            run["server"] = server_delta(before_server, mysql.totals())
            run["top_statements"] = mysql.top()
            workload = digests_delta(before_digests, mysql.digests())
            if window:
                run['workload_digests'] = sorted(workload, key=lambda d: -d['elapsed_ms'])[:30]
            run["off_list"] = off_list(workload)
            run["commits"] = commits(workload)
            run["plumbing"] = plumbing(workload)
            if mysql_metrics_dir is not None:
                cost = mysql_cost.wire_delta(wire_before, wire_after, expected, run["commits"])
                cost.update(mysql_cost.delta(stages_before, mysql_cost.snapshot(mysql)))
                cost["commit_ms"] = mysql.commit_ms() - commit_before
                if cost["commit_ms"] <= 0 or sum(v for k, v in cost.items() if k.startswith("stage_")) <= 0:
                    raise ValueError("Missing MySQL stage or commit timers")
                run["mysql_cost"] = cost
                if window:
                    sampler.join()
                    if len(samples) != 2:
                        raise ValueError('Steady window samples missing')
                    run['window_cost'] = mysql_cost.window_intervals(*samples, run['window']['calls'])
            if window:
                window.verify(mysql.sql(outcomes_sql(f"{mysql.database}.")))
            if trace:
                rows = mysql.sql(f"SELECT response_id,operation_id FROM {mysql.database}.model_call")
                operations = {rid: int(op) for rid, op in (row.split('\t') for row in rows.splitlines())}
                serving.close()
                run['bash_timing'] = bash_timing.checked(host.rui_observations.records, window, operations, require_group=True)
        return run


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("measure")
    run.add_argument("--rui", required=True, type=Path)
    run.add_argument("--engine", choices=("sqlite", "mysql"), required=True)
    run.add_argument("--agents", type=int, default=1000)
    run.add_argument("--turns", type=int, default=2)
    run.add_argument("--profile", choices=(*PROFILES, *mixed_workload.TIMED), default="bench")
    run.add_argument("--mysql-metrics-dir", type=Path, help="Private counter directory for an instrumented Host and isolated MySQL server")
    run.add_argument("--mysql-url", help="Store URL without a database, e.g. mysql://root:pw@host:3306/?ssl-ca=ca.pem")
    run.add_argument("--mysql-sql", help="command that runs SQL from stdin and prints tab-separated rows")
    run.add_argument("--out", required=True, type=Path)
    judge = commands.add_parser("compare")
    judge.add_argument("--base", nargs="+", required=True, type=Path)
    judge.add_argument("--head", nargs="+", required=True, type=Path)
    opts = parser.parse_args(argv)
    if opts.command == "measure":
        mysql = None
        if opts.engine == "mysql":
            if not (opts.mysql_url and opts.mysql_sql):
                parser.error("--engine mysql needs --mysql-url and --mysql-sql")
            mysql = Mysql(opts.mysql_url, opts.mysql_sql)
        if opts.mysql_metrics_dir is not None and not mysql:
            parser.error("--mysql-metrics-dir requires --engine mysql")
        result = measure(opts.rui.resolve(), opts.engine, opts.agents, opts.turns, cpu_halves(), mysql,
                         profile=opts.profile, mysql_metrics_dir=opts.mysql_metrics_dir)
        opts.out.write_text(json.dumps(result, indent=1) + "\n")
        print(json.dumps(per_call(result)))
        return 0
    comparison = compare([json.loads(p.read_text()) for p in opts.base], [json.loads(p.read_text()) for p in opts.head])
    print("\n".join(comparison.lines))
    if comparison.regressed:
        print(f"Loop cost regressed (CPU or connection time per call more than {TOLERANCE:.0%}, or more statements per call): "
              f"{', '.join(comparison.regressed)}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
