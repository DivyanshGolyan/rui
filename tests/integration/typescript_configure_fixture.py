"""Observe Configure from a TypeScript client against its real Host."""
import json
import os
import pathlib
import select
import subprocess
import tempfile
import time
from types import SimpleNamespace

import host_process


def typescript_configure_witness(name, inputs, *, env, cwd, timeout):
    from canonical_fixture import ReplyProxy

    helper = pathlib.Path(__file__).resolve().parents[2] / "clients/ts/test/fixtures" / name
    socket = pathlib.Path(inputs["settings"]["interface"]["dir"]) / "rui.sock"
    deadline = time.monotonic() + timeout
    with tempfile.TemporaryFile(mode="w+t") as stderr, subprocess.Popen(
        ["node", "--experimental-strip-types", str(helper)], env=env, cwd=cwd, text=True,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
    ) as typed:
        def read_phase():
            data = bytearray()
            while b"\n" not in data:
                remaining = deadline - time.monotonic()
                assert remaining > 0 and select.select([typed.stdout], [], [], remaining)[0], (
                    f"{name} timed out while observing Configure", bytes(data))
                chunk = os.read(typed.stdout.fileno(), 65536)
                if not chunk:
                    break
                data.extend(chunk)
            return data.decode()

        try:
            typed.stdin.write(json.dumps(inputs) + "\n")
            typed.stdin.flush()
            readiness = read_phase()
            records, result = [], ""
            if readiness == "ready\n":
                host = SimpleNamespace(rui_ready_fields={"socket": str(socket)})
                proxy = ReplyProxy(host, "/v1/configure", rewrite=lambda reply: reply)
                try:
                    typed.stdin.write("run\n")
                    typed.stdin.flush()
                    result = read_phase()
                finally:
                    host_process.dispose_all(proxy.close)
                records = [json.loads(body) for body, _ in proxy.exchanges]
            host_process.close_stdin(typed)
            typed.wait(timeout=max(0, deadline - time.monotonic()))
            stderr.seek(0)
            assert typed.returncode == 0 and readiness == "ready\n" and result.strip(), (
                name, typed.returncode, readiness, result, stderr.read())
            return json.loads(result), records
        finally:
            host_process.dispose_all(lambda: host_process.close_stdin(typed),
                                     lambda: host_process.stop_process(typed))
