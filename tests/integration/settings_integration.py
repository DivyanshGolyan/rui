#!/usr/bin/env python3

import json
import itertools

import codex_fixture
import pathlib
import os
import selectors
import shlex
import socket
import subprocess
import sys
import tempfile
import time

import host_process
from mcp_sdk import prepare as mcp_sdk_prepare
import model_fixture as model
import os_semantics
from command_key_cases import command_key_cases
from terminal_process import open_pty, close_pty, write_all
from stdin_lifetime_cases import run as stdin_lifetime_cases
from preset_creation_cases import preset_creation
from empty_creation_cases import empty_creation
from preferences_bridge_cases import preferences_bridge
from settings_fixture import WIRE, frame, host_info, mcp_server, offered_tool_names, output, post, refusal, wait_for_host


RUI = pathlib.Path(sys.argv[1]).resolve()
def launch(raw):
    process = subprocess.Popen([RUI, "host", "serve", "--settings", "-"], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    process.stdin.write(raw)
    process.stdin.flush()
    return process


def host_stop(path, store, instance):
    return post(path, "control/host-stop", {"version": WIRE, "kind": "host_stop", "store": store},
                b"X-Rui-Host-Instance: " + instance.encode() + b"\r\n")


def mcp_entry(name, server):
    return name, {"url": f"http://127.0.0.1:{server.server_port}/mcp", "bearerToken": {"value": "t"}, "callTimeoutMs": 1000}


def sdk_tool_set(root, good, ci):
    if not mcp_sdk_prepare.available(ci):
        return
    fixture = mcp_sdk_prepare.FIXTURE
    with tempfile.TemporaryFile() as errors:
        server = subprocess.Popen(["node", str(fixture / "server.mjs"), "sdk-test-token"],
                                  stdout=subprocess.PIPE, stderr=errors)
        host = None
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                host_process.wait_for(lambda: bool(selector.select(timeout=0)),
                                      "the real MCP SDK server port", timeout=20)
            port = server.stdout.readline().decode().strip()
            assert port.isdecimal(), port
            entry = ("drift-sdk", {"url": f"http://127.0.0.1:{port}/mcp",
                     "bearerToken": {"value": "sdk-test-token"}, "callTimeoutMs": 1000})
            runtime = root / "sdk"
            runtime.mkdir(mode=0o700)
            base = dict(good, interface=dict(good["interface"], dir=str(runtime)), store={"sqlite": {"dir": str(root / "sdk-store")}})
            host = launch(frame(dict(base, tools={"mcp": dict([entry])})))
            wait_for_host(runtime / "rui.sock", base["store"]["sqlite"]["dir"], host)
            host_process.close_stdin(host)
            assert host.wait(timeout=30) == 0, output(host)
            for name in ("echo", "fail", "slow", "progress"):
                collision = mcp_server([name])
                try:
                    host = launch(frame(dict(base, tools={"mcp": dict([entry, mcp_entry("collision", collision)])})))
                    wait_for_host(runtime / "rui.sock", base["store"]["sqlite"]["dir"], host)
                    host_process.close_stdin(host)
                    assert host.wait(timeout=30) == 0, (name, output(host))
                    names = offered_tool_names(base["store"]["sqlite"]["dir"])
                    assert f"collision__{name}" in names and name not in names, (name, sorted(names))
                finally:
                    if host.poll() is None:
                        host.kill()
                        host.wait(timeout=10)
                    collision.shutdown()
                    collision.server_close()
            print("real MCP SDK: Host tool set contains drift-sdk echo, fail, slow, progress")
        finally:
            if host is not None and host.poll() is None:
                host.kill()
                host.wait(timeout=10)
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait(timeout=10)
            errors.seek(0)
            diagnostic = errors.read().decode()
            if diagnostic:
                print(diagnostic, file=sys.stderr)


def source_modes(root, good):
    store = good["store"]["sqlite"]["dir"]
    settings_file = root / "settings.json"

    def file_host(document, *flags):
        settings_file.write_text(json.dumps(document))
        settings_file.chmod(0o600)
        return subprocess.Popen([RUI, "host", "serve", "--settings", str(settings_file), *flags],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    private = dict(good, providers={})
    for process in (file_host(private),
                    subprocess.Popen([RUI, "host", "serve", "--store", store],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)):
        assert refusal(process, expected_exit=6)["code"] == "store_locked"

    secret = "sk-file-origin-must-not-appear"
    invalid = dict(private, providers={"openai": {"key": {"value": secret}}})
    refused = refusal(file_host(invalid), forbidden=(secret,), expected_exit=2)
    assert refused["code"] == "settings_invalid", refused
    assert "providers.openai.key" in refused["message"], refused

    for source in ("pipe", "file"):
        runtime = root / (source + "-lifetime")
        runtime.mkdir(mode=0o700)
        target = str(root / (source + "-store"))
        document = {"store": {"sqlite": {"dir": target}}, "providers": {},
                    "interface": {"dir": str(runtime)}}
        if source == "file":
            document["interface"]["lifetime"] = "stdin"
            process = file_host(document, "--test-call-ceiling", "3")
        else:
            process = launch(frame(document))
            host_process.close_stdin(process)
        path = runtime / "rui.sock"
        wait_for_host(path, target, process)
        info = host_info(path, target)
        assert (info["active_capacity"] == "3") if source == "file" else (int(info["active_capacity"]) >= 1), info
        if source == "file":
            host_process.close_stdin(process)
        else:
            host_stop(path, target, info["instance"])
        assert process.wait(timeout=30) == 0, output(process)
        assert not path.exists()


NO_KEY = "\nrui: no OpenAI API key; save one with `rui auth login openai`, then start the Host again.\n"
PROXY = "https_proxy/HTTPS_PROXY names a scheme other than http://; Rui tunnels only through an http:// proxy"


def flag_start_failures(root):
    home = root / "flag-home"
    home.mkdir(mode=0o700)
    key = root / "flag-key"
    key.write_text("sk-flag-start\n")
    key.chmod(0o644)
    bad_key = root / "flag-bad-key"
    bad_key.write_text("not a key \x01\n")
    bad_key.chmod(0o600)
    endpoint = "http://127.0.0.1:9/responses"
    absent = {"RUI_OPENAI_KEY_FILE": str(root / "absent")}
    openai = ["--set", 'providers={"openai":{}}']
    fixture_openai = ["--set", f"providers.openai.endpoint={endpoint}"]
    unchanged = [
        (fixture_openai, {}, 6, "sign_in_required", NO_KEY),
        (fixture_openai, absent, 6, "sign_in_required", NO_KEY),
        (fixture_openai, {"RUI_OPENAI_KEY_FILE": str(key)}, 1, "internal_unexpected", ""),
        (fixture_openai, {"RUI_OPENAI_KEY_FILE": str(bad_key)}, 1, "internal_unexpected", ""),
        (openai, {}, 6, "sign_in_required", NO_KEY),
        (openai, {"HOME": None}, 6, "home_unavailable", ""),
        (["--set", 'providers={"codex":{}}'], {"HOME": None}, 6, "home_unavailable", ""),
        (["--set", 'providers={"chatgpt":{}}'], {"HOME": None}, 6, "home_unavailable", ""),
    ]
    removed = [
        ["--active-capacity", "2"],
        ["--connection", "codex"],
        ["--connection", "bogus"],
        ["--connection", "codex", "--connection", "codex"],
        ["--provider-endpoint", endpoint],
        ["--provider-ca-file", "/ca.pem"],
        ["--bash-path", "/bin/bash"],
        ["--bash-timeout-ms", "0"],
    ]
    for flags in removed:
        unchanged.append((flags, {}, 2, "option_unknown", ""))
    leaf = [
        (["--set", "providers.codex.endpoint=ftp://127.0.0.1/responses"], {}, "providers.codex.endpoint: must be a valid HTTPS or loopback HTTP endpoint"),
        (["--set", "tools.bash.path="], {}, "tools.bash.path: must be an absolute path"),
        (["--set", 'providers={"bogus":{}}'], {}, "providers.bogus: unknown provider"),
        (["--set", "tools.bash.timeoutMs=0"], {}, "tools.bash.timeoutMs: integer is outside its bounds"),
    ]

    def start(index, flags, changes):
        environment = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(home), "TMPDIR": os.environ.get("TMPDIR", "/tmp")}
        for name, value in changes.items():
            if value is None:
                environment.pop(name, None)
            else:
                environment[name] = value
        return subprocess.run([RUI, "host", "serve", "--store", str(root / f"flag-store-{index}"), *flags], env=environment,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=30)

    for index, (flags, changes, status, code, diagnostic) in enumerate(unchanged):
        done = start(index, flags, changes)
        stderr = done.stderr.decode(errors="replace")
        assert done.returncode == status and done.stdout == b"", (flags, changes, done)
        assert stderr.startswith(diagnostic), (flags, changes, stderr)
        caller = stderr[len(diagnostic):]
        if code is None:
            assert caller == "", (flags, stderr)
        else:
            assert caller.startswith("rui host serve: ") and caller.endswith(f" [{code}]\n") and caller.count("\n") == 1, (flags, stderr)
    proxied = start(len(unchanged) + len(leaf), ["--set", f"providers.openai.endpoint={endpoint}", "--set", "providers.openai.unauthenticated=true"],
                    {"HTTPS_PROXY": "https://proxy.example:1"})
    assert proxied.returncode == 6, proxied
    assert proxied.stderr.decode() == f"rui: the Host did not start: {PROXY} [proxy_unusable]\n", proxied
    assert json.loads(proxied.stdout) == {"rui_start_error": {"code": "proxy_unusable", "message": PROXY}}, proxied
    for index, (flags, changes, message) in enumerate(leaf, len(unchanged)):
        done = start(index, flags, changes)
        assert done.returncode == 2, (flags, done)
        assert done.stderr.decode() == f"rui: the Host did not start: {message} [settings_invalid]\n", (flags, done)
        assert json.loads(done.stdout) == {"rui_start_error": {"code": "settings_invalid", "message": message}}, (flags, done)


def missing_key_refusal(result, *, leaf, door, store, receipts, key_file):
    message = f"providers.openai.key: file {key_file} does not exist"
    invalid = f"rui: the Host did not start: {message} [settings_invalid]\n"
    if leaf:
        expected_out = json.dumps({"rui_start_error": {"code": "settings_invalid", "message": message}}, separators=(",", ":")) + "\n"
        expected_err = f"rui: these settings would not start a Host: {message} [settings_invalid]\n" if door == "check" else invalid
        assert (result.returncode, result.stdout, result.stderr) == (2 if door == "check" else 1, expected_out, expected_err), result
    else:
        assert result.returncode == (6 if door == "check" else 1) and not result.stdout, result
        assert NO_KEY in result.stderr and "[sign_in_required]\n" in result.stderr, result
        if door == "start":
            assert result.stderr.endswith("[internal_unexpected]\n"), result
        else:
            assert result.stderr.endswith("[sign_in_required]\n"), result
        receipt = result.stderr.replace(str(store), "<store>")
        assert receipt == receipts.setdefault(door, receipt), result


def credential_location_matrix():
    with tempfile.TemporaryDirectory(prefix="cl-") as temporary:
        root = pathlib.Path(temporary).resolve()
        receipts = {}
        for kind, leaf, variable, present in itertools.product(("openai", "codex"), (False, True), (False, True), (False, True)):
            case = root / f"{kind}-{int(leaf)}{int(variable)}{int(present)}"
            case.mkdir(mode=0o700)
            home = case / "home"
            config = home / ".config" / "rui"
            config.mkdir(mode=0o700, parents=True)
            default = config / ("openai.key" if kind == "openai" else "codex.json")
            named = case / "named"
            explicit = case / "explicit"
            chosen = explicit if leaf else named if variable else default
            client = named if variable else default
            if present:
                if kind == "openai":
                    chosen.write_text("sk-credential-matrix\n")
                    chosen.chmod(0o600)
                else:
                    codex_fixture.credentials(chosen)
            env = {**os.environ, "HOME": str(home)}
            for name in ("RUI_OPENAI_KEY_FILE", "RUI_CODEX_CREDENTIAL_FILE", "RUI_CHATGPT_CREDENTIAL_FILE"):
                env.pop(name, None)
            if variable:
                env["RUI_OPENAI_KEY_FILE" if kind == "openai" else "RUI_CODEX_CREDENTIAL_FILE"] = str(named)
            status = subprocess.run([RUI, "auth", "status"], env=env, capture_output=True, text=True, timeout=30)
            assert status.returncode == 0, (case, status)
            expected_client = present and client == chosen
            if kind == "openai":
                line = "OpenAI API key: saved locally (remote acceptance not checked)." if expected_client else "OpenAI API key: missing."
            else:
                line = "ChatGPT (device code): signed in" if expected_client else "ChatGPT: not signed in;"
            assert line in status.stdout, (case, line, status.stdout, status.stderr)
            store = case / "store"
            with host_process.short_interface_directory() as runtime:
                placement = subprocess.run([RUI, "host", "set", "--store", str(store), "interface.dir", str(runtime)], env=env, capture_output=True, text=True, timeout=30)
                assert placement.returncode == 0, (case, placement)
                flags = ["--store", str(store), "--set", f'providers={{"{kind}":{{}}}}']
                if leaf:
                    setting = "providers.openai.key=file:" if kind == "openai" else "providers.codex.credentialFile="
                    flags += ["--set", setting + str(explicit)]
                check = subprocess.run([RUI, "host", "settings", "--check", *flags], env=env, capture_output=True, text=True, timeout=30)
                should_start = kind == "codex" or present
                if should_start:
                    assert check.returncode == 0, (case, check)
                else:
                    missing_key_refusal(check, leaf=leaf, door="check", store=store, receipts=receipts, key_file=explicit)
                started = subprocess.run([RUI, "host", "start", *flags], env=env, capture_output=True, text=True, timeout=30)
                try:
                    if should_start:
                        assert started.returncode == 0, (case, started)
                        info = host_info(runtime / "rui.sock", str(store))
                        assert kind in host_process.capability_routes(info["capabilities"]), (case, info)
                        host_stop(runtime / "rui.sock", str(store), info["instance"])
                    else:
                        missing_key_refusal(started, leaf=leaf, door="start", store=store, receipts=receipts, key_file=explicit)
                finally:
                    if (runtime / "rui.sock").exists():
                        from host_launch_fixture import forced_crash_cleanup
                        forced_crash_cleanup(store)
        print("credential location process matrix: client status, settings check and Host start")


def signin_dispatch_matrix():
    class Capture(model.SuccessHandler):
        def do_POST(self):
            self.server.auth.append(self.headers.get("Authorization"))
            super().do_POST()

    reply = model.sse_answer("matrix-response", "matrix-reasoning", "matrix-message", "matrix answer")[0]
    endpoint = model.SuccessEndpoint([reply] * 8)
    endpoint.RequestHandlerClass = Capture
    endpoint.auth = []
    endpoint.start()
    try:
        with tempfile.TemporaryDirectory(prefix="rui-signin-dispatch-") as temporary:
            root = pathlib.Path(temporary).resolve()
            for leaf, variable, present in itertools.product((False, True), repeat=3):
                case = root / f"{int(leaf)}{int(variable)}{int(present)}"
                case.mkdir(mode=0o700)
                home = case / "home"
                config = home / ".config" / "rui"
                config.mkdir(mode=0o700, parents=True)
                default, named, explicit = config / "codex.json", case / "named", case / "explicit"
                chosen = explicit if leaf else named if variable else default
                for other in {default, named, explicit} - {chosen}:
                    codex_fixture.credentials(other, state="refresh_pending" if present else "ready")
                if present:
                    codex_fixture.credentials(chosen)
                env = {**os.environ, "HOME": str(home)}
                env.pop("RUI_CODEX_CREDENTIAL_FILE", None)
                if variable:
                    env["RUI_CODEX_CREDENTIAL_FILE"] = str(named)
                store = case / "store"
                args = [RUI, "host", "serve", "--store", store, "--set", 'providers={"codex":{}}',
                        "--set", f"providers.codex.endpoint=http://127.0.0.1:{endpoint.server_port}/responses"]
                if leaf:
                    args += ["--set", f"providers.codex.credentialFile={explicit}"]
                host = None
                count = len(endpoint.requests)
                try:
                    host, _ = host_process.start_ready_process(args, env=env, isolate_settings=False)
                    session = model.configure(case, store, "configure", None, "gpt-6-sol")
                    model.message(case, store, "dispatch", session, "Credential location witness")
                    observed = model.wait_for(lambda: model.observe(store, "dispatch").get("result"), "credential dispatch result")
                    if present:
                        assert observed["status"] == "completed", (case, observed)
                        assert model.read_result(store, "dispatch") == b"matrix answer", case
                        assert len(endpoint.requests) == count + 1, case
                        assert endpoint.auth[-1] == "Bearer " + codex_fixture.ACCESS, (case, endpoint.auth)
                    else:
                        assert observed["code"] == "provider_authentication_backend_failed", (case, observed)
                        assert len(endpoint.requests) == count, case
                finally:
                    if host is not None:
                        model.stop_host(host)
        print("sign-in dispatch matrix: selected file is read at dispatch")
    finally:
        endpoint.retire()


def token_endpoint_refusals(root):
    for door in ("serve", "start", "check"):
        directory = root / ("bad-token-" + door)
        command = [RUI, "host", "settings", "--check"] if door == "check" else [RUI, "host", door]
        command += ["--store", str(directory), "--set", "providers.chatgpt.endpoint=http://127.0.0.1:9/responses",
                    "--set", "providers.chatgpt.credentialFile=/tmp/fixture-signin.json",
                    "--set", "providers.chatgpt.tokenEndpoint=https://other.example/token"]
        result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
        assert result.returncode != 0, (door, result)
        assert "providers.chatgpt.tokenEndpoint" in result.stdout + result.stderr, (door, result)
        assert not (directory / "rui.sock").exists(), (door, result)


def edit_settings(root):
    store = root / "edit $store"
    saved = store / "host.json"
    editor = root / "test editor.py"
    editor.write_text('''import os, pathlib, signal, subprocess, sys
option, rui, action, name = sys.argv[1:]
path = pathlib.Path(name)
assert option == "--wait" and path.name != "host.json"
assert path.stat().st_mode & 0o777 == 0o600
assert path.parent.stat().st_mode & 0o777 == 0o700
saved = path.with_name("host.json")
if action == "fix" and path.read_bytes() == b'{\\n"execution": !}':
    path.write_bytes(b"{ }\\n")
else:
    assert path.read_bytes() == (saved.read_bytes() if saved.exists() else b"{}")
    if action == "valid":
        path.write_bytes(b'{ "execution": { "backgroundAfterMs": 8000 } }\\r\\n')
    elif action == "fix":
        path.write_bytes(b'{\\n"execution": !}')
    elif action == "secret":
        path.write_text('{"providers":{"openai":{"key":{"value":"never-echo-me"}}}}')
    elif action == "race":
        subprocess.run([rui, "host", "set", "--store", path.parent, "execution.backgroundAfterMs", "9000"], check=True, timeout=10)
        path.write_bytes(b"{   }")
    elif action in ("fail", "killed"):
        path.write_bytes(b"{}")
        if action == "killed":
            os.kill(os.getpid(), signal.SIGKILL)
        sys.exit(9)
    else:
        assert action == "unchanged"
''')

    def run(action, answer=None, success=True):
        visual = shlex.join([sys.executable, str(editor), "--wait", str(RUI), action])
        env = dict(os.environ, VISUAL=visual if action != "missing" else "/no/such/editor", EDITOR="false")
        command = [RUI, "host", "settings", "--edit", "--store", store]
        if answer is None:
            reply = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, env=env, timeout=15)
        else:
            master, slave = open_pty()
            errors = root / "edit-errors"
            try:
                with errors.open("wb") as stream:
                    child = subprocess.Popen(command, stdin=slave, stdout=subprocess.PIPE, stderr=stream, env=env)
                    try:
                        host_process.wait_for(lambda: b"Edit again? [Y/n]" in errors.read_bytes(), "settings retry prompt")
                        write_all(master, answer)
                        stdout, _ = child.communicate(timeout=15)
                    finally:
                        if child.poll() is None:
                            child.kill()
                            child.wait(timeout=10)
                reply = subprocess.CompletedProcess(command, child.returncode, stdout, errors.read_bytes())
            finally:
                close_pty(master, slave)
        assert (reply.returncode == 0) == success, reply
        assert reply.stderr.count(b"Edit again? [Y/n]") == int(answer is not None), reply
        assert b"never-echo-me" not in reply.stdout + reply.stderr, reply
        drafts = [file for file in store.iterdir() if file.name not in ("host.json", ".host.json.lock")]
        if success or action == "missing":
            assert not drafts, drafts
        else:
            draft, = drafts
            assert os.fsencode(draft) in reply.stderr and draft.stat().st_mode & 0o777 == 0o600, reply
            if action == "secret":
                assert b"never-echo-me" in draft.read_bytes()
            else:
                assert draft.read_bytes() == (b"{   }" if action == "race" else b"{}")
            draft.unlink()
        return reply

    assert b"unchanged" in run("unchanged").stdout and not saved.exists()
    assert b"Settings saved." in run("valid").stdout
    assert saved.read_bytes() == b'{ "execution": { "backgroundAfterMs": 8000 } }\r\n'
    assert saved.stat().st_mode & 0o777 == 0o600
    before = saved.stat()
    assert b"unchanged" in run("unchanged").stdout
    receipts = []
    for answer in (b"n\n", b"\x04", None):
        reply = run("secret", answer, success=False)
        assert reply.returncode == 2, reply
        assert reply.stderr.count(b"rui: the setting was not saved") == 1, reply
        assert reply.stdout.count(b"\n") == 1 and reply.stdout.endswith(b"\n"), reply
        failure = json.loads(reply.stdout)["rui_start_error"]
        assert failure["code"] == "settings_invalid" and "providers.openai.key" in failure["message"], reply
        receipts.append(reply.stdout)
    assert len(set(receipts)) == 1, receipts
    assert saved.stat() == before
    retry = run("fix", b"\n")
    assert b"execution" in retry.stderr and b"line 2" in retry.stderr, retry
    assert b"Settings saved." in retry.stdout and b"rui_start_error" not in retry.stdout, retry
    assert saved.read_bytes() == b"{ }\n"
    assert b"changed while editing" in run("race", success=False).stderr
    concurrent = saved.read_bytes()
    assert json.loads(concurrent)["execution"]["backgroundAfterMs"] == 9000
    for action in ("fail", "killed", "missing"):
        assert b"not saved" in run(action, success=False).stderr
        assert saved.read_bytes() == concurrent


def main(ci):
    root = host_process.canonical_fixture_root(tempfile.mkdtemp(prefix="rui-launch-"))
    edit_settings(root)
    store = root / "store"
    runtime = root / "run"
    runtime.mkdir(mode=0o700)
    good = {"store": {"sqlite": {"dir": str(store)}},
            "interface": {"dir": str(runtime), "lifetime": "stdin"},
            "providers": {"openai": {"endpoint": "https://api.openai.com/v1/responses", "key": {"value": "sk-launch-test"}}}}

    host = launch(frame(good))
    sock = runtime / "rui.sock"
    wait_for_host(sock, store, host)
    info = host_info(sock, str(store))
    assert int(info["active_capacity"]) >= 1, info
    assert host_process.capability_routes(info["capabilities"])["openai"] == "key_file", info
    for name, data in (os_semantics.launch_records(host.pid) or {}).items():
        assert b"sk-launch-test" not in data, name

    source_modes(root, good)
    flag_start_failures(root)
    token_endpoint_refusals(root)
    credential_location_matrix()
    command_key_cases(RUI)
    stdin_lifetime_cases(RUI)
    signin_dispatch_matrix()

    other = root / "other"
    other.mkdir(mode=0o700)
    second = launch(frame(dict(good, interface=dict(good["interface"], dir=str(other)))))
    assert refusal(second, expected_exit=6)["code"] == "store_locked"

    shared = launch(frame(dict(good, store={"sqlite": {"dir": str(root / "store2")}})))
    refused = refusal(shared)
    assert refused["code"] == "runtime_dir_unusable", refused
    assert info == host_info(sock, str(store))

    open_dir = root / "open"
    open_dir.mkdir()
    open_dir.chmod(0o777)
    insecure = launch(frame(dict(good, store={"sqlite": {"dir": str(root / "store3")}}, interface=dict(good["interface"], dir=str(open_dir)))))
    refused = refusal(insecure)
    assert refused["code"] == "runtime_dir_unusable", refused
    assert not (open_dir / "rui.sock").exists()

    not_a_dir = root / "file"
    not_a_dir.write_text("x")
    refused = refusal(launch(frame(dict(good, store={"sqlite": {"dir": str(root / "store4")}}, interface=dict(good["interface"], dir=str(not_a_dir))))))
    assert refused["code"] == "runtime_dir_unusable", refused

    started = time.monotonic()
    host_process.close_stdin(host)
    assert host.wait(timeout=30) == 0, output(host)
    elapsed = time.monotonic() - started
    assert elapsed < 10, elapsed
    assert not sock.exists()

    host = launch(frame(good))
    wait_for_host(sock, store, host)
    host_stop(sock, str(store), host_info(sock, str(store))["instance"])
    assert host.wait(timeout=30) == 0, output(host)
    assert not sock.exists()

    host = launch(frame(dict(good, execution=dict(good.get("execution", {}), paused=True))))
    wait_for_host(sock, store, host)
    info = host_info(sock, str(store))
    assert info["paused"] is True, info
    lifted = post(sock, "control/host-pause", {"version": WIRE, "kind": "host_pause", "store": str(store), "paused": False},
                  b"X-Rui-Host-Instance: " + info["instance"].encode() + b"\r\n")
    assert lifted["paused"] is False, lifted
    assert host_info(sock, str(store))["paused"] is False
    host_process.close_stdin(host)
    assert host.wait(timeout=30) == 0, output(host)

    preset = {"model": "gpt-6.1-sol", "effort": "low", "compactAt": 100000,
              "tools": [], "permissionMode": "ask", "label": "Review"}
    host = launch(frame(dict(good, presets={"review": preset})))
    wait_for_host(sock, store, host)
    create = {"version": WIRE, "kind": "configure", "store": str(store), "key": "preset:create",
              "session": "", "preset": "review", "configuration": {"label": None, "workspace": str(root)}}
    created = post(sock, "configure", create)
    assert created["answer"]["status"] == "accepted", created
    session = created["answer"]["session"]
    replayed = post(sock, "configure", create)
    assert replayed["answer"]["replayed"] is True and replayed["answer"]["session"] == session, replayed
    saved = post(sock, "inspect-session", {"version": WIRE, "kind": "inspect_session", "store": str(store), "session": session})["session"]
    assert saved["model"] == preset["model"] and saved["tools"] == [] and saved["label"] is None, saved
    assert saved["workspace"] == str(root), saved
    assert saved["compaction_trigger_override"] == "100000", saved
    assert saved["reasoning_effort"] == "low" and saved["reasoning_effort_override"] == "low", saved
    unknown = post(sock, "configure", dict(create, key="preset:unknown", preset="missing"))
    assert unknown["answer"]["code"] == "unknown_preset", unknown
    update = post(sock, "configure", dict(create, key="preset:update", session=session))
    assert update["answer"]["code"] == "preset_on_update", update
    host_process.close_stdin(host)
    assert host.wait(timeout=30) == 0, output(host)

    preset_creation(RUI, root / "cli-presets", good["store"], os.environ)
    empty_creation(RUI, root / "empty-creation", good["store"], os.environ)

    for sparse in ({name: value for name, value in preset.items() if name != "effort"}, dict(preset, tools=["bash"])):
        accepted = launch(frame(dict(good, presets={"review": sparse})))
        wait_for_host(sock, store, accepted)
        host_process.close_stdin(accepted)
        assert accepted.wait(timeout=30) == 0, output(accepted)

    for presets in [
        {"Bad": preset},
        {"a" * 64: dict(preset, **{"\x01" * 64: None})},
        {"review": dict(preset, effort=[])},
        {"review": dict(preset, tools=[None])},
    ]:
        refused = refusal(launch(frame(dict(good, presets=presets))), expected_exit=2)
        assert refused["code"] == "settings_invalid", refused
        assert "presets" in refused["message"], refused

    for raw, message in [
        (frame(dict(good, v=2)), "v"),
        (frame(dict(good, interface=dict(good["interface"], dir="relative"))), "interface.dir"),
        (frame(dict(good, providers={"openai": {"endpoint": "http://plain.example"}})), "providers.openai.endpoint"),
        (b"\x00\x00", "4-byte"),
    ]:
        process = launch(raw)
        host_process.close_stdin(process)
        refused = refusal(process, expected_exit=2)
        assert refused["code"] == "settings_invalid", refused
        assert message in refused["message"], refused

    docs = mcp_server(["search"])
    clash = mcp_server(["bash"])
    mcp_root = root / "mcp"
    mcp_root.mkdir(mode=0o700)
    base = dict(good, store={"sqlite": {"dir": str(root / "store5")}}, interface=dict(good["interface"], dir=str(mcp_root)))
    host = launch(frame(dict(base, tools={"mcp": dict([mcp_entry("docs", docs)])})))
    wait_for_host(mcp_root / "rui.sock", base["store"]["sqlite"]["dir"], host)
    host_process.close_stdin(host)
    assert host.wait(timeout=30) == 0, output(host)
    colliding = launch(frame(dict(base, tools={"mcp": dict([mcp_entry("docs", docs), mcp_entry("clash", clash)])})))
    wait_for_host(mcp_root / "rui.sock", base["store"]["sqlite"]["dir"], colliding)
    host_process.close_stdin(colliding)
    assert colliding.wait(timeout=30) == 0, output(colliding)
    names = offered_tool_names(base["store"]["sqlite"]["dir"])
    assert {"bash", "clash__bash", "search"} <= names, sorted(names)
    docs.shutdown()
    docs.server_close()
    host = launch(frame(dict(base, tools={"mcp": dict([mcp_entry("docs", docs)])})))
    wait_for_host(mcp_root / "rui.sock", base["store"]["sqlite"]["dir"], host)
    host_process.close_stdin(host)
    assert host.wait(timeout=30) == 0, output(host)

    silent = socket.socket()
    silent.bind(("127.0.0.1", 0))
    silent.listen(8)
    hang_root = root / "hang"
    hang_root.mkdir(mode=0o700)
    entry = ("slow", {"url": f"http://127.0.0.1:{silent.getsockname()[1]}/mcp", "bearerToken": {"value": "t"}, "callTimeoutMs": 1000})
    host = launch(frame(dict(good, store={"sqlite": {"dir": str(root / "store6")}}, interface=dict(good["interface"], dir=str(hang_root)), tools={"mcp": dict([entry])})))
    silent.settimeout(20)
    held, _ = silent.accept()
    started = time.monotonic()
    host_process.close_stdin(host)
    assert host.wait(timeout=5) == 0, output(host)
    assert time.monotonic() - started < 3
    held.close()
    silent.close()
    sdk_tool_set(root, good, ci)
    preferences_bridge(RUI, root / "preferences-bridge", {"sqlite": {"dir": str(root / "preferences-store")}}, os.environ)
    print(f"settings document: ready, store_locked, runtime_dir_unusable, stdin close stopped the Host in {elapsed:.2f} s, opened paused, preset creation and four preset refusals, four document refusals, MCP tools listed, a collision refused, a server down tolerated")


if __name__ == "__main__":
    ci = bool(os.environ.get("CI") or os.environ.get("GITHUB_ACTIONS") or
              "--require-mcp-sdk" in sys.argv[2:])
    host_process.enter()
    main(ci)
