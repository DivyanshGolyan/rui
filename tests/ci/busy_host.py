import argparse
import base64
import contextlib
import json
import os
import pty
import select
import signal
import sqlite3
import subprocess
import tempfile
import termios
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import host_memory as memory
from host_history import FAMILIES, HELD, VERSIONS, Checkpoints, plateau, transfer_peak

WORKERS = 4
SENDERS = 60
SESSIONS = HELD + WORKERS + SENDERS + WORKERS
TOOLS = (
    "shell",
    "list_mcp_servers",
    "find_tools",
    "read_transcript",
    "list_models",
    "search_sessions",
    "start_agent",
    "message_agent",
)
PIXEL = Path(__file__).resolve().parents[2] / "src/codecs/fixtures/image-input/pixel.png"
STATE = "state".ljust(512, "h")


def pressure():
    vm = dict(line.split() for line in Path("/proc/vmstat").read_text().splitlines())
    stalls = {line.split()[0]: int(line.split("total=")[1]) for line in Path("/proc/pressure/memory").read_text().splitlines()}
    return stalls["some"], stalls["full"], int(vm["pswpin"]), int(vm["pswpout"])


def sample(pid):
    lines = Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines()
    fields = {k: int(v) for k, v, unit in (line.split() for line in lines[1:]) if unit == "kB"}
    if fields["Swap:"] or fields["Private_Dirty:"] <= 0:
        raise ValueError("swapped or missing Host pages")
    return fields["Private_Dirty:"]


def transfer(pid, refresh):
    stop = threading.Event()
    readings = []

    def collect():
        while not stop.is_set():
            readings.append((time.monotonic(), sample(pid)))
            stop.wait(0.01)

    with ThreadPoolExecutor(1) as pool:
        worker = pool.submit(collect)
        try:
            refresh()
        finally:
            stop.set()
            worker.result()
    readings.append((time.monotonic(), sample(pid)))
    return transfer_peak(readings)


def model_id(i):
    return "gpt-6-sol" if i == 0 else f"synthetic-{i:04d}".ljust(15 + i % 25, "m")


def catalog(generation):
    groups = {"openai": {"models": {}}, "synthetic": {"models": {}}}
    for i in range(4339):
        name = model_id(i)
        groups["openai" if i < 41 else "synthetic"]["models"][name] = {
            "limit": {"context": 1000000 + (generation if i % 25 == 1 else 0), "output": 32768},
            "name": "p" * 1380,
        }
    data = json.dumps(groups, separators=(",", ":")).encode()
    assert len(data) <= 6400 * 1024
    return data.ljust(6400 * 1024)


def terminal(binary, work, store, session):
    from terminal_screen import SETTLED_PREFIX, fence_key

    master, slave = pty.openpty()
    with contextlib.ExitStack() as cleanup:
        cleanup.callback(os.close, master)
        cleanup.callback(os.close, slave)
        termios.tcsetwinsize(slave, (60, 220))
        child = subprocess.Popen(
            ["setsid", "-c", binary, "session", "resume", "--store", store, session],
            cwd=work,
            env=dict(os.environ, RUI_TEST_SETTLE="1", RUI_TEST_UPGRADE_RELEASES_URL=""),
            stdin=slave,
            stdout=slave,
            stderr=subprocess.DEVNULL,
        )
        try:

            def receive(marker):
                output = bytearray()

                def arrived():
                    assert child.poll() is None
                    if select.select([master], [], [], 0.1)[0]:
                        output.extend(os.read(master, 65536))
                    return marker in output

                memory.host_process.wait_for(arrived, "terminal response", timeout=10, interval=0.001)
                return output

            receive(b"synthetic-")
            for fence, keys in enumerate([b"\x1b[5~" * 8, b"\x1b[<0;33;1M\x1b[<0;33;1m"], start=1):
                os.write(master, keys + fence_key(fence))
                output = receive(SETTLED_PREFIX + str(fence).encode() + b"\x1b\\")
            assert "✕".encode() in output
        finally:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


def prepare(root, families):
    work = root / "work"
    work.mkdir()
    if families:
        (work / "pixel.png").write_bytes(PIXEL.read_bytes())
    with (root / "roots.pem").open("wb") as roots:
        roots.write((root / "cert.pem").read_bytes())
        for i in range(112):
            subprocess.run(
                [
                    "openssl",
                    "req",
                    "-x509",
                    "-new",
                    "-key",
                    root / "key.pem",
                    "-subj",
                    f"/CN=sim-root-{i}",
                    "-days",
                    "1",
                    "-set_serial",
                    str(i + 1),
                ],
                stdout=roots,
                check=True,
            )
    return work


def stop_timer(cli, session, key, root):
    def read(action):
        return json.loads(cli("action", "read", "--session", session, "--action", action))

    def running():
        pending = json.loads(cli("session", "inspect", "--session", session))["actions"]["unresolved"]
        if not pending:
            return None
        (entry,) = pending
        assert entry["tool"] == "timer"
        action = entry["action"]
        status = read(action)
        assert status["final"] is None
        return action if status["state"] == "attempted" else None

    action = memory.host_process.wait_for(running, "active timer", timeout=10)
    reply = json.loads(
        cli(
            "action",
            "stop",
            "--session",
            session,
            "--action",
            action,
            "--key",
            "stop-" + key,
            "--record",
            root / (key + ".json"),
        )
    )
    assert reply["answer"]["status"] == "accepted"

    def resolved():
        status = read(action)
        if status["state"] == "resolved":
            return status["final"]["code"]

    assert memory.host_process.wait_for(resolved, "stopped timer", timeout=10) == "cancelled"


def host_capacity(ready, ceiling):
    limit = int(ready["descriptor_limit"])
    capacity = int(ready["active_capacity"])
    assert limit > 0 and capacity >= HELD + WORKERS
    if ceiling is not None:
        assert capacity == ceiling
    return limit, capacity


def exercise(binary, root, host_env, mode):
    import h2_fixture as fixture

    families = () if mode == "baseline" else FAMILIES
    ceiling = HELD + WORKERS if mode in ("baseline", "capped") else None
    work = prepare(root, families)
    store = root / "history"
    endpoint = fixture.Endpoint(memory.h2_tls(root), 1, sse=True, named_answers=True, held=True)
    endpoint.held_bytes = 16
    endpoint.max_streams = HELD + WORKERS + 2
    endpoint.script_headers = [("x-codex-turn-state", STATE)]
    initial = catalog(0)
    threading.Thread(target=endpoint.serve_forever, daemon=True).start()
    args = memory.codex_args(binary, root, store, endpoint, ceiling)
    args[-1] = "network.caFile=" + str(root / "roots.pem")
    args += [
        "--set",
        f"models.catalogUrl=https://localhost:{endpoint.server_address[1]}/api.json",
    ]
    sessions = []

    def ask(kind, **fields):
        return fixture.closed_host_request(ready["socket"], store, kind, timeout=30, **fields)

    def cli(*cmd):
        return subprocess.check_output([binary, *cmd, "--store", store], timeout=30, stderr=subprocess.PIPE, cwd=work)

    def send(i, key, text):
        reply = ask("message", session=sessions[i], key=key, text={"state": "value", "value": text})
        assert reply["answer"]["status"] == "accepted"

    def result(key, expected):
        cli("request", "wait", "--key", key)
        assert cli("request", "read-result", "--key", key) == expected.encode()

    validations = []

    def check_validations():
        with endpoint.lock:
            headers = [h for h in endpoint.request_headers if h[b":path"] == b"/api.json"]
            responses = list(endpoint.catalog_responses)
        assert len(headers) == len(responses) == len(validations), (len(headers), len(responses), validations)
        for reply, (status, etag, before) in zip(responses, validations):
            assert (reply["status"], reply["etag"]) == (status, etag), reply
            request = reply["headers"]
            assert request[b":method"] == b"GET" and request.get(b"if-none-match") == before, request
            assert b"authorization" not in request and b"chatgpt-account-id" not in request, request

    def refresh(changed):
        generation = int(endpoint.catalog_etag == '"version-2"')
        models = [
            {
                "id": model_id(i),
                "known": True,
                "refused": [],
                "context_window": 1000000 + (generation if i % 25 == 1 else 0),
                "efforts": [],
            }
            for i in sorted(range(41), key=model_id)
        ]
        expected = [{"connection": "codex", "source": "catalog", "catalog_provider": "openai", "models": models}]
        for status in ["200", "304"] if changed else ["304"]:
            check_validations()
            before = validations[-1][1].encode() if validations[-1][0] != "404" else None
            validations.append((status, endpoint.catalog_etag, before))
            ticket = ask("model_list", mode="refresh", connection="codex")
            assert ticket["status"] == "accepted" and ticket["connections"] == []
            assert ticket["catalog_status"] == "pending", ticket

            def settled():
                result = ask(
                    "model_list",
                    mode="observe",
                    connection="codex",
                    instance=ticket["instance"],
                    generation=ticket["generation"],
                )
                assert result["status"] == "unlisted", result
                if result["catalog_status"] == "pending":
                    return False
                assert result["catalog_status"] == "validated", result
                assert result["connections"] == expected, result
                return True

            memory.host_process.wait_for(settled, "catalog " + status, timeout=20, interval=0.25)
            check_validations()
            for _ in range(2):
                fresh = ask("model_list")
                assert fresh["catalog_status"] == "validated" and fresh["connections"] == expected, fresh
            check_validations()

    def read(i):
        session = sessions[HELD + i % WORKERS]
        assert json.loads(cli("session", "inspect", "--session", session))["session"]
        assert len(json.loads(cli("session", "list"))["sessions"]) == SESSIONS + WORKERS

    def clients():
        with ThreadPoolExecutor(3) as pool:
            list(pool.map(read, range(9)))
        assert json.loads(cli("session", "search", "--json", "synthetic"))["hits"]
        terminal(binary, work, store, sessions[HELD])

    checkpoints = Checkpoints()

    def steady(occupied=HELD):
        values = []

        def observe():
            profile = []
            ask("inspect_session", session=sessions[0], profile=profile)
            dispatch = profile[-1]
            if not values and (dispatch & 0xFFFFFFFF != occupied or profile[2] == checkpoints.sampled_ns):
                return dispatch, 0
            values.append(checkpoints.observe(profile, sample(host.pid), occupied))
            return dispatch, len(values)

        memory.host_process.wait_for(
            observe, "three fresh Host readings", interval=0.31, ready=lambda state: state[1] == 3
        )
        return plateau(values)

    start_pressure = pressure()
    with memory.served(
        endpoint,
        args,
        env=dict(os.environ, **(host_env or {})),
        required_fields={"execution": "enabled"},
    ) as (host, ready):
        limit, capacity = host_capacity(ready, ceiling)
        config = dict(
            fixture.codex_wait_configuration(),
            permissionMode="bypass",
            tools=TOOLS + families,
            loadedTools=[t for t in TOOLS + families if t != "read_transcript"],
        )
        for i in range(SESSIONS):
            settings = config if i < HELD + WORKERS else dict(config, loadedTools=TOOLS + families)
            answer = ask("configure", session="", key=f"c{i}", configuration=settings)["answer"]
            assert answer["status"] == "accepted"
            sessions.append(answer["session"])
            if i < HELD:
                send(i, f"hold{i}", f"hold{i}")
        memory.held_exactly(endpoint, HELD)
        memory.host_process.wait_for(
            lambda: int(ask("inspect_session", session=sessions[0])["execution"]["scratch_used_bytes"]),
            f"the start of {HELD} answers in the Host", timeout=30,
            ready=lambda used: used == HELD * endpoint.held_bytes,
        )
        endpoint.sse = False
        rows = {
            "cold": steady(),
            "descriptor_limit": limit,
            "active_capacity": capacity,
            "mode": mode,
            "version": VERSIONS[mode],
        }
        turns = Turns(endpoint, sessions, send, result, work)

        def local_tools():
            for tool in FAMILIES:
                for phase in ("first", "repeat"):
                    turns.single(tool, cli, root)
                    rows[tool + "_" + phase] = steady()

        if mode in ("early", "capped"):
            local_tools()
        memory.host_process.wait_for(
            lambda: ask("model_list")["catalog_status"] == "failed", "startup catalog 404", timeout=20,
        )
        validations.append(("404", '"catalog-v1"', None))
        check_validations()
        with endpoint.lock:
            endpoint.catalog = initial
            endpoint.catalog_etag = '"version-1"'
        refresh(True)
        turns.batch(TOOLS)
        clients()
        rows["warm"] = steady()
        updated = catalog(1)
        with endpoint.lock:
            endpoint.catalog = updated
            endpoint.catalog_etag = '"version-2"'
        rows["transfer"] = transfer(host.pid, lambda: refresh(True))
        rows["refreshed"] = steady()
        repeat = ("shell", "list_mcp_servers", "read_transcript", "list_models", "search_sessions")
        rotations = range(HELD + WORKERS, HELD + WORKERS + SENDERS, WORKERS * len(repeat))
        for first in rotations:
            turns.batch(repeat, first=first)
        rows["rotated"] = steady()
        for i in range(3):
            turns.batch(repeat)
            refresh(False)
            clients()
            rows[f"round{i}"] = steady()
        if mode == "late":
            local_tools()
        if families:
            rows["completed"] = steady()
        endpoint.release.set()
        for i in range(HELD):
            result(f"hold{i}", f"answer-hold{i}")
        rows["drain"] = steady(0)
        check_validations()
        echoed = [h[b"x-codex-turn-state"] for h in endpoint.request_headers if b"x-codex-turn-state" in h]
        assert turns.count == WORKERS * len(TOOLS) + 2 * SENDERS + 2 * len(families)
        opens = WORKERS * (1 + len(rotations) + 3)
        assert echoed == [STATE.encode()] * (turns.count + opens) and not endpoint.resets
        assert len(endpoint.streams) == HELD + 2 * turns.count + opens + 2 * WORKERS
    if pressure() != start_pressure:
        raise ValueError("memory pressure or system paging during trial")
    with contextlib.closing(sqlite3.connect((store / "rui.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
        assert db.execute(
            "select count(*),sum(provider='openai'),sum(context_window=1000001) from provider_model_fact "
            "where generation=(select catalog_generation from store where slot=1)"
        ).fetchone() == (4339, 41, 174)
        expected = {
            ("openai" if i < 41 else "synthetic", model_id(i), 1000000 + (i % 25 == 1), 32768)
            for i in range(4339)
        }
        assert set(db.execute(
            "select provider,model_id,context_window,output_limit from provider_model_fact "
            "where generation=(select catalog_generation from store where slot=1)"
        )) == expected
    return rows


class Turns:
    def __init__(self, endpoint, sessions, send, result, work):
        self.work = work
        self.endpoint = endpoint
        endpoint.script = self.script
        self.sessions = sessions
        self.send = send
        self.result = result
        self.count = 0
        self.extra = []

    def script(self, request, stream):
        import model_fixture as model

        items = request["input"]
        parts = next(x for x in reversed(items) if x.get("role") == "user")["content"]
        text = "".join(x.get("text", "") for x in parts)
        if text.startswith(("childtask-", "Peer sender")):
            self.extra.append(text)
            return model.sse_answer(f"child{stream}", f"r{stream}", f"m{stream}", "synthetic-child-done")[0]
        key = text.partition(" ")[0]
        assert text == (key + " ").ljust(2048, "u") and key in self.answers
        tag = "job-" + key
        options, indicator = {
            "read_image": ({"path": str(self.work / "pixel.png")}, None),
            "watch_github": (
                {"describe": {"target": "pull_request", "event": "check_run"}},
                None,
            ),
            "timer": (
                {"interval_minutes": 10, "message": "local fixture reminder"},
                None,
            ),
            "shell": (None, "0" * 32),
            "read_transcript": ({"kinds": ["user"], "limit": 2}, key),
            "list_mcp_servers": ({}, None),
            "list_models": ({}, "codex"),
            "find_tools": ({"words": "transcript"}, "read_transcript"),
            "search_sessions": ({"query": "synthetic", "limit": 3}, "synthetic"),
            "start_agent": (
                {
                    "task": "childtask-" + key,
                    "attached": False,
                    "spec": {"connection": "codex", "model": "gpt-6-sol", "tools": ["list_mcp_servers"]},
                },
                "started ",
            ),
            "message_agent": (
                {
                    "id": self.sessions[-1 - int(key.split("-")[1])],
                    "text": "letter-" + key,
                },
                "delivered",
            ),
        }[self.tool]
        output = next(
            (
                x.get("output")
                for x in reversed(items)
                if x.get("type") == "function_call_output" and x["call_id"] == tag
            ),
            None,
        )
        if output is None:
            if self.tool == "shell":
                setup = "open-" + key
                if not any(x.get("type") == "function_call_output" and x["call_id"] == setup for x in items):
                    return model.sse_tool_calls("setup-" + key, [model.shell_open(setup, self.work)])
                run = model.shell_run(tag, model.shell_id(request, setup), "printf '%032768d' 0")
                return model.sse_tool_calls("task-" + key, [run])
            return model.sse_tool_calls("task-" + key, [(self.tool, tag, json.dumps(options))])
        if self.tool == "read_image":
            (image,) = [part for part in output if part["type"] == "input_image"]
            assert image["detail"] == "auto"
            assert image["image_url"] == "data:image/png;base64," + base64.b64encode(PIXEL.read_bytes()).decode()
        elif self.tool == "list_mcp_servers":
            listing = json.loads(output)
            assert "error" not in listing and listing["servers"] == [], listing
        elif self.tool == "watch_github":
            fact = json.loads(output)
            assert fact["event"] == "check_run"
            fields = {field["path"]: field for field in fact["fields"]}
            assert "success" in fields["check_run.conclusion"]["values"]
        elif self.tool == "timer":
            assert output == "Action was stopped."
        else:
            assert indicator.lower() in str(output).lower(), self.tool
        return model.sse_answer(
            "a" + key,
            "r" + key,
            "m" + key,
            self.answers[key],
            encrypted_content="e" * 4096,
        )[0]

    def single(self, tool, cli, root):
        self.tool = tool
        key = f"w{self.count}-0"
        answer = f"synthetic-{self.count}-0".ljust(1024, "z")
        self.answers = {key: answer}
        self.send(HELD, key, (key + " ").ljust(2048, "u"))
        if tool == "timer":
            stop_timer(cli, self.sessions[HELD], key, root)
        self.result(key, answer)
        self.count += 1

    def batch(self, tools, first=None):
        for wave, tool in enumerate(tools):
            base = HELD if first is None else first + wave * WORKERS
            self.tool = tool
            self.answers = {
                f"w{self.count}-{i}": f"synthetic-{self.count}-{i}".ljust(1024, "z") for i in range(WORKERS)
            }
            for i, key in enumerate(self.answers):
                self.send(base + i, key, (key + " ").ljust(2048, "u"))
            for key, answer in self.answers.items():
                self.result(key, answer)
            if tool in ("start_agent", "message_agent"):
                memory.host_process.wait_for(lambda: len(self.extra) == WORKERS, "peer turns", timeout=15)
                for key in self.answers:
                    assert sum(text.endswith("-" + key) for text in self.extra) == 1
                self.extra.clear()
            self.count += WORKERS


def trial(binary, host_env=None, mode="early"):
    with tempfile.TemporaryDirectory(prefix="rui-history-") as temp:
        root = Path(temp).resolve()
        os.environ.update(HOME=str(root), TMPDIR=str(root), LANG="C.UTF-8")
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                root / "key.pem",
                "-out",
                root / "cert.pem",
                "-days",
                "1",
                "-subj",
                "/CN=localhost",
                "-addext",
                "subjectAltName=DNS:localhost",
            ],
            check=True,
            capture_output=True,
        )
        return exercise(binary, root, host_env, mode)


def timeout_trial(signum, frame):
    raise TimeoutError("long-lived Host trial exceeded three minutes")


if __name__ == "__main__":
    memory.host_process.enter()
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--mode", choices=VERSIONS, default="early")
    args = parser.parse_args()
    binary = args.binary.resolve()
    with binary.open("rb") as file:
        os.fsync(file.fileno())
    signal.signal(signal.SIGALRM, timeout_trial)
    signal.alarm(180)
    try:
        print(json.dumps(trial(binary, mode=args.mode)))
    except (TimeoutError, ValueError) as error:
        print(json.dumps({"invalid": memory.reason(error)}))
        raise SystemExit(2)
