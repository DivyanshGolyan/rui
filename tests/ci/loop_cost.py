#!/usr/bin/env python3
"""Measure what one model call costs the Host loop, and the MySQL server, at many agents.

    loop_cost.py measure --rui BIN --engine sqlite --out run.json
    loop_cost.py measure --rui BIN --engine mysql --mysql-url URL --mysql-sql CMD --out run.json
    loop_cost.py compare --base a.json [b.json] --head c.json [d.json]

With --profile isolated-trace --agents 1, a single Session alternates a no-delay shell command and an answer.
With --profile mixed, agents continuously submit seeded turns for a timed diagnostic.
For the fixed profiles every agent runs TURNS turns of a profile's calls per turn; each call but the last asks for a
shell command that sleeps TOOL_SLEEP seconds. The model opens one shell for each agent that needs one.
The report counts these requests in shell_opens. The calls field counts the workload, and CPU totals include setup.
The provider is the Go load generator in harness-bench/loadgen (built from
./cmd/loadgen, or RUI_LOADGEN names a built binary). It streams each reply at 34 tokens/s after a first token
at 2.4 s. Profile "bench" (the default, what the gate compares)
sends ~430 B replies and ~350 B tool output. Profile "real" sends 1.5 KB replies and 12 KiB tool
output (under the Bash excerpt limit, so all of it enters history), 8 calls per turn: with
--turns 4 a Session's request grows to ~400 KB (p50 ~200 KB over a run), the size of the owner's Store in Nov-Dec 2026
(p50 339 KB). The generator records the request bodies it received (request_kb_p50/max).

The loop is the Host thread that used the most CPU; it is the thread every call passes
through. MySQL server cost comes from performance_schema (statement CPU, read before and
after the run, for this run's database only). Each MySQL statement is also matched to the target
call's statement list (verb and first table in plain shape: no WITH, no subquery, no
INSERT ... SELECT, at most one JOIN; schema setup is not counted): off_list_statements_per_call is the input every v3.1 PR must lower, and
compare prints it beside its target of 0. on_list_cpu_ms_per_call is the server CPU the listed statements
still cost, and commits_per_call counts COMMITs per call, which batching must keep low. --mysql-sql names a command that reads SQL
on stdin and prints tab-separated rows, for example `docker exec -i db mysql -uroot -pPW -N`.

Each MySQL run owns a temporary Host interface under /var/tmp. Its scratch I/O may differ from older runs
that used /tmp. Compare both binaries with the same harness and filesystem. Teardown removes the interface
after reaping the Host. A hard kill of the benchmark parent can bypass teardown and leave that directory behind.

Use --mysql-metrics-dir only with a matching instrumented binary and a dedicated MySQL server.
It enables server-wide Performance Schema stage timers. See docs/verification/gates.md.
trips_<transition>_per_call comes from the transition driver; trips_outside_transitions_per_call is the rest. A
transition that runs in cohorts also reports cohorts_<transition>_per_call and the chats admitted per cohort:
cohort_<transition>_mean, _p50 and _p95, where a partial cohort counts at its real size. group_rollbacks_per_call
counts held groups rolled back. homes_<name>_per_call split each commit by the lane homes its Sessions span: changed,
everything, no_session, one_session, many_one_home2 and span_home2 partition the commits, span_home4 is independent
of that partition: it counts multi-Session commits whose Sessions span more than one home at 4 lanes.

Run on an otherwise idle Linux machine with 4 or more CPUs: the Host gets the lower half of
the CPUs and this script the upper half. Compare base and head on the same machine only.
"""
import argparse
import contextlib
import json
import os
import re
import secrets
import select
import shlex
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import Future
from fractions import Fraction
from functools import partial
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
NS = mixed_workload.NS
TOOL_SLEEP_S = 2
FIRST_TOKEN_S = 2.4
TOKENS_PER_S = 34
QUIET_S = 2.0
MEMORY_SAMPLE_S = 1.0

TOOL_LINE = "test result: ok. 148 passed; 0 failed; 3 ignored; finished in 21.38s"


class Profile(NamedTuple):
    calls_per_turn: int
    reply_bytes: int
    output_bytes: int

    @property
    def command(self):
        if self.output_bytes == 0:
            return f"sleep {TOOL_SLEEP_S}; printf '%s' '{TOOL_LINE * 5}'"
        return f"sleep {TOOL_SLEEP_S}; yes '{TOOL_LINE}' | head -c {self.output_bytes}"


PROFILES = {"bench": Profile(calls_per_turn=4, reply_bytes=430, output_bytes=0),
            "real": Profile(calls_per_turn=8, reply_bytes=1500, output_bytes=12 * 1024)}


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


def loop_thread(threads: dict) -> tuple[str, float]:
    tid = max(threads, key=lambda t: threads[t])
    return tid, threads[tid]


def generator_refusal(verdict: str, reasons: list, timing_claim: bool) -> str | None:
    if verdict == "valid" or not timing_claim:
        return None
    return "load generator was the limit: " + "; ".join(reasons)


def _per_call_values(run: dict) -> dict:
    calls = run["calls"]
    row = {"calls": calls, "elapsed_s": round(run["elapsed_s"], 1),
           "calls_per_s": round(calls / run["elapsed_s"], 1),
           "loop_ms_per_call": Fraction(str(run["loop_cpu_s"])) * 1000 / calls,
           "host_ms_per_call": round(run["host_cpu_s"] * 1000 / calls, 3)}
    if run.get("server") is not None:
        server = run["server"]
        row |= {"connection_ms_per_call": Fraction(str(run["elapsed_s"])) * 1000 / calls,
                "server_cpu_ms_per_call": Fraction(str(server["cpu_ms"])) / calls,
                "server_wait_ms_per_call": round(server["wait_ms"] / calls, 3),
                "statements_per_call": Fraction(server["statements"] - run.get("plumbing", 0), calls)}
        if run.get("plumbing") is not None:
            row["prepared_plumbing_per_call"] = round(run["plumbing"] / calls, 1)
    if run.get("off_list") is not None:
        row |= {"off_list_statements_per_call": Fraction(run["off_list"]["statements"], calls),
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


def per_call(run: dict) -> dict:
    row = _per_call_values(run)
    for key in GATED + COUNTED:
        if key in row:
            row[key] = round(float(row[key]), 3 if key in GATED else 1)
    return row


def server_delta(before: dict, after: dict) -> dict:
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
    tolerance = Fraction(str(tolerance))
    rows = [[_per_call_values(r) for r in side] for side in (base, head)]
    keys = dict.fromkeys(key for side in rows for row in side for key in row)
    duration = 'timed window' if mixed else f"{base[0]['turns']} turns"
    lines = [(f"{base[0]['engine']}, {base[0].get('profile', 'bench')} profile, "
              f"{base[0]['agents']} agents x {duration}, "
              f"{len(base)} base and {len(head)} head runs (medians)")]
    table = [("measure", "base", "head", "change", "")]
    regressed = []
    for key in keys:
        b, h = (statistics.median(row[key] for row in side) if all(key in row for row in side) else None
                for side in rows)
        percent = "n/a"
        suffix = ""
        if b is not None and h is not None:
            delta = h - b
            change = delta / b if b else 0.0
            if not mixed and ((key in GATED and change > tolerance) or (key in COUNTED and delta > STATEMENT_SLACK)):
                regressed.append(key)
                suffix = "  regressed"
            if not mixed and key in TARGET:
                suffix += f"  target {TARGET[key]:g}"
            percent = f"{float(change):+.1%}"
        values = ["n/a" if value is None else f"{float(value):g}" for value in (b, h)]
        table.append((key, *values, percent, suffix))

    name_width, base_width, head_width, change_width = (
        max(minimum, max(len(row[i]) for row in table)) for i, minimum in enumerate((25, 9, 9, 7)))
    lines.extend(f"{name:<{name_width}}  {before:>{base_width}} {after:>{head_width}} {percent:>{change_width}}{suffix}"
                 for name, before, after, percent, suffix in table)
    return Comparison(lines, regressed)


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


@contextlib.contextmanager
def worker(name, cancel, work, *args):
    import host_process
    outcome = Future()

    def run():
        if not outcome.set_running_or_notify_cancel():
            return
        try:
            outcome.set_result(work(*args))
        except BaseException as error:
            outcome.set_exception(error)

    thread = threading.Thread(name=name, target=run)
    try:
        thread.start()
        yield outcome
        thread.join()
    except BaseException:
        cancel()
        if thread.ident is not None or not outcome.cancel():
            host_process.dispose_all(thread.join, outcome.result, label=name)
        raise
    failure = outcome.exception()
    if failure is not None:
        failure.add_note(f"Failed worker: {name}")
        raise failure


def pipe_chunks(stream, stopped):
    descriptor = stream.fileno()
    poll = select.poll()
    poll.register(descriptor, select.POLLIN)
    while True:
        finishing = stopped.is_set()
        ready = poll.poll(0 if finishing else 100)
        if finishing and not (ready and ready[0][1] & select.POLLHUP):
            raise RuntimeError("capture stopped with the pipe writer still open")
        if not ready:
            continue
        chunk = os.read(descriptor, 64 * 1024)
        if not chunk:
            return
        yield chunk


def drain(stream, path, stopped):
    import host_process
    chunks = pipe_chunks(stream, stopped)

    def discard():
        for _ in chunks:
            pass

    try:
        sink = open(path, "wb")
        try:
            for chunk in chunks:
                sink.write(chunk)
        except BaseException:
            host_process.dispose_all(sink.close, label="close")
            raise
        sink.close()
    except BaseException:
        host_process.dispose_all(discard, label="discard")
        raise


@contextlib.contextmanager
def on_exit(dispose, *, label=None):
    import host_process
    try:
        yield
    except BaseException as error:
        host_process.dispose_all(partial(dispose, error), label=label)
        raise
    dispose(None)


@contextlib.contextmanager
def cleanup_scope():
    with contextlib.ExitStack() as stack:
        def defer(dispose):
            stack.enter_context(on_exit(lambda _: dispose()))

        yield defer


def pin(cpus, scheduler, defer):
    if cpus is not None:
        original = scheduler.sched_getaffinity(0)
        defer(lambda: scheduler.sched_setaffinity(0, original))
        scheduler.sched_setaffinity(0, cpus)


@contextlib.contextmanager
def serving_host(launch, root, *, cpus=None, scheduler=os):
    import host_process
    stopped = threading.Event()
    with contextlib.ExitStack() as readers, contextlib.ExitStack() as retire:
        retire.enter_context(on_exit(lambda _: stopped.set()))
        with cleanup_scope() as restore:
            pin(cpus, scheduler, restore)
            host, ready = launch()
            retire.enter_context(on_exit(lambda error: host_process.stop_process(host, timeout=120, incoming_error=error)))
        for name in ("stdout", "stderr"):
            path = root / f"host.{name}"
            stream = getattr(host, name)
            readers.enter_context(on_exit(lambda _, stream=stream: stream.close(), label=f"close {path.name}"))
            setattr(host, name, None)
            readers.enter_context(worker(path.name, stopped.set, drain, stream, path, stopped))
        yield host, ready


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

    def commit_seq(self) -> int:
        return int(self.sql(f"SELECT IFNULL(SUM(commit_seq),0) FROM {self.database}.store_lane;"))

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
    return (f"SELECT m.request_id,m.resolution_code,COALESCE(a.resolution_code,'-') FROM {prefix}model_call m "
            f"LEFT JOIN {prefix}action_operation a ON a.parent_operation_id=m.operation_id")


def sqlite_rows(path, sql):
    with contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as database:
        return "".join("\t".join("NULL" if value is None else str(value) for value in row) + "\n" for row in database.execute(sql))


def smaps_rollup(pid, metric):
    for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
        if line.startswith(f"{metric}:"):
            return int(line.split()[1])
    raise ValueError(f"/proc/{pid}/smaps_rollup has no {metric}")


def measure_memory(read, wait):
    peak = 0
    try:
        while not wait(MEMORY_SAMPLE_S):
            peak = max(peak, read())
        end = read()
    except (OSError, ValueError) as error:
        raise ValueError(f"Host Private_Dirty measurement failed: {error}") from error
    return {"peak": max(peak, end), "end": end}


def sample_window(begun, snapshot, receive):
    cancelled = threading.Event()

    def collect():
        samples = []
        for point in ("begin_ns", "end_ns"):
            if cancelled.wait(max(0, begun[point] / NS - time.monotonic())):
                return
            samples.append(snapshot())
        return samples

    with worker("MySQL window", cancelled.set, collect) as samples:
        drained = receive("drained")
    return drained, samples.result()


LOADGEN_BUILT = {}


def loadgen_choice(environ, go_path):
    if environ.get("RUI_LOADGEN"):
        return "binary", environ["RUI_LOADGEN"]
    if go_path is None:
        raise SystemExit("loop_cost needs the Go toolchain (Go 1.24.7) on PATH to build harness-bench/loadgen, "
                         "or RUI_LOADGEN set to a built loadgen binary")
    return "build", go_path


def loadgen_binary() -> str:
    kind, value = loadgen_choice(os.environ, shutil.which("go"))
    if kind == "binary":
        return value
    if "path" not in LOADGEN_BUILT:
        built = Path(tempfile.mkdtemp(prefix="rui-loadgen-")) / "loadgen"
        env = {**os.environ, "GOFLAGS": "-mod=mod", "GOTOOLCHAIN": "local", "CGO_ENABLED": "0"}
        result = subprocess.run([value, "build", "-o", str(built), "./cmd/loadgen"], cwd=ROOT / "harness-bench/loadgen", env=env,
                                capture_output=True, text=True)
        if result.returncode != 0:
            raise SystemExit(f"go build ./cmd/loadgen failed: {result.stderr[-2000:]}")
        LOADGEN_BUILT["path"] = str(built)
    return LOADGEN_BUILT["path"]


def fixed_plan(agents: int, turns: int, profile_name: str) -> tuple[dict, list]:
    profile = PROFILES[profile_name]
    header = {"version": 1, "profile": profile_name, "agents": agents, "mode": "fixed",
              "warmup_ns": 0, "window_ns": 0, "turn_timeout_ns": mixed_workload.TURN_TIMEOUT_S * NS,
              "drain_ns": mixed_workload.DRAIN_S * NS, "cutoff_reply_bytes": 0,
              "reply_line": mixed_workload.REPLY_LINE}
    shell = {"kind": "shell", "command": profile.command, "description": "Run tests",
             "sleep_ns": TOOL_SLEEP_S * NS, "output_bytes": profile.output_bytes}
    rows = []
    for agent in range(agents):
        for turn in range(turns):
            for call in range(profile.calls_per_turn):
                row = {"agent": agent, "turn": turn, "call": call}
                if turn == 0 and call == 0:
                    row["offset_ns"] = 0
                if call == 0:
                    row["prompt"] = mixed_workload.user_text(agent, turn)
                last = call == profile.calls_per_turn - 1
                row.update(first_ns=round(FIRST_TOKEN_S * NS), events_per_s=TOKENS_PER_S,
                           reply_bytes=profile.reply_bytes, action=None if last else shell)
                rows.append(row)
    return header, rows


def prepare_tools(root, rows):
    tools, directories = set(), {}
    for row in rows:
        if row['action'] is None:
            continue
        kind = row['action']['kind']
        if kind in ('shell', 'read'):
            directories.setdefault(row['agent'], set()).add(kind)
            tools.add('shell')
        else:
            tools.add(kind)
    for agent, actions in directories.items():
        directory = root / f'agent-{agent}'
        directory.mkdir()
        if 'read' in actions:
            demo = directory / 'demo'
            demo.mkdir()
            (demo / 'SKILL.md').write_text('---\nname: demo\ndescription: Demo\n---\nSynthetic check\n')
    return sorted(tools)


def workload_calls(calls, total, expected=None):
    if len(calls) != total:
        raise AssertionError(f"{len(calls)} ledger rows, expected {total}")
    opened, planned = set(), []
    for call in calls:
        agent = call['agent']
        if call['kind'] == 'shell_open':
            if agent in opened or call['proof'] != 'verified':
                raise AssertionError(f"invalid shell setup for agent {agent}")
            opened.add(agent)
            continue
        if call['kind'] in ('shell', 'read') and agent not in opened:
            raise AssertionError(f"missing shell setup for agent {agent}")
        planned.append(call)
    if expected is not None and len(planned) != expected:
        raise AssertionError(f"{len(planned)} workload calls, expected {expected}")
    return planned


def check_store(text: str, calls: list) -> None:
    lines = text.splitlines()
    got = dict(line.split("\t", 1) for line in lines)
    if len(got) != len(lines) or got != mixed_workload.outcomes(calls):
        raise ValueError("mixed responses disagree with saved model calls")


def stop_generator(generator) -> None:
    if generator.poll() is None:
        generator.kill()
    generator.wait()


def measure(rui, engine, agents, turns, cpus, mysql=None, scratch=None, profile="bench", mysql_metrics_dir=None,
            binary=None, timing_claim=True, *, scheduler=os):
    import host_process
    from product_defaults import codex_wait_configuration

    with cleanup_scope() as defer:
        root = Path(tempfile.mkdtemp(prefix="rui-loop-cost-", dir=scratch))
        defer(lambda: shutil.rmtree(root, ignore_errors=True))
        store = root / "store"
        store.mkdir(mode=0o700)
        host_cpus, workload_cpus = cpus
        trace = profile.endswith('-trace')
        if trace and mysql is None:
            raise ValueError('mixed tracing requires MySQL')
        timed = profile in mixed_workload.TIMED
        if timed:
            header, plan_rows = mixed_workload.plan(agents, profile)
            plan_rows = list(plan_rows)
        else:
            header, plan_rows = fixed_plan(agents, turns, profile)
        tools = prepare_tools(root, plan_rows)
        work_dir = ["--work-dir", str(root)] if "shell" in tools else []
        (root / "plan").mkdir()
        plan_digest = mixed_workload.write_plan(root / "plan", header, plan_rows)
        ledger = root / "ledger"
        if binary is None:
            binary = loadgen_binary()
        generator_cpus = len(workload_cpus) if workload_cpus is not None else os.cpu_count()
        pin(workload_cpus, scheduler, defer)
        errors = open(root / "loadgen.err", "w")
        defer(errors.close)
        generator = subprocess.Popen([binary, "run", "--plan", str(root / "plan"), "--harness",
                                      str(ROOT / "harness-bench/loadgen/harness/rui.json"), "--out", str(ledger),
                                      "--cpus", str(generator_cpus), *work_dir],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True, bufsize=1)
        defer(generator.stdout.close)
        defer(lambda: host_process.close_stdin(generator))
        defer(lambda: stop_generator(generator))

        def receive(want):
            line = generator.stdout.readline()
            if not line:
                raise AssertionError(f"load generator ended waiting for {want}: rc={generator.wait()}; "
                                     f"{(root / 'loadgen.err').read_text()[-2000:]}")
            message = json.loads(line)
            if message["type"] == "failed":
                raise AssertionError(f"load generator failed: {message.get('reason')} (phase {message.get('phase')}, "
                                     f"agent {message.get('agent')}, turn {message.get('turn')}, "
                                     f"call {message.get('call')}, response {message.get('response_id')}, "
                                     f"state {message.get('state')})")
            if message["type"] != want:
                raise AssertionError(f"load generator sent {message['type']} while waiting for {want}")
            return message

        def send(message):
            generator.stdin.write(json.dumps(message) + "\n")
            generator.stdin.flush()

        listening = receive("listening")
        if listening["plan_digest"] != plan_digest:
            raise AssertionError("load generator read a different plan")
        env = dict(os.environ)
        if mysql is not None:
            defer(mysql.drop)
            mysql.create(rui)
            if mysql_metrics_dir is not None:
                mysql_cost.enable(mysql)
            env["RUI_LOOP_COST_MYSQL_URL"] = mysql.url
            subprocess.run([rui, "host", "set", "--store", store, "store.mysql.url", "env:RUI_LOOP_COST_MYSQL_URL"],
                           capture_output=True, check=True, timeout=30)
        args = [rui, "host", "serve", "--store", store, "--set", "providers={}",
                "--set", f"execution.backgroundAfterMs={header['turn_timeout_ns'] // 1_000_000}",
                "--set", f"providers.codex.endpoint={listening['url']}",
                "--set", "providers.codex.unauthenticated=true", "--set", f"network.caFile={listening['ca_file']}"]
        if mysql is not None:
            runtime = tempfile.TemporaryDirectory(prefix="rui-loop-if-", dir="/var/tmp")
            defer(runtime.cleanup)
            args.extend(["--set", f"interface.dir={runtime.name}"])

        def launch():
            return host_process.start_ready_process(args, env=env, required_fields={"execution": "enabled"},
                                                    observations="mixed_timing" if trace else None, timeout=60)

        with serving_host(launch, root, cpus=host_cpus, scheduler=scheduler) as (host, ready):
            stopped = threading.Event()
            with worker("Host memory", stopped.set, measure_memory,
                        lambda: smaps_rollup(host.pid, "Private_Dirty"), stopped.wait) as memory:
                configuration = {**codex_wait_configuration(), "permissionMode": "bypass", "tools": tools}
                identity = ready["store"] if isinstance(ready["store"], str) else str(Path(ready["store"]).resolve())

                def baseline():
                    base = {}
                    if mysql_metrics_dir is not None:
                        if scheduler.sched_getaffinity(host.pid) != host_cpus:
                            raise ValueError("Host CPU affinity does not match requested allocation")
                        base["stages"] = mysql_cost.snapshot(mysql)
                        base["commit_ms"] = mysql.commit_ms()
                    base["commit_seq"] = mysql.commit_seq() if mysql else None
                    base["threads"] = thread_cpu_s(host.pid)
                    base["server"] = mysql.totals() if mysql else None
                    base["digests"] = mysql.digests() if mysql else None
                    if mysql_metrics_dir is not None:
                        base["wire"] = mysql_cost.read_wire(mysql_metrics_dir, host.pid)
                    return base

                if not timed:
                    before = baseline()
                    started = time.monotonic()
                send({"type": "attach", "users": {"socket": str(ready["socket"]), "store": identity,
                                                  "wire_version": host_process.WIRE_VERSION, "configuration": configuration}})
                receive("prepared")
                if timed:
                    before = baseline()
                    started = time.monotonic()
                send({"type": "go"})
                begun = receive("started")
                if timed and mysql_metrics_dir is not None:
                    def snapshot():
                        return {'at': time.monotonic(), 'wire': mysql_cost.read_wire(mysql_metrics_dir, host.pid),
                                'stages': mysql_cost.snapshot(mysql), 'wait_ms': mysql.totals()['wait_ms']}

                    drained, samples = sample_window(begun, snapshot, receive)
                else:
                    drained = receive("drained")
                quiet(host.pid)
                elapsed = time.monotonic() - started
                if mysql_metrics_dir is not None:
                    wire_after = mysql_cost.read_wire(mysql_metrics_dir, host.pid)
                after_threads = thread_cpu_s(host.pid)
                send({"type": "seal"})
                finished = receive("finished")
                host_process.close_stdin(generator)
                generator.wait(120)
                run_json = json.loads((ledger / "run.json").read_text())
                generator_health = {"verdict": finished["health"], "reasons": run_json["health"].get("reasons") or []}
                refusal = generator_refusal(generator_health["verdict"], generator_health["reasons"], timing_claim)
                if refusal:
                    raise AssertionError(refusal)
                all_calls = [json.loads(line) for line in (ledger / "calls.ndjson").read_text().splitlines()]
                expected = None if timed else agents * turns * PROFILES[profile].calls_per_turn
                calls = workload_calls(all_calls, run_json["calls"], expected)
                used = {tid: after_threads[tid] - before["threads"].get(tid, 0.0) for tid in after_threads}
                tid, loop_cpu = loop_thread(used)
                run = {"engine": engine, "profile": profile, "agents": agents, "turns": turns, "rui": str(rui),
                       "calls": len(calls), "shell_opens": len(all_calls) - len(calls),
                       "elapsed_s": elapsed, "loop_cpu_s": loop_cpu,
                       "host_cpu_s": sum(used.values()), "loop_tid_rank": sorted(after_threads, key=int).index(tid),
                       "request_kb_p50": round(statistics.median(c["request_bytes"] for c in calls) / 1024, 1),
                       "request_kb_max": round(max(c["request_bytes"] for c in calls) / 1024, 1),
                       "generator": run_json["health"]["measured"],
                       "generator_health": generator_health}
                stopped.set()
            run["host_private_dirty_kib"] = memory.result()
            if timed:
                run['turns'] = None
                run['window'] = mixed_workload.reduce(run_json, calls)
                run['drain_s'] = round((drained["at_ns"] - begun["end_ns"]) / NS, 3)
            if mysql:
                run["server"] = server_delta(before["server"], mysql.totals())
                run["top_statements"] = mysql.top()
                workload = digests_delta(before["digests"], mysql.digests())
                if timed:
                    run['workload_digests'] = sorted(workload, key=lambda d: -d['elapsed_ms'])[:30]
                run["off_list"] = off_list(workload)
                run["commits"] = mysql.commit_seq() - before["commit_seq"]
                run["commit_digests"] = commits(workload)
                run["plumbing"] = plumbing(workload)
                if mysql_metrics_dir is not None:
                    cost = mysql_cost.wire_delta(before["wire"], wire_after, run["calls"], run["commits"])
                    cost.update(mysql_cost.delta(before["stages"], mysql_cost.snapshot(mysql)))
                    cost["commit_ms"] = mysql.commit_ms() - before["commit_ms"]
                    if cost["commit_ms"] <= 0 or sum(v for k, v in cost.items() if k.startswith("stage_")) <= 0:
                        raise ValueError("Missing MySQL stage or commit timers")
                    run["mysql_cost"] = cost
                    if timed:
                        run['window_cost'] = mysql_cost.window_intervals(*samples, run['window']['calls'])
                if timed:
                    check_store(mysql.sql(outcomes_sql(f"{mysql.database}.")), all_calls)
                if trace:
                    rows = mysql.sql(f"SELECT request_id,operation_id FROM {mysql.database}.model_call")
                    operations = {rid: int(op) for rid, op in (row.split('\t') for row in rows.splitlines())}
        if timed and not mysql:
            check_store(sqlite_rows(store / "rui.sqlite3", outcomes_sql()), all_calls)
        if trace:
            run['bash_timing'] = bash_timing.checked(host.rui_observations.records,
                                                     mixed_workload.trace_view(run_json, calls), operations,
                                                     require_group=True)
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
        print(f"Loop cost regressed (per-call increase over {TOLERANCE:.0%} for CPU or connection time, "
              f"or over {STATEMENT_SLACK:g} statements): {', '.join(comparison.regressed)}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
