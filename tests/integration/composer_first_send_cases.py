"""Exercise first admission and Configure receipts on a plain PTY."""
import json
import os
from pathlib import Path
import select
import subprocess
import tempfile
import threading
import time

from canonical_fixture import ReplyProxy
from host_process import start_ready_process, stop_process
from model_fixture import RUI
from terminal_process import close_pty, open_pty, spawn
from terminal_screen import ScreenCapture


def connection(name):
    return dict(
        name=name, label=name, base_url="http://127.0.0.1:1/v1",
        credential={"kind": "none"}, headers=[], refusals=[], assign=[],
        formats=[{"family": "responses", "dialect": "openai-responses/2", "web_search": False}],
        models={"list": "openai"},
    )


def main():
    with tempfile.TemporaryDirectory(prefix="rui-composer-", dir=Path("/tmp").resolve()) as tmp:
        root = Path(tmp)
        home, store, workspace = (root / name for name in ("home", "store", "workspace"))
        for directory in (home, store, workspace):
            directory.mkdir(mode=0o700)
        settings = store / "host.json"
        settings.write_text(json.dumps({"providers": {}, "connections": [connection("alpha"), connection("beta")]}))
        settings.chmod(0o600)
        env = dict(HOME=str(home), TERM="xterm-256color", PATH=os.environ["PATH"], LANG="en_US.UTF-8")

        def call(*args):
            result = subprocess.run([str(RUI), *args, "--store", str(store)], env=env, cwd=workspace, capture_output=True, timeout=20)
            assert result.returncode == 0, (args, result.stdout, result.stderr)
            return json.loads(result.stdout)

        def roster():
            return call("session", "list", "--all")["sessions"]

        host, _ = start_ready_process([str(RUI), "host", "serve", "--store", str(store), "--settings", str(settings)], env=env, isolate_settings=False)
        preferences = home / ".config" / "rui" / "preferences"
        def saved_preferences():
            return dict(line.split("=", 1) for line in preferences.read_text().splitlines())

        accepted = threading.Event()
        receipts = []
        process = proxy = master = screen = None

        def lose_first_reply(response):
            receipt = json.loads(response.split(b"\r\n\r\n", 1)[1])["answer"]
            assert receipt["status"] == "accepted", receipt
            receipts.append(receipt)
            accepted.set()
            return None if len(receipts) == 1 else response

        def pump_until(check, label, timeout=12):
            deadline = time.monotonic() + timeout
            while not check():
                assert time.monotonic() < deadline, (label, screen.completed)
                if select.select([master], [], [], 0.05)[0]:
                    chunk = os.read(master, 65536)
                    assert chunk, (label, screen.completed)
                    screen.feed(chunk)

        def open_terminal(expected, label, *args):
            nonlocal master, process, screen
            if process is not None:
                stop_process(process, timeout=5)
                process = None
                close_pty(master)
            screen = ScreenCapture(columns=140, rows=28)
            master, slave = open_pty(columns=140, rows=28)
            try:
                process = spawn([str(RUI), *args], env=env, cwd=workspace,
                                stdin=slave, stdout=slave, stderr=slave)
            finally:
                close_pty(slave)
            pump_until(lambda: screen.reached(expected), label)

        def open_composer(expected, label, *args):
            open_terminal(expected, label, "--store", str(store), *args)
            pump_until(lambda: screen.reached("What shall we work on?"), "new-chat composer placeholder")

        def resume_chat(effort):
            open_terminal(f"external-edit · {effort}", "the resumed chat has settled Current",
                          "session", "resume", "--store", str(store), "--", session)

        try:
            proxy = ReplyProxy(host, "/v1/message", lose_first_reply, match_record={"session": ""})
            open_composer("alpha · first-model", "new chat with explicit model",
                          "--connection", "alpha", "--model", "first-model")
            assert roster() == [], "opening a draft created durable history"
            assert not preferences.exists(), "opening a draft saved tentative defaults"
            os.write(master, b"first message from the plain PTY\r")
            pump_until(accepted.is_set, "Host admission of a creating Message")
            pump_until(lambda: screen.reached("ctrl+r retries"), "recovery affordance")
            assert not preferences.exists(), "an unconfirmed reply saved defaults"
            session = receipts[0]["session"]
            call("session", "configure", "--session", session, "--model", "external-edit")
            os.write(master, b"must not become a second input\r")
            os.write(master, b"\x12")
            pump_until(lambda: len(receipts) == 2, "recovery of the original creating Message")
            pump_until(lambda: screen.reached("first message from the plain PTY") and screen.reached("external-edit · low"),
                       "accepted Message opened with the current model")
            requests = [body for route, body in proxy.mutations if route == "/v1/message"]
            assert len(requests) == 2 and requests[0] == requests[1], requests
            saved = json.loads(requests[0])
            assert saved["session"] == "" and saved["require_model"] is True, saved
            assert saved["configuration"]["connection"] == "alpha", saved
            assert saved["configuration"]["model"] == "first-model", saved
            assert saved["text"] == {"state": "value", "value": "first message from the plain PTY"}, saved
            assert receipts[1]["replayed"] and receipts[1]["session"] == session, receipts
            assert receipts[0]["configuration"] == receipts[1]["configuration"], receipts
            current = call("session", "inspect", "--session", session)["session"]
            assert current["model"] == "external-edit", current
            assert len(roster()) == 1, "recovery created another Session"
            remembered = saved_preferences()
            assert remembered["last_chat_store"] == str(store.resolve()), remembered
            assert remembered["last_chat_connection"] == "alpha", remembered
            assert remembered["last_chat_model"] == "first-model", remembered
            assert remembered["connection"] == remembered["model"] == "", remembered
            configure_receipts = []
            dropped_replies = set()

            def configure_reply(response):
                receipt = json.loads(response.split(b"\r\n\r\n", 1)[1])["answer"]
                configure_receipts.append(receipt)
                return None if len(configure_receipts) in dropped_replies else response

            proxy.match_record = {"session": session}
            proxy.rewrite = configure_reply
            proxy.route = "/v1/configure"

            revision = saved_preferences()["defaults_revision"]
            os.write(master, b'/effort "default"\r')
            pump_until(lambda: saved_preferences()["defaults_revision"] != revision, "acknowledged default clears the explicit effort")
            assert configure_receipts[-1]["choice"] == {"connection": "alpha", "model": "external-edit", "effort": "low"}
            assert saved_preferences()["reasoning_effort"] == "", saved_preferences()
            assert saved_preferences()["last_chat_effort"] == "low", saved_preferences()

            resume_chat("low")
            os.write(master, b"/effort high\r")
            pump_until(lambda: saved_preferences()["reasoning_effort"] == "high", "acknowledged effort becomes the default")
            assert saved_preferences()["last_chat_model"] == "external-edit"
            assert configure_receipts[-1]["choice"] == {"connection": "alpha", "model": "external-edit", "effort": "high"}
            resume_chat("high")

            for command, before, after in ((b"/effort default\r", "high", ""), (b"/effort low\r", "", "low")):
                previous_frame = screen.generation
                next_reply = len(configure_receipts) + 1
                dropped_replies.add(next_reply)
                os.write(master, command)
                pump_until(lambda: len(configure_receipts) >= next_reply and screen.generation > previous_frame
                           and screen.reached("[reply_unconfirmed]"), "unconfirmed effort guide")
                assert configure_receipts[next_reply - 1]["choice"] == {"connection": "alpha", "model": "external-edit", "effort": "low"}
                assert saved_preferences()["reasoning_effort"] == before, "an uncertain Configure edited defaults"
                if after:
                    call("session", "configure", "--session", session, "--model", "second-external-edit")
                os.write(master, b"/requests\r")
                pump_until(lambda: saved_preferences()["reasoning_effort"] == after, "recovery applies the explicit effort edit")
                assert saved_preferences()["last_chat_effort"] == "low", saved_preferences()
                if not after:
                    resume_chat("low")
            assert saved_preferences()["last_chat_model"] == "external-edit", "the newer Current replaced the recovered choice"
            assert saved_preferences()["last_chat_effort"] == "low"
            assert call("session", "inspect", "--session", session)["session"]["model"] == "second-external-edit"
            open_composer("alpha · external-edit", "a later terminal uses the exact recovered Configure settings")
            call("defaults", "configure", "--connection", "beta", "--model", "future-model", "--reasoning-effort", "low")
            open_composer("beta · future-model", "explicit CLI defaults supersede the confirmed first Message settings")
            assert len(roster()) == 1, "opening a new draft created durable history"
            print("Plain PTY recovered the exact first Message and Configure choice, and verified explicit effort set, clear, recovery, and later CLI defaults")
        finally:
            if process is not None:
                stop_process(process, timeout=5)
            if master is not None:
                close_pty(master)
            if proxy is not None:
                proxy.close()
            stop_process(host)
