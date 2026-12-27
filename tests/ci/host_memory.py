#!/usr/bin/env python3
import contextlib
import json
import os
import re
from pathlib import Path
import resource
import socket
import ssl
import statistics
import subprocess
import sys
import tempfile
import threading
from typing import Callable, Iterator, NamedTuple

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
import host_process
import host_history
import loop_cost
import settings_fixture
import os_semantics


def budget(name):
    match = re.search(rf"^pub const {name} = ([0-9_]+);$", (ROOT / "src/memory_budget.zig").read_text(), re.M)
    return int(match[1].replace("_", ""))

RUNS = 7
RAMP_RUNS = 5
GATE_AGENTS = budget("gate_agents")
WAITING_BUDGET = budget("waiting")
MIXED_BUDGET = budget("mixed")
PER_AGENT_BUDGET = budget("per_agent")
RAMP_FROM, RAMP_TO = 100, GATE_AGENTS
SLOPE_AGENTS = RAMP_TO - RAMP_FROM
MIN_RAMP_RUNS = 3
PUBLISH_AGENTS = 100
MIXED_ROW = f"{GATE_AGENTS:,} agents on the mixed workload, peak"
STEADY_READS = 3
FIXTURE_DESCRIPTORS = RAMP_TO + 64
COMPARABLE = ("Numbers are comparable only release to release on the same runner type; "
              "another machine, kernel or glibc reads other values.")


class Scenario(NamedTuple):
    name: str
    metric: str
    read: Callable


class Ramp(NamedTuple):
    at_from: int
    at_to: int

    @property
    def delta(self) -> int:
        return self.at_to - self.at_from


class Verdict(NamedTuple):
    per_agent: int | None
    within: bool
    line: str
    waiting_kib: int | None = None
    mixed_kib: int | None = None


class Readings(NamedTuple):
    rows: dict
    ramps: list | str
    history: tuple[host_history.Workload, list] | str | None = None


def verdict(ramps, mixed="not run", budget=PER_AGENT_BUDGET, waiting_budget=WAITING_BUDGET, mixed_budget=MIXED_BUDGET):
    if isinstance(ramps, str):
        return Verdict(None, False, f"Host memory gate failed: per-agent cost not measured: {ramps}")
    if len(ramps) < MIN_RAMP_RUNS:
        return Verdict(None, False, "Host memory gate failed: per-agent cost not measured: "
                                    f"{len(ramps)} of {RAMP_RUNS} ramp runs completed, "
                                    f"fewer than the {MIN_RAMP_RUNS} needed")
    growth_bytes = statistics.median_high(ramp.delta for ramp in ramps) * 1024
    per_agent = growth_bytes // SLOPE_AGENTS
    waiting_kib = statistics.median_high(ramp.at_to for ramp in ramps)
    total = waiting_kib * 1024
    per_agent_ok = growth_bytes < SLOPE_AGENTS * budget
    waiting_ok = total < waiting_budget
    cost = (f"an agent waiting on the model costs {per_agent:,} bytes (median of {len(ramps)} paired changes), "
            f"{'below' if per_agent_ok else 'at or above'} the {budget:,}-byte budget, "
            f"and {GATE_AGENTS:,} waiting agents take {total:,} bytes, "
            f"{'below' if waiting_ok else 'at or above'} the {waiting_budget:,}-byte waiting budget.")
    if isinstance(mixed, str):
        mixed_kib = None
        mixed_ok = False
        cost += f" The peak private memory on the mixed workload was not measured: {mixed}."
    else:
        mixed_kib = statistics.median_high(mixed)
        mixed_total = mixed_kib * 1024
        mixed_ok = mixed_total <= mixed_budget
        cost += (f" At {GATE_AGENTS:,} agents on the mixed workload, the Host's peak private memory is "
                 f"{mixed_total:,} bytes, {'within' if mixed_ok else 'past'} the {mixed_budget:,}-byte mixed-workload budget.")
    within = per_agent_ok and waiting_ok and mixed_ok
    return Verdict(per_agent, within, f"Host memory gate {'passed' if within else 'failed'}: {cost}", waiting_kib, mixed_kib)


def steady(pid, metric):
    reads = []

    def read():
        reads.append(loop_cost.smaps_rollup(pid, metric))
        return reads[-1] if reads[-STEADY_READS:] == [reads[-1]] * STEADY_READS else None

    return host_process.wait_for(read, f"Host {metric} to stop changing", timeout=10, interval=0.1)


def h2_tls(root):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    return tls


def h2_endpoint(root, requests=0):
    import h2_fixture
    endpoint = h2_fixture.Endpoint(h2_tls(root), requests + 1, sse=True)
    if requests:
        endpoint.max_streams = requests + 1
    threading.Thread(target=endpoint.serve_forever, daemon=True).start()
    return endpoint


@contextlib.contextmanager
def served(endpoint, args, **options):
    try:
        host, ready = host_process.start_ready_process(args, **options)
        try:
            yield host, ready
        finally:
            host_process.stop_process(host)
    finally:
        if endpoint.models_release is not None:
            endpoint.models_release.set()
        endpoint.shutdown()
        endpoint.server_close()


def codex_args(binary, root, store, endpoint, capacity=None):
    ceiling = [] if capacity is None else ["--test-call-ceiling", str(capacity)]
    return [binary, "host", "serve", "--store", store, "--set", f"providers.openai.endpoint=https://localhost:{endpoint.server_address[1]}/v1/responses", *ceiling,
            "--set", "providers={}",
                "--set", "providers.codex.endpoint=" + str(f"https://localhost:{endpoint.server_address[1]}/responses"),
                "--set", "providers.codex.unauthenticated=true",
            "--set", "network.caFile=" + str(root / "cert.pem")]


@contextlib.contextmanager
def empty(binary, root, store):
    endpoint = h2_endpoint(root)
    with served(endpoint, codex_args(binary, root, store, endpoint, PUBLISH_AGENTS), required_fields={"execution": "enabled"}) as (host, _):
        yield host.pid


def admit(ready, store, configuration, start, stop):
    import h2_fixture
    for index in range(start, stop):
        configured = h2_fixture.closed_host_request(ready["socket"], store, "configure", key=f"c{index}",
                                                    session="", configuration=configuration)
        assert configured["answer"]["status"] == "accepted", configured
        sent = h2_fixture.closed_host_request(
            ready["socket"], store, "message", key=f"m{index}", session=configured["answer"]["session"],
            text={"state": "value", "value": f"waiting-{index}"})
        assert sent["answer"]["status"] == "accepted", sent


def held_exactly(endpoint, count):
    host_process.wait_for(lambda: len(endpoint.streams) >= count, f"{count} model requests held open", timeout=120)
    held = endpoint.held_posts()
    received = len(endpoint.streams)
    assert received == len(held) == count, f"{received} model requests received, {len(held)} held, expected exactly {count}"
    return held


@contextlib.contextmanager
def stable_requests(observe, description):
    before = observe()
    assert before, f"no {description} held open"
    yield
    assert observe() == before, f"{description} changed during the memory reading"


@contextlib.contextmanager
def ramp(binary, root, store) -> Iterator[Ramp]:
    import h2_fixture
    endpoint = h2_endpoint(root, RAMP_TO)
    with served(endpoint, codex_args(binary, root, store, endpoint, RAMP_TO),
                required_fields={"execution": "enabled"}) as (host, ready):
        configuration = h2_fixture.codex_wait_configuration(root)

        def sample(start, stop):
            admit(ready, store, configuration, start, stop)
            with stable_requests(lambda: held_exactly(endpoint, stop), "model requests"):
                return steady(host.pid, "Private_Dirty")

        yield Ramp(sample(0, RAMP_FROM), sample(RAMP_FROM, RAMP_TO))


def held_model_listing(endpoint):
    path = b"/v1/models"
    host_process.wait_for(lambda: any(headers[b":path"] == path for headers in list(endpoint.request_headers)),
                          "the OpenAI model listing", timeout=10)
    return stable_requests(lambda: endpoint.held_listings(path), "OpenAI model listing")


@contextlib.contextmanager
def model_listing(binary, root, store):
    endpoint = h2_endpoint(root)
    endpoint.models_release = threading.Event()
    environment = {**os.environ, "RUI_OPENAI_KEY_FILE": str(root / "openai.key"),
                   **os_semantics.system_trust(root / "cert.pem")}
    with served(endpoint, [binary, "host", "serve", "--store", store, "--set", 'providers={"openai":{}}',
                           "--set", f"providers.openai.endpoint=https://localhost:{endpoint.server_address[1]}/v1/responses", "--test-call-ceiling", str(PUBLISH_AGENTS)], env=environment) as (host, _):
        with held_model_listing(endpoint):
            yield host.pid


@contextlib.contextmanager
def mcp_listing(binary, root, store):
    with socket.socket() as silent, host_process.short_interface_directory() as runtime:
        silent.bind(("127.0.0.1", 0))
        silent.listen(1)
        silent.settimeout(10)
        document = {"store": {"sqlite": {"dir": str(store)}},
                    "interface": {"dir": str(runtime), "lifetime": "stdin"},
                    "providers": {"openai": {"endpoint": "https://127.0.0.1:1/v1/responses", "key": {"value": "sk-synthetic"}}},
                    "tools": {"mcp": {"silent": {"url": f"http://127.0.0.1:{silent.getsockname()[1]}/mcp",
                                                 "bearerToken": {"value": "t"}}}}}
        host = subprocess.Popen([binary, "host", "serve", "--settings", "-"], stdin=subprocess.PIPE,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            host.stdin.write(settings_fixture.frame(document))
            host.stdin.flush()
            held, _ = silent.accept()
            with held:
                yield host.pid
        finally:
            host_process.stop_process(host)


def held_scenario(name, metric, open_host):
    def read(binary, root, index):
        runs = []
        for run in range(RUNS):
            with open_host(binary, root, root / f"store-{index}-{run}") as pid:
                runs.append(steady(pid, metric))
        return runs

    return Scenario(name, metric, read)


@contextlib.contextmanager
def restored_process_state():
    argv, affinity = sys.argv, os.sched_getaffinity(0)
    try:
        yield
    finally:
        sys.argv = argv
        os.sched_setaffinity(0, affinity)


def mixed(binary, root, index):
    shortfall = fixture_shortfall(raise_descriptor_limit())
    if shortfall:
        raise RuntimeError(shortfall)
    result = loop_cost.measure(binary, "sqlite", GATE_AGENTS, 1, loop_cost.cpu_halves(), scratch=root,
                               profile="mixed", timing_claim=False)
    return [result["host_private_dirty_kib"]["peak"]]


def raise_descriptor_limit(getrlimit=resource.getrlimit, setrlimit=resource.setrlimit):
    soft, hard = getrlimit(resource.RLIMIT_NOFILE)
    if soft != hard:
        try:
            setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
        except (OSError, ValueError):
            pass
        soft = getrlimit(resource.RLIMIT_NOFILE)[0]
    return soft


def fixture_shortfall(soft, needed=FIXTURE_DESCRIPTORS):
    if soft != resource.RLIM_INFINITY and soft < needed:
        return f"the fixture's descriptor limit is {soft:,}, below the {needed:,} its {RAMP_TO:,} held streams need"
    return None


def completed_ramp(open_ramp, binary, root, store) -> Ramp:
    with open_ramp(binary, root, store) as measured:
        pass
    return measured


def ramp_runs(binary, root, raise_limit=raise_descriptor_limit, open_ramp=ramp):
    shortfall = fixture_shortfall(raise_limit())
    if shortfall:
        return shortfall
    ramps, last = [], "no ramp run started"
    for index in range(RAMP_RUNS):
        try:
            ramps.append(completed_ramp(open_ramp, binary, root, root / f"ramp-store-{index}"))
        except Exception as error:
            last = reason(error)
            print(f"host-memory: ramp run {index + 1} of {RAMP_RUNS} not measured: {last}", file=sys.stderr)
    return ramps or last


SCENARIOS = (
    held_scenario("Empty Host", "Private_Dirty", empty),
    Scenario(MIXED_ROW, "Private_Dirty", mixed),
    held_scenario("Model listing held at start", "Anonymous", model_listing),
    held_scenario("MCP tool listing held at start", "Anonymous", mcp_listing),
)


def measure(binary: Path) -> Readings:
    # procfs: smaps counts a mapped page that is dirty in the page cache as dirty, so a
    # binary just written or unpacked reads several MiB high until written back.
    descriptor = os.open(binary, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
    rows = {}
    with tempfile.TemporaryDirectory(prefix="rui-host-memory-") as temporary:
        root = host_process.canonical_fixture_root(temporary)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", root / "key.pem",
                        "-out", root / "cert.pem", "-days", "1", "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=DNS:localhost"], capture_output=True, check=True)
        (root / "openai.key").write_text("sk-synthetic-openai-key\n")
        (root / "openai.key").chmod(0o600)
        for index, scenario in enumerate(SCENARIOS):
            try:
                with restored_process_state():
                    rows[scenario.name] = scenario.read(binary, root, index)
            except (Exception, SystemExit) as error:
                rows[scenario.name] = reason(error)
        ramps = ramp_runs(binary, root)
    return Readings(rows, ramps, history_runs(binary))


def history_runs(binary, mode="early"):
    trials = []
    for index in range(3):
        try:
            result = subprocess.run([sys.executable, "-B", Path(__file__).with_name("busy_host.py"), binary, "--mode", mode],
                                    text=True, stdout=subprocess.PIPE)
            if result.returncode == 2 and result.stdout:
                return f"trial {index + 1}: {json.loads(result.stdout)['invalid']}"
            result.check_returncode()
            trials.append(json.loads(result.stdout))
        except (Exception, SystemExit) as error:
            return f"trial {index + 1}: {reason(error)}"
    try:
        return host_history.comparable(trials, mode)
    except (ValueError, KeyError, TypeError) as error:
        return reason(error)


def reason(error):
    details = [str(error).strip() or type(error).__name__, *getattr(error, "__notes__", ())]
    parts = [" ".join(detail.split()) for detail in details]
    limit, separator = 300, ". "
    remaining = limit - len(separator) * (len(parts) - 1)
    shortest_first = sorted(range(len(parts)), key=lambda i: len(parts[i]))
    for count, index in enumerate(shortest_first):
        share = remaining // (len(parts) - count)
        if len(parts[index]) > share:
            parts[index] = parts[index][:max(0, share - 3)] + "..."
        remaining -= len(parts[index])
    return separator.join(parts)[:limit]


def runner():
    model = next((line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                  if line.startswith("model name")), "unknown CPU")
    image = " ".join(filter(None, (os.environ.get("ImageOS"), os.environ.get("ImageVersion")))) or "unknown image"
    return {"image": image, "cpu": model, "kernel": os.uname().release, "glibc": os.confstr("CS_GNU_LIBC_VERSION")}


def table_row(name, metric, runs, *, median=None):
    if isinstance(runs, str):
        return f"| {name} | {metric} | not measured: {runs.replace('|', '/')} | | |"
    if median is None:
        median = statistics.median(runs)
    return f"| {name} | {metric} | {len(runs)} | {median:g} | {min(runs)}-{max(runs)} |"


def summary(version, machine, readings, judged):
    ramps = readings.ramps
    if judged.waiting_kib is None:
        legend = "All rows are diagnostic. For even samples, they average the two middle values."
    else:
        legend = (f"For even samples, the gate uses the higher middle value for the measured {GATE_AGENTS:,}-agent "
                  "rows and per-agent growth. Diagnostic rows average the two middle values.")
    lines = ["### Host memory", "",
             f"Measured on {version} on {machine['image']}, {machine['cpu']}, kernel {machine['kernel']}, "
             f"{machine['glibc']}. Values in KiB from /proc/PID/smaps_rollup. Each waiting run measures both counts "
             f"on one Host. {legend}", "",
             "| Scenario | Metric | Runs | Median | Range |", "| --- | --- | --- | --- | --- |",
             table_row("Empty Host", "Private_Dirty", readings.rows.get("Empty Host", "not run")),
             table_row(f"{RAMP_FROM:,} agents waiting on the model", "Private_Dirty",
                       ramps if isinstance(ramps, str) else [ramp.at_from for ramp in ramps]),
             table_row(f"{RAMP_TO:,} agents waiting on the model", "Private_Dirty",
                       ramps if isinstance(ramps, str) else [ramp.at_to for ramp in ramps], median=judged.waiting_kib)]
    for scenario in SCENARIOS[1:]:
        median = judged.mixed_kib if scenario.name == MIXED_ROW else None
        lines.append(table_row(scenario.name, scenario.metric, readings.rows.get(scenario.name, "not run"), median=median))
    if readings.history is not None:
        lines.extend(["", "**Long-lived Host, seven model calls held until drain** (diagnostic, KiB). "
                      "Each run follows one Host. Growth is paired within a run. The transfer peak is sampled "
                      "separately from the quiet readings. Swapped or pressure-affected trials are invalid. "
                      "This workload has not been shown to cover sustained memory in normal use."])
        if not isinstance(readings.history, str):
            workload, trials = readings.history
            lines.append(workload.label())
        lines.extend(["",
                      "| Stage | Metric | Runs | Median | Range |", "| --- | --- | --- | --- | --- |"])
        if isinstance(readings.history, str):
            lines.append(table_row("Long-lived Host", "Private_Dirty", readings.history))
        else:
            for name in trials[0]:
                lines.append(table_row(name, "Private_Dirty", [trial[name] for trial in trials]))
    lines.append("")
    if judged.per_agent is not None:
        deltas = [ramp.delta * 1024 // SLOPE_AGENTS for ramp in ramps]
        lines.append(f"Per agent ({RAMP_FROM:,} -> {RAMP_TO:,} waiting agents, same Host): {judged.per_agent:,} bytes "
                     f"median of {len(ramps)} (range {min(deltas):,}-{max(deltas):,}).")
    else:
        lines.append(f"Per agent ({RAMP_FROM:,} -> {RAMP_TO:,} waiting agents, same Host): not measured.")
    return "\n".join([*lines, "", COMPARABLE, "", judged.line])


def not_measured(why, judged):
    return f"### Host memory\n\nNot measured: {why}\n\n{judged.line}"


def main():
    notes = os.environ.get("RUI_HOST_MEMORY_NOTES")
    try:
        if len(sys.argv) != 2:
            raise ValueError("usage: host_memory.py RUI")
        binary = Path(sys.argv[1]).resolve()
        version = subprocess.run([binary, "--version"], capture_output=True, text=True, timeout=10,
                                 check=True).stdout.strip()
        machine = runner()
        host_process.enter()
        readings = measure(binary)
        judged = verdict(readings.ramps, readings.rows.get(MIXED_ROW, "not run"))
        text = summary(version, machine, readings, judged)
    except (Exception, SystemExit) as error:
        why = reason(error)
        judged = verdict(why)
        text = not_measured(why, judged)
    print(text)
    if notes:
        Path(notes).write_text(text + "\n")
    if not judged.within:
        print(judged.line, file=sys.stderr)
    return 0 if judged.within else 1


if __name__ == "__main__":
    sys.exit(main())
