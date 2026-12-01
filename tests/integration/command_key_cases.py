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

        for case, command, expected in (
            ("failure", f'cat {shlex.quote(str(source))}; cat {shlex.quote(str(source))} >&2; exit 2', b"CommandKeyFailed"),
            ("oversize", f'cat {shlex.quote(str(source))}; head -c 3000 /dev/zero | tr "\\0" x', b"InvalidApiKey"),
            ("timeout", f'cat {shlex.quote(str(source))} >&2; exec sleep 30', b"CommandKeyTimeout"),
        ):
            for mode in ("serve", "start"):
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
