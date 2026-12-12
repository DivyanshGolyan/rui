from terminal_screen import (ESCAPE, PLACEHOLDER, DIVIDER_GLYPHS, PANE_COLUMN, cell_width, chat_footer_row,
                             composer_box, composer_bounds, composer_line, footer_text, split_pane_row)
import json
import os
import re
import shutil
import subprocess
import threading
from unittest.mock import patch

import model_fixture as fixture
import canonical_fixture
from host_process import WaitTimeout, dispose_all, screen_fixture_root, stop_process
from human_cli_fixture import (
    chat_content_row,
    footer_click,
    conversation_text,
    keyed_frame,
    run,
    settled_frame,
    terminal_capture,
    terminal_exit,
)
from terminal_process import close_pty, open_pty, spawn

ROWS = 24


def rows(screen):
    return screen.split("\n")


def feed_end(screen):
    bounds = composer_bounds(screen)
    assert bounds is not None, ("composer rules", screen)
    return bounds[0]


def status(screen):
    return "\n".join(composer_line(screen, index) for index in range(chat_footer_row(screen) + 1, len(rows(screen)))).strip()


def footer(screen):
    return footer_text(screen)


def transcript_rows(screen):
    return [chat_content_row(composer_line(screen, index)) for index in range(feed_end(screen))]


def marker(screen):
    shown = rows(screen)
    bounds = composer_bounds(screen) if len(shown) == ROWS else None
    found = re.search(r"─ (↓(?: \d+ new)?) ─", shown[bounds[0]]) if bounds is not None else None
    return found.group(1) if found else None


class Chrome:

    def __init__(self, prefix, responses):
        self.state = screen_fixture_root(prefix)
        self.home = self.state / "home"
        self.home.mkdir(mode=0o700)
        self.store = self.state / "store"
        self.workspace = self.state / "workspace"
        self.workspace.mkdir()
        self.endpoint = fixture.SuccessEndpoint(responses)
        self.thread = threading.Thread(target=self.endpoint.serve_forever, daemon=True)
        self.thread.start()
        self.host = None
        self.callers = []
        self.renderers = {}
        self.descriptors = []

    def __enter__(self):
        self.host = fixture.start_host(self.store, f"http://127.0.0.1:{self.endpoint.server_port}/responses")
        run(self.home, "defaults", "configure", "--store", self.store)
        return self

    def __exit__(self, kind, value, traceback):
        dispose_all(
            *(lambda caller=caller: stop_process(caller, timeout=5) for caller in self.callers),
            *(lambda fd=fd: close_pty(fd) for fd in self.descriptors),
            lambda: fixture.stop_host(self.host) if self.host is not None else None,
            self.endpoint.shutdown, self.endpoint.server_close, lambda: self.thread.join(timeout=5),
        )
        if kind is None:
            shutil.rmtree(self.state)

    def session(self, permission="bypass", model="gpt-6-sol"):
        flags = ("--reasoning-effort", "high") if model == "gpt-6.1-terra" else ()
        reply = json.loads(private_chrome_command(self, "session", "configure", "--store", self.store,
            "--workspace", self.workspace, "--connection", "codex", "--model", model, "--permission-mode", permission, *flags))
        return reply["answer"]["session"]

    def open(self, session, ready, *, columns=80, height=ROWS):
        master, slave = open_pty(columns, height)
        self.descriptors += [master, slave]
        environment = {key: value for key, value in os.environ.items()
                       if key not in ("RUI_STORE", "RUI_ADDRESS", "RUI_SENDER_HANDLE")}
        environment["HOME"] = str(self.home)
        caller = spawn([str(fixture.RUI), "session", "resume", "--store", str(self.store), "--", session],
            env=environment, cwd=str(self.workspace),
            stdin=slave, stdout=slave, stderr=subprocess.PIPE)
        self.callers.append(caller)
        self.renderers[master] = caller
        screen = self.frame(master, b"", lambda screen: ready(screen) and composing(screen, "") and "Opening…" not in screen)
        return master, caller, screen

    def frame(self, master, keys, accept, timeout=15):
        return keyed_frame(master, keys, lambda screen, x, y: accept(screen), timeout, caller=self.renderers.get(master))

    def settled(self, master, keys=b"", timeout=15):
        return settled_frame(master, keys, timeout)

    def leave(self, master, caller):
        os.write(master, b"\x03")
        _, errors = terminal_exit(caller, master)
        assert caller.returncode == 0, errors


def composing(screen, draft):
    box = composer_box(screen)
    return box is not None and box.boxed and box.rows in {(draft,), (draft or PLACEHOLDER,)}


def private_chrome_command(chrome, *arguments, input=None):
    assert "--store" in arguments, ("private Store must be explicit", arguments)
    environment = {key: value for key, value in os.environ.items()
                   if key not in ("RUI_STORE", "RUI_ADDRESS", "RUI_SENDER_HANDLE")}
    environment["HOME"] = str(chrome.home)
    result = subprocess.run([str(fixture.RUI), *map(str, arguments)], env=environment,
                            cwd=chrome.workspace, capture_output=True, text=True, input=input, timeout=20)
    assert result.returncode == 0, (arguments, result.stdout, result.stderr)
    return result.stdout


def verify_private_chrome(chrome):
    expected_endpoint = f"providers.codex.endpoint=http://127.0.0.1:{chrome.endpoint.server_port}/responses"
    assert chrome.host.poll() is None and expected_endpoint in chrome.host.args, chrome.host.args
    assert "providers.codex.unauthenticated=true" in chrome.host.args, chrome.host.args
    status = json.loads(private_chrome_command(chrome, "host", "status", "--store", chrome.store))
    assert status["store"] == str(chrome.store), status
    assert len(chrome.endpoint.requests) == 0


def configure_refresh_case():
    for field in ("effort", "model"):
        release = threading.Event()
        captured = threading.Event()
        statuses = []
        with Chrome("rui-chrome-configure-refresh.", [fixture.sse_answer("r", "q", "m", "DONE")[0]]) as chrome:
            verify_private_chrome(chrome)
            session = chrome.session(model="gpt-6.1-terra")
            initial = json.loads(private_chrome_command(chrome, "session", "inspect", "--store", chrome.store, "--session", session))
            master, caller, opened = chrome.open(session, lambda frame: "gpt-6.1-terra" in frame,
                                                 columns=120, height=36)
            marker = "high" if field == "effort" else "gpt-6.1-terra"
            click = footer_click(opened, marker=marker)
            def hold_current(response):
                current = json.loads(response.split(b"\r\n\r\n", 1)[1])
                if current["session"]["revision"] == initial["session"]["revision"]:
                    return response
                statuses.append(current)
                captured.set()
                assert release.wait(15), "Current gate not released"
                return response
            proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/inspect-session", hold_current)
            try:
                picker = chrome.settled(master, click)
                assert "✓" in picker, picker
                if field == "model":
                    filtered = chrome.settled(master, b"gpt-5.5")
                    assert re.search(r"│\s+gpt-5\.5\s+│", filtered) is not None, filtered
                os.write(master, b"\x1b[A\r" if field == "effort" else b"\r")
                try:
                    # macOS: the PTY buffer holds a few KB, and a writer blocks once it fills.
                    fixture.wait_for(captured.is_set, "accepted Current request", timeout=10)
                except WaitTimeout:
                    shown = chrome.frame(master, b"", lambda frame: True, timeout=5)
                    raise AssertionError(("accepted Current was not requested", click, opened, picker, shown))
                expected_model = "gpt-6.1-terra" if field == "effort" else "gpt-5.5"
                expected_effort = "medium" if field == "effort" else "high"
                assert statuses[0]["session"]["model"] == expected_model, statuses
                assert statuses[0]["session"]["reasoning_effort"] == expected_effort, statuses
                os.write(master, b"config probe\r")
                fixture.wait_for(lambda: len(chrome.endpoint.requests) == 1, "configured provider request")
                shown = chrome.frame(master, b"", lambda frame: "config probe" in frame)
                assert "gpt-6.1-terra · high" not in footer(shown), ("stale configured footer", shown)
                assert "Updating" in footer(shown), shown
                request = json.loads(chrome.endpoint.requests[0])
                assert request["model"] == expected_model and request["reasoning"]["effort"] == expected_effort, request
            finally:
                release.set()
                proxy.close()
            chrome.frame(master, b"", lambda frame: f"{expected_model} · {expected_effort}" in frame)
            chrome.leave(master, caller)
    print("session chrome: a pending Current refresh does not display stale settings for a send", flush=True)


def configure_receipt_case():
    def draft_visible(frame):
        box = composer_box(frame)
        return box is not None and "next draft" in box.rows
    for b_unknown in (False, True):
        responses = [fixture.sse_answer("seed-a", "r1", "m1", "SEED A")[0],
                     fixture.sse_answer("seed-b", "r2", "m2", "SEED B")[0]]
        with Chrome("rui-chrome-configure-receipt.", responses) as chrome:
            verify_private_chrome(chrome)
            original = chrome.session(model="gpt-6.1-terra")
            other = chrome.session(model="gpt-6.1-terra")
            private_chrome_command(chrome, "session", "configure", "--store", chrome.store, "--session", original, "--label", "original-config")
            private_chrome_command(chrome, "session", "configure", "--store", chrome.store, "--session", other, "--label", "other-config")
            for session in (original, other):
                private_chrome_command(chrome, "session", "send", "--store", chrome.store, "--session", session, input="seed")
                fixture.wait_for(lambda: json.loads(private_chrome_command(chrome, "session", "inspect", "--store", chrome.store, "--session", session))["work"]["state"]["kind"] == "finished", "seeded Session finished")
            master, caller, opened = chrome.open(original, lambda frame:
                "original-config" in frame and "other-config" in frame and "gpt-6.1-terra" in frame,
                columns=120, height=36)
            draft = chrome.frame(master, b"next draft", lambda frame: composing(frame, "next draft"))
            chrome.frame(master, footer_click(draft, marker="high"), lambda frame: "Effort" in frame and "✓" in frame)
            attempts = []
            def forward(record):
                attempts.append(record)
                return len(attempts) > 1 and not (b_unknown and len(attempts) == 2)
            proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/configure", lambda response: response,
                                                 before_forward=forward)
            try:
                failed = chrome.settled(master, b"\x1b[A\r", timeout=20)
                assert len(attempts) == 1, attempts
                a = json.loads(attempts[0])["key"]
                assert "not confirmed" in failed.lower() and draft_visible(failed), failed
                assert ("gpt-6.1-terra · high" in failed and "Effort" in conversation_text(failed)
                        and footer(failed).endswith("enter edit · esc close")), failed
                closed = chrome.settled(master, ESCAPE)
                assert "Effort" not in conversation_text(closed), closed
                chrome.frame(master, footer_click(closed, marker="gpt-6.1-terra"), lambda frame: "✓" in frame)
                second = chrome.frame(master, b"gpt-5.5\r", lambda frame:
                    (("Model" in conversation_text(frame) and
                      (footer(frame).endswith("enter retry · esc close") or footer(frame).endswith("enter edit · esc close")))
                     if b_unknown else "gpt-5.5 · high" in frame), timeout=20)
                fixture.wait_for(lambda: len(attempts) == 2, "second independent Configure")
                b = json.loads(attempts[1])["key"]
                assert a != b and draft_visible(second), (a, b, second)
                if b_unknown:
                    assert footer(second).endswith("enter edit · esc close"), second
                    second = chrome.frame(master, b"\x1b", lambda frame: draft_visible(frame) and
                                          not footer(frame).endswith(("enter retry · esc close", "enter edit · esc close")))
            finally:
                proxy.close()

            def sidebar_click(frame, label):
                for row, line in enumerate(frame.splitlines(), 1):
                    left = split_pane_row(line)[0] or line
                    if label in left:
                        col = left.index(label) + 1
                        return f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m".encode()
                raise AssertionError((label, frame))

            switched = chrome.frame(master, sidebar_click(second, "other-config"),
                                    lambda frame: composing(frame, "") and "other-config" in frame)
            recovered = json.loads(private_chrome_command(chrome, "request", "recover", "--store", chrome.store, "--kind", "configure", "--record", chrome.home / ".config/rui/requests" / (a + ".json")))
            assert recovered["context"]["key"] == a and recovered["answer"]["status"] == "accepted", recovered
            assert recovered["answer"]["replayed"] is False, recovered
            host_after_a = json.loads(private_chrome_command(chrome, "session", "inspect", "--store", chrome.store, "--session", original))["session"]
            assert host_after_a["reasoning_effort"] == "medium", host_after_a
            assert host_after_a["model"] == ("gpt-6.1-terra" if b_unknown else "gpt-5.5"), host_after_a
            reopened = chrome.frame(master, sidebar_click(switched, "original-config"),
                                    lambda frame: composing(frame, "next draft"))
            assert composing(reopened, "next draft"), reopened
            requests = chrome.frame(master, b"\x7f" * len("next draft") + b"/requests\r", lambda frame:
                                    "Local recovery handles" in frame and a in frame and b in frame, timeout=20)
            if b_unknown:
                assert b in requests, requests
            current = chrome.frame(master, b"", lambda frame: " · medium" in footer(frame) and "Updating" not in footer(frame), timeout=20)
            assert "gpt-6.1-terra" in footer(current) if b_unknown else "gpt-5.5" in footer(current), current
            os.write(master, b"\x03")
            _, errors = terminal_exit(caller, master)
            assert caller.returncode == 0, errors
            assert a.encode() not in errors, errors
            if b_unknown:
                assert b.encode() in errors and b"model: gpt-5.5" in errors, errors
                reply = json.loads(private_chrome_command(chrome, "request", "recover", "--store", chrome.store, "--kind", "configure", "--record", chrome.home / ".config/rui/requests" / (b + ".json")))
                assert reply["context"]["key"] == b and reply["answer"]["status"] == "accepted", reply
                assert reply["answer"]["replayed"] is False, reply
            else:
                assert b.encode() not in errors, errors
    print("session chrome: distinct Configure keys survive a later edit, chat switch and original recovery", flush=True)

def sidebar_resize_case():
    with Chrome("rui-sidebar-resize.", []) as chrome:
        verify_private_chrome(chrome)
        session = chrome.session(model="gpt-6.1-terra")
        master, caller, screen = chrome.open(session, lambda frame: "gpt-6.1-terra" in frame,
                                             columns=140, height=36)
        capture = terminal_capture(master)
        row = next(i for i, line in enumerate(rows(screen)) if line.startswith(DIVIDER_GLYPHS)
                   and split_pane_row(line)[1].endswith(" "))

        def border(frame):
            line = rows(frame)[row]
            end = next(i for i, char in enumerate(line) if i and char in DIVIDER_GLYPHS)
            assert line[end + 1] == " ", line
            return cell_width(line[:end])

        for offset, delta in ((0, 10), (1, -10)):
            start = border(screen)
            assert start == PANE_COLUMN - 1 + (10 if offset else 0), screen
            col = start + offset
            mouse = capture.mouse
            chrome.settled(master, mouse("move", start - 1, row))
            with patch.object(capture, "feed", wraps=capture.feed) as feed:
                chrome.settled(master, mouse("move", col, row))
                output = b"".join(call.args[0] for call in feed.call_args_list)
                assert b"\x1b]22;ew-resize\x1b\\" in output, (col, output)
            chrome.settled(master, mouse("press", col, row))
            for distance in (delta // 2, delta):
                screen = chrome.settled(master, mouse("move", col + distance, row, pressed=True))
                assert border(screen) == start + distance, (col, distance, screen)
            screen = chrome.settled(master, mouse("release", col + delta, row))
            assert border(screen) == start + delta, screen
            print(f"sidebar resize: hover ew-resize at {col}, border {start} -> {border(screen)}", flush=True)
        chrome.leave(master, caller)


def main():
    sidebar_resize_case()
    configure_refresh_case()
    configure_receipt_case()
