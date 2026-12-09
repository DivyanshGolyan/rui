import json
import os
import pathlib
import selectors
import shlex
import subprocess
import tempfile

import host_process
from host_launch_fixture import forced_crash_cleanup
from settings_fixture import frame
from human_cli_fixture import overview_frame, overview_title, terminal_exit
from terminal_process import close_pty, open_pty, spawn


def command_key_cases(rui):
    secret = b"synthetic-command-key-4901"
    with tempfile.TemporaryDirectory(prefix="rui-command-key-") as temporary:
        root = pathlib.Path(temporary)
        home = root / "home"
        home.mkdir()
        source = home / "key"
        source.write_bytes(secret + b"\n")
        source.chmod(0o600)
        observed = home / "observed"
        env = dict(os.environ, HOME=str(home), SYNTHETIC_AMBIENT_SECRET="not-inherited")
        for name in ("RUI_STORE", "RUI_ADDRESS", "RUI_SENDER_HANDLE", "RUI_RUNTIME_DIR"):
            env.pop(name, None)

        def flags(command, store):
            connection = {"name": "alpha", "label": "Alpha", "base_url": "https://gateway.example/v1",
                          "credential": {"kind": "key", "source": {"kind": "command", "command": command}, "placement": "bearer"},
                          "headers": [], "refusals": [], "formats": [{"family": "responses", "dialect": "openai-responses/3", "web_search": False}],
                          "assign": [], "models": {"list": "openai"}}
            return ["--store", str(store), "--set", "providers={}", "--set", "models.catalogUrl=http://127.0.0.1:1/api.json",
                    "--set", "connections=" + json.dumps([connection], separators=(",", ":"))]

        def run(args):
            result = subprocess.run([rui, *args], env=env, capture_output=True, timeout=20)
            assert secret not in result.stdout + result.stderr, args
            return result

        def check_store(store):
            if store.exists():
                for path in store.rglob("*"):
                    if path.is_file():
                        assert secret not in path.read_bytes(), path

        command = ('printf "%s\\n%s\\n%s\\n%s\\n" "$PWD" "$HOME" "$PATH" '
                   '"${SYNTHETIC_AMBIENT_SECRET-unset}" >> ' + shlex.quote(str(observed)) +
                   '; cat ' + shlex.quote(str(source)))
        for mode in ("serve", "start"):
            store = root / mode
            args = flags(command, store)
            check = run(["host", "settings", "--check", *args])
            assert check.returncode == 0, check.stderr
            before = observed.read_text().splitlines() if observed.exists() else []
            assert len(before) == (0 if mode == "serve" else 4), before
            host = None
            managed_running = False
            try:
                if mode == "serve":
                    host = subprocess.Popen([rui, "host", "serve", *args, "--set", "interface.lifetime=stdin"],
                                            env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    with selectors.DefaultSelector() as selector:
                        selector.register(host.stdout, selectors.EVENT_READ)
                        host_process.wait_for(lambda: bool(selector.select(timeout=0)), "Host readiness", timeout=10)
                    line = host.stdout.readline()
                    assert line and b"rui_start_error" not in line and secret not in line, line
                    host_process.close_stdin(host)
                    out, err = host.communicate(timeout=15)
                    assert host.returncode == 0 and secret not in out + err, (host.returncode, err)
                else:
                    started = run(["host", "start", *args])
                    assert started.returncode == 0, started.stderr
                    managed_running = True
                    stopped = run(["host", "pause", "--store", str(store)])
                    assert stopped.returncode == 0, stopped.stderr
                    receipt = json.loads(stopped.stdout)
                    assert receipt["status"] == "acknowledged" and receipt["retirement"] == "confirmed", receipt
                    managed_running = False
            finally:
                if managed_running:
                    forced_crash_cleanup(store)
                if host is not None and host.poll() is None:
                    host.kill()
                    host.wait(timeout=10)
            lines = observed.read_text().splitlines()
            assert lines == before + ["/", str(home), "/usr/local/bin:/usr/bin:/bin", "unset"], lines
            check_store(store)

        store = root / "saved-terminal"
        saved_marker = root / "saved-command-runs"
        saved_command = f'printf x >> {shlex.quote(str(saved_marker))}; cat {shlex.quote(str(source))}'
        connection = json.loads(flags(saved_command, store)[-1].removeprefix("connections="))
        for key, value in (("providers", "{}"), ("connections", json.dumps(connection, separators=(",", ":"))),
                           ("models.catalogUrl", "http://127.0.0.1:1/api.json")):
            result = run(["host", "set", "--store", str(store), key, value])
            assert result.returncode == 0, (key, result.stderr)
        config = home / ".config/rui"
        config.mkdir(parents=True, exist_ok=True, mode=0o700)
        preferences = config / "preferences"
        preferences.write_text(f"version=4\nstore={store}\nconnection=alpha\nmodel=gpt-5.5\nnotifications=on\n"
                               "reasoning_effort=max\npermission_mode=bypass\n")
        preferences.chmod(0o600)
        for args in (["host", "settings", "--check", "--store", str(store)],
                     ["defaults", "inspect"]):
            result = run(args)
            assert result.returncode == 0, (args, result.stderr)
            if args[0] == "defaults":
                assert json.loads(result.stdout)["next_session"]["local_credential"] == "deferred_command", result.stdout
            assert not saved_marker.exists(), args
        master, slave = open_pty()
        caller = None
        try:
            caller = spawn([str(rui), "--store", str(store)], cwd=root, env=env,
                           stdin=slave, stdout=slave, stderr=subprocess.PIPE)
            overview_frame(master, overview_title, timeout=30)
            assert saved_marker.read_text() == "x"
            os.write(master, b"\x04")
            _, errors = terminal_exit(caller, master)
            assert caller.wait(timeout=5) == 0, errors
        finally:
            host_process.dispose_all(lambda: host_process.stop_process(caller, timeout=5) if caller else None,
                                     lambda: close_pty(master), lambda: close_pty(slave),
                                     lambda: forced_crash_cleanup(store) if saved_marker.exists() else None)
        check_store(store)

        # Which failure maps to which error is host_start.zig's command_key tests; each failure and
        # each door (serve, start) runs once here.
        for case, mode, command, expected in (
            ("failure", "serve", f'cat {shlex.quote(str(source))}; cat {shlex.quote(str(source))} >&2; exit 2', b"CommandKeyFailed"),
            ("oversize", "serve", f'cat {shlex.quote(str(source))}; head -c 3000 /dev/zero | tr "\\0" x', b"InvalidApiKey"),
            ("timeout", "start", f'cat {shlex.quote(str(source))} >&2; exec sleep 30', b"CommandKeyTimeout"),
        ):
            store = root / (case + "-" + mode)
            result = run(["host", mode, *flags(command, store)])
            assert result.returncode != 0 and expected in result.stdout + result.stderr, (case, mode, result)
            check_store(store)
        marker = root / "capture-started"
        pidfile = root / "command-pid"
        command = (f'printf "%s" "$$" > {shlex.quote(str(pidfile))}; '
                   f'printf x > {shlex.quote(str(marker))}; exec sleep 30')
        args = flags(command, root / "stdin")
        connection = json.loads(args[-1].removeprefix("connections="))
        document = {"providers": {}, "interface": {"lifetime": "stdin"}, "connections": connection}
        host = subprocess.Popen([rui, "host", "serve", "--store", str(root / "stdin"), "--settings", "-"],
                                env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            host.stdin.write(frame(document))
            host.stdin.flush()
            host_process.wait_for(marker.exists, "command key started", timeout=10)
            pid = int(pidfile.read_text())
            host_process.close_stdin(host)
            out, err = host.communicate(timeout=15)
            assert host.returncode == 0 and secret not in out + err, (host.returncode, err)
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError("command leader remains after stdin shutdown")
        finally:
            if host.poll() is None:
                host.kill()
                host.wait(timeout=10)
        print("command key: check, foreground and managed startup, failures, output bound, timeout and stdin shutdown")
