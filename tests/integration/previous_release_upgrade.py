#!/usr/bin/env python3
"""Gate stopped-Store compatibility and installer activation of a running release."""
import argparse
import contextlib
import hashlib
import json
import os
import pathlib
import re
import resource
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "ci"))

from case_deadline import kill_group
import model_fixture as fixture
import host_process
import os_semantics
import settings_fixture
from host_serve_dialect import HostServeDialect, help_text
from host_process import canonical_fixture_root, dispose_all, start_ready_process, stop_process, wait_for, wait_for_execution_release


def install(checkout, publisher=None, *, released=False, source_artifact=None):
    if publisher is None:
        revision = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=checkout, text=True).strip()
        print(f"Installing current {revision} through ./install.sh", flush=True)
        subprocess.run(["bash", "./install.sh"], cwd=checkout, check=True, timeout=1200)
    else:
        prefix = pathlib.Path(os.environ["HOME"], ".local/lib/rui")
        prefix.mkdir(parents=True, exist_ok=True)
        stage = pathlib.Path(tempfile.mkdtemp(prefix="install.", dir=prefix))
        if released or source_artifact is not None:
            (stage / "bin").mkdir()
            shutil.copy2(source_artifact if source_artifact is not None else checkout / "bin/rui", stage / "bin/rui")
            shutil.copy2(checkout / "THIRD_PARTY_NOTICES.md", stage / "THIRD_PARTY_NOTICES.md")
        else:
            subprocess.run(["zig", "build", "-Doptimize=ReleaseSafe", "--prefix", str(stage)],
                           cwd=checkout, check=True, timeout=1200)
        subprocess.run([publisher, "--publish-install", os.environ["HOME"], str(stage),
                        "released-install" if released else "intentional-source"],
                       check=True, timeout=30)
    binary = pathlib.Path(os.environ["HOME"], ".local/bin/rui")
    print(f"Installed artifact sha256={hashlib.sha256(binary.read_bytes()).hexdigest()}", flush=True)
    return binary


def release_version(binary):
    reported = subprocess.check_output([binary, "--version"], text=True, timeout=5)
    match = re.fullmatch(r"rui (0\.[0-9]+\.[0-9]+) \(.*\)\n", reported)
    assert match, reported
    return match[1]


def build_candidate_release(candidate, root):
    prefix = root / "candidate"
    subprocess.run(["zig", "build", "upgrade-fixture", "--prefix", prefix, "-j2"],
                   cwd=candidate, check=True, timeout=1200)
    return prefix / "bin/rui-upgrade-release-fixture"


RESTART_ALL_BLOCK = """if ! "$prefix/bin/rui" host restart --all; then
    printf '%s\\n' 'Rui was installed, but some Hosts could not be restarted; follow the instructions above and retry rui host restart --all.' >&2
fi
"""


def install_candidate_release(candidate, publisher, root, *, restart=True):
    sys.path.insert(0, str(candidate / "tests/ci"))
    import release

    version = release_version(publisher)
    platform = os_semantics.native_release_target()
    assert platform is not None, "unsupported release platform"
    name = f"rui-{version}-{platform}"
    archive = root / f"{name}.tar.gz"
    with tarfile.open(archive, "w:gz") as packed:
        packed.add(publisher, arcname=f"{name}/bin/rui")
        packed.add(candidate / "THIRD_PARTY_NOTICES.md", arcname=f"{name}/THIRD_PARTY_NOTICES.md")
    with archive.open("rb") as packed:
        digest = hashlib.file_digest(packed, "sha256").hexdigest()
    script = root / "install.sh"
    rendered = release.installer(
        (candidate / "release/install.sh").read_text(), version,
        {target: digest for target in release.PLATFORMS},
        (candidate / "release/publish.sh").read_text(),
        release.download_policy((candidate / "src/download_policy.zig").read_text()))
    if not restart:
        assert rendered.count(RESTART_ALL_BLOCK) == 1, "installer restart block changed"
        rendered = rendered.replace(RESTART_ALL_BLOCK, "")
    script.write_text(rendered)
    tools = root / "tools"
    tools.mkdir()
    curl = tools / "curl"
    curl.write_text("""#!/usr/bin/env python3
import os
import sys
args = sys.argv[1:]
url = os.environ["RUI_UPGRADE_ARCHIVE_URL"]
assert args.count(url) == 1, args
args[args.index(url)] = os.environ["RUI_UPGRADE_LOCAL_ARCHIVE"]
os.execv(os.environ["RUI_UPGRADE_REAL_CURL"], ["curl", *args])
""")
    curl.chmod(0o700)
    real_curl = shutil.which("curl")
    assert real_curl is not None, "release installer requires curl"
    print("Installing candidate through rendered release/install.sh (local native archive)", flush=True)
    result = subprocess.run(["sh", script], capture_output=True, text=True, timeout=60,
        env={**os.environ, "PATH": str(tools) + os.pathsep + os.environ["PATH"],
             "RUI_NO_MODIFY_PATH": "1", "RUI_UPGRADE_REAL_CURL": real_curl,
             "RUI_UPGRADE_ARCHIVE_URL": f"https://github.com/DivyanshGolyan/rui/releases/download/v{version}/{name}.tar.gz",
             "RUI_UPGRADE_LOCAL_ARCHIVE": archive.as_uri()})
    output = result.stdout + result.stderr
    print(output, flush=True)
    assert result.returncode == 0, (result.returncode, output)
    return pathlib.Path(os.environ["HOME"], ".local/bin/rui"), output


def plain_start(binary, store, seed, root):
    log = root / "plain-start.log"
    with log.open("w") as output:
        candidate = subprocess.Popen([binary, "host", "start", "--store", str(store)],
                                     start_new_session=True, stdin=subprocess.DEVNULL,
                                     stdout=output, stderr=subprocess.STDOUT)
    try:
        def old_host_stopped():
            assert candidate.poll() is None, ("host start exited before the previous Host stopped", log.read_text())
            return seed.poll() is not None
        wait_for(old_host_stopped, "previous-release Host to stop", timeout=20, interval=0.005)
    finally:
        kill_group(candidate.pid)
        candidate.wait(timeout=5)
    print(f"Killed the plain host start process group after the previous Host stopped; log {log}", flush=True)


def read_host_status(binary, store, timeout=5):
    return subprocess.run([binary, "host", "status", "--store", store],
                          capture_output=True, text=True, timeout=timeout)


def assert_peer_status(result, wire, store, host):
    status = json.loads(result.stdout)
    assert status["version"] == wire and status["type"] == "host_status", result
    if wire == host["version"]:
        assert result.returncode == 0 and status["status"] == "ready", result
        assert status["instance"] == host["instance"] and status["store"] == str(store), result
    else:
        assert result.returncode == 6 and status["status"] == "incompatible", result


def assert_mutation_refused(dialect, store, session, wire):
    assert wire != host_process.WIRE_VERSION
    command = {"version": wire, "kind": "configure", "store": str(store), "key": "wrong-wire",
               "session": session, "configuration": {"label": "wrong wire"}}
    reply = settings_fixture.post(str(host_process.store_endpoint(store)), "configure", command, expected_status=400)
    assert reply == {"version": host_process.WIRE_VERSION, "type": "invocation_error", "code": "WrongWireVersion"}, reply
    assert dialect.observe(store, command["key"]) == {"status": "absent"}


def assert_recovery_refused(binary, store, record, original, wire):
    saved = json.loads(original)
    kind = saved["kind"]
    assert saved["version"] == wire != host_process.WIRE_VERSION, saved["version"]
    assert saved["key"] == record.stem == f"upgrade-{kind}", record
    result = subprocess.run([binary, "request", "recover", "--store", store, "--record", record, "--kind", kind],
                            capture_output=True, text=True, timeout=10)
    assert result.returncode == 4 and not result.stdout, result
    assert "[request_wire_incompatible]" in result.stderr and "rui request inspect" in result.stderr, result
    assert record.read_bytes() == original, record


def assert_tool_history(report, saved, fresh):
    revision, = report["full"]["session_revisions"]
    assert revision["command_key"] == "upgrade-configure", revision
    assert revision["tools"] == revision["loaded_tools"] == saved, revision
    assert report["session"]["tools"] == report["session"]["loaded_tools"] == fresh, report["session"]
    offers = [operation["offered_tools"] for operation in report["full"]["model_operations"]]
    assert offers == [saved, fresh], offers


def assert_running_upgrade(dialect, binary, store, seed, previous, version, output, *, reused=None):
    state, shown = dialect.host_status(binary, store, 5)
    assert state == "ready", shown
    current = json.loads(shown)
    assert current["store"] == previous["store"] == str(store), shown
    assert int(current["active_capacity"]) >= 1, (previous, current)
    assert current["paused"] == previous["paused"], (previous, current)
    assert current["capabilities"]["bash"] == previous["capabilities"]["bash"], (previous, current)
    served = host_process.connection_routes(current["capabilities"])
    prior = previous["capabilities"]
    before = prior["providers"] if "providers" in prior else host_process.connection_routes(prior)
    for name in set(before) | set(served):
        assert served.get(name, "unserved") == before.get(name, "unserved"), (previous, current)
    with os_semantics.unix_stream() as connection:
        connection.settimeout(5)
        connection.connect(str(host_process.store_endpoint(store)))
        pid = os_semantics.socket_peer_pid(connection)
    executable = os_semantics.process_executable(pid)
    assert release_version(binary) == version, "installer did not select the candidate version"
    if reused is not None:
        assert output is None and current["version"] == previous["version"] == host_process.WIRE_VERSION
        assert current["instance"] == previous["instance"] and seed.poll() is None, shown
        assert pid == seed.pid and executable == reused, (pid, executable, reused)
        return current
    assert current["instance"] != previous["instance"], "installer left the old Host running"
    assert pid != seed.pid, "installer kept the previous-release process"
    assert executable == binary.resolve(), (executable, binary.resolve())
    assert release_version(executable) == version, "serving Host is not the candidate version"
    if output is not None:
        assert f"{store}: restarted on {version}" in output, output
    wait_for(lambda: seed.poll() is not None, "previous-release Host retirement", timeout=10)
    print(f"Running Host upgraded to {version}, instance {previous['instance']} → {current['instance']}", flush=True)
    return current


def supported_range(checkout):
    steps = checkout / "src/store/migrations.zig"
    if steps.exists():
        source = steps.read_text()
        baseline = int(re.search(r"^pub const baseline: u32 = (\d+);$", source, re.MULTILINE)[1])
        return baseline, baseline + len(re.findall(r"^    \.\{", source, re.MULTILINE))
    source = (checkout / "src/store/schema.zig").read_text()
    baseline = re.search(r"pub const migration_baseline: u32 = (\d+);", source)
    return int(baseline[1]), supported_format(checkout)


def supported_format(checkout):
    if (checkout / "src/store/migrations.zig").exists():
        return supported_range(checkout)[1]
    path = checkout / "src/store/schema.zig"
    source = (path if path.exists() else checkout / "src/store.zig").read_text()
    return int(re.search(r"pub const schema_version: u32 = (\d+);", source)[1])




class Dialect(HostServeDialect):
    NEWEST = {"resource_first": True, "host_settings": True, "address_send": False, "send_flag": "--session",
              "short_ids": True, "stdin_message": True, "pause": ("host", "pause"), "binding_name": "connection"}

    def __init__(self, binary, *, newest=False):
        super().__init__(binary, newest=newest)
        send_help = (help_text(binary, "session", "send") if self.resource_first
                     else help_text(binary))
        assert send_help, f"No command help from {binary}"
        self.address_send = "--to ADDRESS" in send_help
        self.send_flag = "--to" if "--to ID" in send_help else "--session"
        self.short_ids = "--to ID" in send_help or "Requires: --session ID" in send_help
        self.stdin_message = bool(help_text(binary, "session", "start"))
        self.pause = ("host", "pause") if help_text(binary, "host", "pause") else ("host", "stop")
        configure_help = help_text(binary, "session", "configure") if self.resource_first else send_help
        self.binding_name = "connection" if "--connection NAME" in (configure_help or "") else "provider"

    def stale_spellings(self):
        return {name: getattr(self, name) for name, newest in self.NEWEST.items() if getattr(self, name) != newest}

    def assert_newest(self):
        stale = self.stale_spellings()
        assert not stale, (
            f"tests/integration/previous_release_upgrade.py Dialect reads {self.binary} as an older release: {stale}. "
            "A CLI change altered help text Dialect sniffs; teach Dialect the new spelling, keep the old one for the "
            "pinned release, and update Dialect.NEWEST.")

    def host_status(self, binary, store, timeout):
        status = read_host_status(binary, store, timeout)
        status.check_returncode()
        if self.resource_first:
            return json.loads(status.stdout)["status"], status.stdout
        for state in ("ready", "unavailable"):
            if f"Host: {state}" in status.stdout:
                return state, status.stdout
        return None, status.stdout

    def configure(self, state, store, key, session, model):
        reply = fixture.command(*(("session", "configure") if self.resource_first else ("configure",)),
            "--store", store, "--record", state / f"{key}.json", "--key", key,
            *(("--session", session) if not self.short_ids else ()),
            "--workspace", fixture.ROOT, f"--{self.binding_name}", "codex", "--model", model,
            "--tools", "bash", "--permission-mode", "ask")
        assert reply["answer"]["status"] == "accepted", reply
        return reply["answer"]["session"] if self.short_ids else session

    def message(self, state, store, key, session, text):
        text_path = state / f"{key}.txt"
        text_path.write_text(text)
        destination = (("--store", store, self.send_flag, session) if self.short_ids else
            ("--to", json.dumps({"store": str(store), "session": session})) if self.address_send else
            ("--store", store, "--session", session))
        reply = fixture.command(*(("session", "send") if self.resource_first else ("message",)),
            *destination, "--record", state / f"{key}.json", "--key", key,
            *(("--text", text_path) if not self.stdin_message else ()),
            input=text if self.stdin_message else None)
        assert reply["answer"]["status"] == "accepted", reply

    def observe(self, store, key, timeout=15):
        return fixture.command(*(("request", "inspect") if self.resource_first else ("observe-command",)),
                               "--store", store, "--key", key, timeout=timeout)["observation"]

    def terminal(self, observation):
        return (observation.get("state") in fixture.TERMINAL_MESSAGE_STATES
                if "state" in observation else bool(observation.get("result")))

    def binding(self, observation):
        return observation["binding" if "state" in observation else "processing"]

    def read_result(self, store, key, timeout=15):
        command = ("request", "read-result") if self.resource_first else ("read-result",)
        completed = subprocess.run([str(fixture.RUI), *command, "--store", str(store), "--key", key],
                                   capture_output=True, timeout=timeout)
        assert completed.returncode == 0, (key, completed)
        return completed.stdout

    def inspect_session(self, store, session, timeout=15):
        return fixture.command(*(("session", "inspect") if self.resource_first else ("inspect-session",)),
                               "--store", store, "--session", session, timeout=timeout)

    def wait_for_result_release(self, store, key, session, deadline):
        def remaining():
            left = min(deadline, time.monotonic() + 15) - time.monotonic()
            assert left > 0, f"{key} exhausted its original deadline"
            return left
        observation = fixture.wait_for(
            lambda: (value if self.terminal(value := self.observe(store, key, remaining())) else None),
            f"{key} terminal result", deadline=deadline)
        answer = (self.read_result(store, key, remaining())
                  if observation["result"]["status"] == "completed" else None)
        assert time.monotonic() < deadline, f"{key} result read exceeded its original deadline"
        execution = wait_for_execution_release(
            lambda left: self.inspect_session(store, session, left)["execution"], deadline)
        return observation, answer, execution


def database_hashes(store):
    return {path.name: hashlib.sha256(path.read_bytes()).hexdigest()
            for path in store.glob("rui.sqlite3*")}


STORE_FILES = ("rui.sqlite3", "rui.sqlite3-wal", "rui.sqlite3-shm", "rui.backup")
MAX_DIAGNOSTIC_HASH_BYTES = 32 * 1024 * 1024


def summarize_store(store):
    files = dict.fromkeys(STORE_FILES)
    try:
        directory = os.open(store, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return dict.fromkeys(STORE_FILES, {"present": False})
    except OSError:
        return files
    try:
        for name in files:
            try:
                named = os.stat(name, dir_fd=directory, follow_symlinks=False)
                if not stat.S_ISREG(named.st_mode):
                    continue
                flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                with os.fdopen(os.open(name, flags, dir_fd=directory), "rb", buffering=0) as stream:
                    before = os.fstat(stream.fileno())
                    if not stat.S_ISREG(before.st_mode) or not os.path.samestat(named, before):
                        continue
                    files[name] = {"present": True, "size": before.st_size}
                    if before.st_size > MAX_DIAGNOSTIC_HASH_BYTES:
                        continue
                    digest = hashlib.sha256()
                    remaining = before.st_size
                    while remaining and (chunk := stream.read(min(1024 * 1024, remaining))):
                        digest.update(chunk)
                        remaining -= len(chunk)
                    after = os.stat(name, dir_fd=directory, follow_symlinks=False)
                    if (remaining == 0 and os.path.samestat(before, after)
                            and (before.st_size, before.st_mtime_ns, before.st_ctime_ns)
                            == (after.st_size, after.st_mtime_ns, after.st_ctime_ns)):
                        files[name]["sha256"] = digest.hexdigest()
            except FileNotFoundError:
                files[name] = {"present": False}
            except OSError:
                pass
    finally:
        os.close(directory)
    return files


def stop_detached(dialect, binary, store):
    deadline = time.monotonic() + 10

    def status():
        remaining = deadline - time.monotonic()
        assert remaining > 0, "Store ownership release unconfirmed"
        return dialect.host_status(binary, store, min(5, remaining))
    state, shown = wait_for(status, "a ready or released Host", deadline=deadline,
                            ready=lambda observed: observed[0] in ("ready", "unavailable"))
    if state == "ready":
        remaining = deadline - time.monotonic()
        assert remaining > 0, shown
        subprocess.run([binary, *dialect.pause, "--store", store], check=True, timeout=min(5, remaining))
        wait_for(status, "Store ownership release", deadline=deadline, ready=lambda observed: observed[0] == "unavailable")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--running-host", action="store_true",
                        help="previous is an unpacked release; leave its Host running during release/install.sh")
    parser.add_argument("--plain-start", action="store_true",
                        help="with --running-host, install without a restart and check that host start reuses a compatible Host or replaces an incompatible one")
    parser.add_argument("--candidate-release", type=pathlib.Path,
                        help="install this release executable instead of building the candidate")
    parser.add_argument("--previous-source-build", type=pathlib.Path,
                        help="use the prebuilt executable from the historical source checkout")
    parser.add_argument("previous", type=pathlib.Path)
    parser.add_argument("candidate", type=pathlib.Path)
    args = parser.parse_args()
    if args.plain_start and not args.running_host:
        parser.error("--plain-start requires --running-host")
    previous, candidate = args.previous.resolve(), args.candidate.resolve()
    if args.previous_source_build and (args.running_host or previous == candidate):
        parser.error("--previous-source-build requires a distinct historical source checkout")
    previous_format = candidate_format = preinstall_main_file_format = None
    scenario = ("plain-start" if args.plain_start else "running" if args.running_host else
                "current" if previous == candidate else "historical")
    phase = "prepare"
    os.environ.setdefault("ZIG_GLOBAL_CACHE_DIR", str(pathlib.Path.home() / ".cache/zig"))
    local_failures = os.environ.get("RUI_UPGRADE_FAILURES")
    directory = tempfile.mkdtemp(prefix="rui-upgrade-", dir=local_failures)
    root = pathlib.Path(directory)
    store = root / "store"
    host_released = True
    try:
        if not args.running_host:
            previous_format = supported_format(previous)
            candidate_minimum, candidate_format = supported_range(candidate)
            supported = candidate_minimum <= previous_format <= candidate_format
        root = canonical_fixture_root(directory)
        home, workspace, store = root / "home", root / "workspace", root / "store"
        home.mkdir()
        workspace.mkdir()
        os.environ["HOME"] = str(home)
        os.environ["RUI_CODEX_CREDENTIAL_FILE"] = str(root / "absent-credentials.json")
        fixture.ROOT = workspace
        if args.candidate_release:
            publisher = args.candidate_release.resolve()
        elif args.running_host:
            publisher = build_candidate_release(candidate, root)
        else:
            publisher = install(candidate).resolve()
        candidate_cli = Dialect(publisher)
        candidate_cli.assert_newest()
        same_format_reinstall = bool(args.candidate_release and not args.running_host and previous == candidate)
        source_artifact = publisher if same_format_reinstall else args.previous_source_build
        binary = install(previous, publisher, released=args.running_host, source_artifact=source_artifact)
        previous_artifact = binary.resolve()
        previous_hash = hashlib.sha256(previous_artifact.read_bytes()).digest()
        fixture.RUI = binary
        dialect = previous_cli = Dialect(binary, newest=previous == candidate)
        expected = "Saved before reinstall: café\nsecond line remains intact".encode()
        fresh = b"Fresh work after upgrade uses the retained endpoint."
        endpoint = fixture.SuccessEndpoint([
            fixture.sse_answer("upgrade-response", "upgrade-reasoning", "upgrade-message",
                               expected.decode())[0],
            fixture.sse_answer("fresh-response", "fresh-reasoning", "fresh-message", fresh.decode())[0],
        ])
        endpoint.start()
        seed = None
        attempted_restart = False
        detached_released = False

        def reap_seed():
            if seed is not None:
                stop_process(seed)

        def stop_installed_host():
            nonlocal detached_released
            if args.running_host:
                stop_detached(candidate_cli, publisher, store)
            elif attempted_restart:
                stop_detached(dialect, binary, store)
            else:
                stop_detached(previous_cli, previous_artifact, store)
            detached_released = True

        def confirm_release():
            nonlocal host_released
            host_released = detached_released and (seed is None or seed.poll() is not None)
            assert host_released, "Store ownership release unconfirmed"

        try:
            phase = "seed"
            host_released = False
            seed, ready = start_ready_process(
                dialect.host_arguments(store, f"http://127.0.0.1:{endpoint.server_port}/responses",
                                       restartable=args.running_host or previous != candidate),
                required_fields={"execution": "enabled"}, isolate_settings=False,
            )
            session = dialect.configure(root, store, "upgrade-configure", "upgrade/session", "gpt-6-sol")
            dialect.message(root, store, "upgrade-message", session, "Save this real work.")
            observation, answer, _ = dialect.wait_for_result_release(
                store, "upgrade-message", session, time.monotonic() + 15)
            assert observation["result"]["status"] == "completed" and answer == expected, observation
            original_binding = dialect.binding(observation)
            assert len(endpoint.requests) == 1, "seed work did not use the provider exactly once"
            configuration = {
                "workspace": str(workspace), "binding": "codex", "model": "gpt-6-sol",
                "tools": ["bash"], "permission_mode": "ask",
            }
            before = dialect.inspect_session(store, session)["session"]
            for field, value in configuration.items():
                assert before[dialect.binding_name if field == "binding" else field] == value, (field, value, before)
            phase = "install"
            if args.running_host:
                state, shown = dialect.host_status(previous_artifact, store, 5)
                assert state == "ready" and seed.poll() is None, shown
                previous_status = json.loads(shown)
                originals = {path: path.read_bytes() for path in (root / "upgrade-configure.json", root / "upgrade-message.json")}
                assert_peer_status(read_host_status(publisher, store), host_process.WIRE_VERSION, store, previous_status)
                print(f"Leaving previous release {release_version(previous_artifact)} running: {shown}", flush=True)
                binary, installer_output = install_candidate_release(
                    candidate, publisher, root, restart=not args.plain_start)
            else:
                subprocess.run([binary, *dialect.pause, "--store", store], check=True, timeout=10)
                exit_code = seed.wait(timeout=10)
                assert exit_code == 0 or not dialect.newest, exit_code
                stop_detached(dialect, binary, store)
                stop_process(seed)
                seed = None
                with contextlib.closing(sqlite3.connect((store / "rui.sqlite3").as_uri() + "?mode=ro&immutable=1", uri=True)) as database:
                    preinstall_main_file_format = database.execute("PRAGMA user_version").fetchone()[0]
                    assert preinstall_main_file_format == previous_format
                before_hashes = database_hashes(store)
                assert "rui.sqlite3" in before_hashes
                print("Previous build saved the exact answer and released the Store", flush=True)

                if args.candidate_release:
                    if same_format_reinstall:
                        binary = install(candidate, publisher, source_artifact=source_artifact)
                    else:
                        binary, _ = install_candidate_release(candidate, publisher, root, restart=False)
                    assert hashlib.sha256(binary.read_bytes()).digest() == hashlib.sha256(publisher.read_bytes()).digest(), \
                        "installed candidate differs from the release executable"
                else:
                    binary = install(candidate)
            assert binary.resolve() != previous_artifact, "installation did not publish a new build"
            assert hashlib.sha256(previous_artifact.read_bytes()).digest() == previous_hash, "old build changed"
            fixture.RUI = binary
            dialect = candidate_cli = Dialect(binary, newest=True)
            phase = "startup"
            reuse = args.plain_start and previous_status["version"] == host_process.WIRE_VERSION
            if reuse:
                started = subprocess.run([binary, "host", "start", "--store", store],
                                         capture_output=True, text=True, timeout=20)
                assert_peer_status(started, host_process.WIRE_VERSION, store, previous_status)
            elif args.plain_start:
                plain_start(binary, store, seed, root)
                def candidate_ready():
                    try:
                        return dialect.host_status(binary, store, 5)[0] == "ready"
                    except subprocess.SubprocessError:
                        return False
                wait_for(candidate_ready,
                         "candidate Host to serve the Store after the plain start", timeout=30, interval=0.1)
            if args.running_host:
                current = assert_running_upgrade(dialect, binary, store, seed, previous_status,
                                                 release_version(publisher), None if args.plain_start else installer_output,
                                                 reused=previous_artifact if reuse else None)
                assert current["version"] == host_process.WIRE_VERSION, current
                previous_socket = pathlib.Path(ready["socket"])
                if previous_socket.resolve() == host_process.store_endpoint(store).resolve():
                    assert_peer_status(read_host_status(previous_artifact, store), previous_status["version"], store, current)
                else:
                    assert not os.path.lexists(previous_socket), previous_socket
                    state, shown = previous_cli.host_status(previous_artifact, store, 5)
                    assert state == "owned_unavailable", shown
                if previous_status["version"] != current["version"]:
                    assert_mutation_refused(dialect, store, session, previous_status["version"])
                    for path, original in originals.items():
                        assert_recovery_refused(binary, store, path, original, previous_status["version"])
                commands = ()
            else:
                commands = ((("host", "start"),) if supported
                            else (("host", "start"), candidate_cli.serve()))
            for command in commands:
                attempted_restart = True
                started_at = time.monotonic()
                original_limits = resource.getrlimit(resource.RLIMIT_NOFILE)
                try:
                    resource.setrlimit(resource.RLIMIT_NOFILE, (256, original_limits[1]))
                    restarted = subprocess.run([binary, *command, "--store", store],
                                               capture_output=True, text=True, timeout=16)
                finally:
                    resource.setrlimit(resource.RLIMIT_NOFILE, original_limits)
                elapsed = time.monotonic() - started_at
                print(restarted.stdout + restarted.stderr, flush=True)
                if supported:
                    assert restarted.returncode == 0, "supported upgrade must start without a fresh Store"
                    state, shown = dialect.host_status(binary, store, 5)
                    assert state == "ready", shown
                    assert int(json.loads(shown)["active_capacity"]) >= 1, shown
                    print(shown, flush=True)
                    if previous_format != candidate_format:
                        backup = store / "rui.backup"
                        assert backup.exists(), "startup migration omitted its pre-migration backup"
                        with contextlib.closing(sqlite3.connect(backup.as_uri() + "?mode=ro&immutable=1", uri=True)) as database:
                            assert database.execute("PRAGMA user_version").fetchone()[0] == previous_format
                        with contextlib.closing(sqlite3.connect((store / "rui.sqlite3").as_uri() + "?mode=ro", uri=True)) as database:
                            assert database.execute("PRAGMA user_version").fetchone()[0] == candidate_format
                else:
                    assert restarted.returncode != 0 and elapsed < 5, (elapsed, restarted)
                    for text in (str(store), f"found schema {previous_format}",
                                 f"supports schema {candidate_format}", "compatible Rui build",
                                 "original path", "back up", "fresh Store", "No migration was performed",
                                 "https://github.com/DivyanshGolyan/rui#start-fresh-after-a-store-format-change"):
                        assert text in restarted.stderr, (text, restarted.stderr)
                    assert "HostReadinessUnconfirmed" not in restarted.stderr
                    assert database_hashes(store) == before_hashes, "refusal changed SQLite data or file membership"
                    stop_detached(dialect, binary, store)
                    attempted_restart = False
                    print(f"Breaking format {previous_format}→{candidate_format} {' '.join(command)} refused in {elapsed:.3f}s; SQLite hashes unchanged", flush=True)
            phase = "verify"
            if not args.running_host and not supported:
                fixture.RUI = previous_artifact
                dialect = previous_cli
                seed, _ = start_ready_process(
                    dialect.host_arguments(store, f"http://127.0.0.1:{endpoint.server_port}/responses"),
                    required_fields={"execution": "enabled"}, isolate_settings=False,
                )
            recovered = dialect.observe(store, "upgrade-message")
            assert recovered["result"]["status"] == "completed", recovered
            assert dialect.binding(recovered) == original_binding, "upgrade replayed completed work"
            assert dialect.read_result(store, "upgrade-message") == expected, "saved answer changed"
            after = dialect.inspect_session(store, session)["session"]
            for field, value in configuration.items():
                assert after[dialect.binding_name if field == "binding" else field] == value, (field, value, after)
            assert len(endpoint.requests) == 1, "upgrade replayed completed work"
            if args.running_host:
                creation = dialect.observe(store, "upgrade-configure")
                assert creation["status"] == "accepted" and creation["target"] == session, creation
                dialect.message(root, store, "fresh-upgrade-message", session, "Check the retained endpoint.")
                observed, answer, _ = dialect.wait_for_result_release(
                    store, "fresh-upgrade-message", session, time.monotonic() + 15)
                assert observed["result"]["status"] == "completed" and answer == fresh, observed
                assert len(endpoint.requests) == 2, "new work did not use the retained provider exactly once"
                report = fixture.command("session", "inspect", "--store", store, "--session", session, "--profile", "full")
                assert_tool_history(report, before["tools"], after["tools"])
                assert dialect.read_result(store, "upgrade-message") == expected, "new work changed the saved answer"
                for path, original in originals.items():
                    assert path.read_bytes() == original, path
                print("Running-release semantics passed: providers, active capacity, Bash, pause and fresh work at the retained endpoint", flush=True)
        finally:
            stop_first = not args.running_host and attempted_restart
            host_disposals = ((stop_installed_host, reap_seed) if stop_first
                              else (reap_seed, stop_installed_host))
            dispose_all(
                *host_disposals,
                confirm_release,
                endpoint.retire,
            )
        if args.running_host or supported:
            with contextlib.closing(sqlite3.connect((store / "rui.sqlite3").as_uri() + "?mode=ro", uri=True)) as database:
                columns = {row[1] for row in database.execute("PRAGMA table_info(session_model_choice)")}
                indexes = {row[1] for row in database.execute("PRAGMA index_list(session_model_choice)")}
                assert {"session_ref", "model", "provider", "created_at", "updated_at"} <= columns, columns
                assert not {"session_model_choice_created_at", "session_model_choice_updated_at"} & indexes, indexes
    except BaseException:
        host_process.preserve_failure_metadata(root / host_process.UPGRADE_SUMMARY_NAME, lambda: {
            "scenario": scenario, "phase": phase, "previous_format": previous_format,
            "candidate_format": candidate_format, "preinstall_main_file_format": preinstall_main_file_format,
            "release_confirmed": host_released,
            "files": summarize_store(store) if host_released else dict.fromkeys(STORE_FILES),
        })
        host_process.retain_failure_state("previous release upgrade failure state", root)
        if host_released and not local_failures and (args.running_host or os.environ.get("RUI_FAILURE_ARTIFACTS")):
            dispose_all(lambda: shutil.rmtree(directory))
        raise
    else:
        shutil.rmtree(directory)
        print(("Running-release plain start passed: installed CLI reused the compatible Host and instance; "
               if reuse else
               "Running-release plain start passed: candidate host start survived its old Host's process group; candidate Host version/new instance; "
               if args.running_host and args.plain_start else
               "Running-release install passed: installer exited 0 and named the restart; candidate Host version/new instance; "
               if args.running_host else
               "Compatibility passed: supported startup readiness/migration backup or unsupported-format refusal; ") +
              "exact saved work/configuration and no replay", flush=True)


if __name__ == "__main__":
    host_process.enter()
    main()
