from contextlib import contextmanager
import json
import os
import shutil
import subprocess
import threading

import model_fixture as fixture
import codex_fixture
from host_process import dispose_all, screen_fixture_root, stop_process


class World:

    def __init__(self, prefix, responses_by_input=None, *, call_ceiling=1, host_factory=None,
                 host_options=(), store_setup=None, endpoint_factory=fixture.SuccessEndpoint):
        self.root = self.endpoint = self.host = None
        self.endpoint_started = False
        try:
            self.root = screen_fixture_root(f"rui-overview-{prefix}.")
            self.home = self.root / "home"
            (self.home / ".config/rui").mkdir(parents=True, mode=0o700)
            codex_fixture.credentials(self.home / ".config/rui/codex.json")
            self.store = self.root / "store"
            self.workspace = self.root / "workspace"
            self.workspace.mkdir()
            # Implicit Store lookups should use the fixture's saved Store.
            excluded_environment = {"NO_COLOR", "RUI_STORE", "RUI_ADDRESS", "RUI_SENDER_HANDLE"}
            self.env = {key: value for key, value in os.environ.items() if key not in excluded_environment}
            self.env.update(HOME=str(self.home), TERM="xterm-256color", COLORTERM="truecolor")
            if store_setup is not None:
                store_setup(self)
            self.endpoint = endpoint_factory([], responses_by_input or {})
            threading.Thread(target=self.endpoint.serve_forever, daemon=True).start()
            self.endpoint_started = True
            start_host = host_factory or fixture.start_host
            self.host = start_host(self.store, f"http://127.0.0.1:{self.endpoint.server_port}/responses",
                                   *host_options, call_ceiling=call_ceiling)
            self.run("defaults", "configure", "--store", self.store, "--connection", "codex", "--model", "gpt-6-luna")
        except BaseException:
            self.close()
            raise

    def close(self):
        dispose_all(lambda: stop_process(self.host, timeout=5) if self.host is not None else None,
                    lambda: self.endpoint.shutdown() if self.endpoint_started else None,
                    lambda: self.endpoint.server_close() if self.endpoint is not None else None,
                    lambda: shutil.rmtree(self.root) if self.root is not None else None)

    def run(self, *args, expect=0, input=None):
        result = subprocess.run([str(fixture.RUI), *map(str, args)], env=self.env, cwd=self.workspace,
                                capture_output=True, text=True, timeout=20, input=input)
        assert result.returncode == expect, (args, result.stdout, result.stderr)
        return result.stdout

    def session(self, *args):
        reply = json.loads(self.run("session", "configure", "--store", self.store, "--workspace", self.workspace,
                                    "--connection", "codex", "--model", "gpt-6-luna", *args))
        return reply["answer"]["session"]

    def inspect(self, session):
        return json.loads(self.run("session", "inspect", "--store", self.store, "--session", session))


@contextmanager
def world(prefix, responses_by_input=None, **kwargs):
    w = World(prefix, responses_by_input, **kwargs)
    try:
        yield w
    finally:
        w.close()
