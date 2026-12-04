from terminal_screen import (BOX_BOTTOM_RIGHT, HORIZONTAL_RULE, PLACEHOLDER, VERTICAL_DIVIDER, chat_footer_row,
                             cell_width, composer_box, composer_bounds, composer_line, footer_text, split_pane_row)
import json
import os
import re
import select
import shutil
import subprocess
import threading
import time

import model_fixture as fixture
import canonical_fixture
from host_process import WaitTimeout, dispose_all, screen_fixture_root, stop_process
from human_cli_fixture import (
    admit,
    assert_chat_info_layout,
    chat_content_row,
    chat_info_open,
    chat_info_geometry,
    footer_click,
    assert_model_choice,
    conversation_text,
    faded_text,
    keyed_frame,
    model_choice_frame,
    model_choice_shown,
    run,
    settle_screen,
    terminal_capture,
    terminal_exit,
)
from terminal_process import close_pty, open_pty, spawn

ROWS = 24


def rows(screen):
    return screen.split("\n")


def feed_end(screen):
    """The row past the feed's last: the composer's top edge."""
    bounds = composer_bounds(screen)
    assert bounds is not None, ("composer rules", screen)
    return bounds[0]


def status(screen):
    return "\n".join(composer_line(screen, index) for index in range(chat_footer_row(screen) + 1, len(rows(screen)))).strip()


def footer(screen):
    return footer_text(screen)


def transcript_rows(screen):
    return [chat_content_row(composer_line(screen, index)) for index in range(feed_end(screen))]


def feed_text_rows(screen, text):
    """Indexes of the feed rows that start with `text`: a sent band, or a faded bubble that still waits."""
    if composer_bounds(screen) is None:
        return []
    return [index for index, row in enumerate(transcript_rows(screen)) if row.lstrip().startswith(text)]


def sent_rows(master, text):
    """Indexes of the live feed rows that show `text` as a sent band: a faded bubble is not yet sent."""
    capture = terminal_capture(master)
    faded = faded_text(capture)
    return [index for index in feed_text_rows(capture.completed, text) if index not in faded]


def bubble_texts(master):
    """The texts of the faded bubbles on the live screen."""
    return list(faded_text(terminal_capture(master)).values())


def marker(screen):
    """The way back to the feed's end, centred on the composer's top edge as "─ ↓ ─" or "─ ↓ N new ─"; None when absent."""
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

    def answered(self, session, *inputs):
        for text in inputs:
            message = admit(self.home, "session", "send", "--session", session, input=text)
            fixture.wait_for(lambda key=message["request"]: fixture.completed_observation(self.store, key), "saved answer")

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
        screen = self.frame(master, b"", lambda screen: ready(screen) and composing(screen, "") and "Opening…" not in screen)
        return master, caller, screen

    def frame(self, master, keys, accept, timeout=15):
        return keyed_frame(master, keys, lambda screen, x, y: accept(screen), timeout)

    def leave(self, master, caller):
        os.write(master, b"\x03")
        _, errors = terminal_exit(caller, master)
        assert caller.returncode == 0, errors

    def detach(self, master, caller):
        os.write(master, b"\x03")
        _, errors = terminal_exit(caller, master)
        assert caller.returncode == 0, errors

    def held_call(self, name, release):
        return fixture.sse_tool_calls(f"{name}-calls", [("bash", f"{name}-call", json.dumps({
            "cmd": f"while [ ! -e {release} ]; do sleep 0.05; done; printf done",
            "description": name, "timeout_ms": None}))])


def composing(screen, draft):
    """The composer box holds one row reading `draft`, or the placeholder when the draft is empty."""
    box = composer_box(screen)
    return box is not None and box.boxed and box.rows in {(draft,), (draft or PLACEHOLDER,)}


def composing_lines(screen, first, second):
    box = composer_box(screen)
    return box is not None and box.boxed and box.rows[:2] == (first, second)


def latest(screen, text):
    return text in "\n".join(transcript_rows(screen)) and marker(screen) is None


def frames_until(master, keys, accept, timeout=15):
    capture = terminal_capture(master)
    frames = []
    capture.listener = lambda screen, x, y: frames.append(screen)
    try:
        os.write(master, keys)
        deadline = time.monotonic() + timeout
        while not any(accept(frame) for frame in frames):
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([master], [], [], remaining)[0], ("frames", keys, capture.completed)
            chunk = os.read(master, 65536)
            assert chunk, ("terminal closed", keys)
            capture.feed(chunk)
    finally:
        capture.listener = None
    return frames


def activity_case():
    release = threading.Event()
    with Chrome("rui-chrome-activity.", []) as chrome:
        session = chrome.session()
        chrome.endpoint.responses += [
            fixture.sse_answer("seed", "r", "m", "SEED-ANSWER")[0],
            (fixture.ResponseSpec(chrome.held_call("Held call", "release"), {}), release),
            fixture.sse_answer("held-after", "r", "m", "HELD-DONE")[0],
        ]
        chrome.answered(session, "seed")
        master, caller, _ = chrome.open(session, lambda screen: "SEED-ANSWER" in screen)
        try:
            idle = settle_screen(master, quiet=0.5)
            assert footer(idle).startswith("‹ ") and "▪ stop" not in footer(idle) and "◝" not in idle, idle
            os.write(master, b"HOLD-QUESTION\r")
            release.set()
            running = chrome.frame(master, b"", lambda screen: "◝ Held call · " in screen)
            bottom = feed_end(running)
            tail = transcript_rows(running)[bottom - 1:bottom]
            assert [line for line in transcript_rows(running)[:bottom] if line.startswith(("◝", "◌"))] == tail, running
            assert tail == [tail[-1]] and tail[-1].startswith("◝ Held call · "), running
            assert transcript_rows(running)[bottom - 1].startswith("◝ Held call · "), running
            assert tail[-1].removeprefix("◝ Held call · ").rstrip("s").isdigit(), running
            last = footer(running)
            assert last.startswith("‹ ") and last.endswith("▪ stop") and len(composer_line(running, chat_footer_row(running)).rstrip()) == 80, running
            admissions = []
            for index in range(3):
                text = f"WAITING-{index}\nsecond line {index}"
                sent = admit(chrome.home, "session", "send", "--store", chrome.store,
                    "--session", session, input=text)
                report = json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                    "--session", session, "--profile", "full"))
                matching = [message for message in report["full"]["messages"] if message["command_key"] == sent["request"]]
                assert len(matching) == 1 and matching[0]["content"].get("text") == text, report
                assert matching[0]["application"] == "pending" and matching[0]["turn"] is None, matching[0]
                admissions.append(int(matching[0]["admission"]))
                count = f"{index + 1} · " if index else ""
                waiting = chrome.frame(master, b"", lambda screen, count=count, index=index:
                    f"{count}WAITING-{index}" in bubble_texts(master) and composing(screen, "")
                    and all(not sent_rows(master, f"WAITING-{i}")
                        and f"second line {i}" not in screen for i in range(index + 1)))
                assert "Sending" not in waiting, waiting
            assert admissions == sorted(admissions) and len(set(admissions)) == 3, admissions
            bottom = feed_end(waiting)
            lines = transcript_rows(waiting)
            # The 4-row bubble: a ground row, a tinted row, its text, then a tinted row above the composer.
            text_row = bottom - 2
            assert faded_text(terminal_capture(master)) == {text_row: "3 · WAITING-2"}, waiting
            held = [index for index, line in enumerate(lines[:bottom]) if line.startswith("◝")]
            assert len(held) == 1 and lines[held[0]].startswith("◝ Held call · ") and not any(
                line.strip() for line in lines[held[0] + 1:text_row]), waiting
            assert not rows(waiting)[text_row + 1].strip(), waiting
            assert "queued" not in waiting.lower(), waiting
            for index in range(3):
                assert not sent_rows(master, f"WAITING-{index}"), waiting
                assert f"second line {index}" not in waiting, waiting
            assert waiting.count("WAITING-2") == 1, waiting
            assert footer(waiting).endswith("▪ stop"), waiting
            (chrome.workspace / "release").write_text("")
            done = chrome.frame(master, b"", lambda screen: "HELD-DONE" in screen
                and "◌" not in screen and "◝" not in screen, timeout=30)
            assert footer(done).startswith("‹ ") and "▪ stop" not in footer(done), done
            order = [len(sent_rows(master, f"WAITING-{i}")) for i in range(3)]
            assert order == [1, 1, 1], done
            positions = [sent_rows(master, f"WAITING-{i}")[0] for i in range(3)]
            assert positions == sorted(positions), done
            assert [done.count(f"second line {i}") for i in range(3)] == [1, 1, 1], done
            assert positions[0] < positions[1] < positions[2], done
            chrome.leave(master, caller)
        finally:
            release.set()
            (chrome.workspace / "release").write_text("")
    print("session chrome: the running call and its clock, the faded bubble of the newest waiting Message, ▪ stop; waiting Messages appear only in the queue until applied, then once as bands", flush=True)



def thinking_queue_case():
    for width, height in ((140, 40), (46, 30)):
        first_release, next_release = threading.Event(), threading.Event()
        first = fixture.sse_answer("thinking-first", "r1", "m1", "FIRST-DONE")[0]
        second = fixture.sse_answer("thinking-second", "r2", "m2", "SECOND-DONE")[0]
        with Chrome("rui-thinking-queue.", [(first, first_release), (second, next_release)]) as chrome:
            session = chrome.session()
            master, caller, _ = chrome.open(session, lambda screen: True, columns=width, height=height)
            try:
                working = chrome.frame(master, b"FIRST-QUESTION\r", lambda screen:
                    "Thinking" in screen and "FIRST-QUESTION" in screen)
                assert "MIDTURN-HI" not in working, working
                send_started, send_release = threading.Event(), threading.Event()

                def gate_send(_record):
                    send_started.set()
                    assert send_release.wait(15), "local submission gate watchdog"
                    return True

                proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/message", lambda response: response,
                    before_forward=gate_send)
                try:
                    queued = chrome.frame(master, b"MIDTURN-HI\r", lambda screen:
                        "MIDTURN-HI" in bubble_texts(master) and composing(screen, ""))
                    fixture.wait_for(send_started.is_set, "local submission reaching the gate", timeout=8)
                    assert "Thinking" in queued, queued
                    assert queued.count("MIDTURN-HI") == 1 and not sent_rows(master, "MIDTURN-HI"), queued
                    def inspect():
                        return json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                            "--session", session, "--profile", "full"))
                    before = inspect()
                    assert not [m for m in before["full"]["messages"] if m["content"].get("text") == "MIDTURN-HI"], before
                    send_release.set()
                    pending = fixture.wait_for(inspect, "follow-up admitted while first model response is held", timeout=15,
                        ready=lambda state: any(m["content"].get("text") == "MIDTURN-HI" for m in state["full"]["messages"]))
                    original = next(m for m in pending["full"]["messages"] if m["content"].get("text") == "MIDTURN-HI")
                    assert original["application"] == "pending" and original["turn"] is None, original
                    queued = chrome.frame(master, b"", lambda screen: "MIDTURN-HI" in bubble_texts(master))
                    assert queued.count("MIDTURN-HI") == 1 and not sent_rows(master, "MIDTURN-HI"), queued
                finally:
                    send_release.set()
                    proxy.close()
                first_release.set()
                taken = chrome.frame(master, b"", lambda screen:
                    "FIRST-DONE" in screen and sent_rows(master, "MIDTURN-HI") and "Thinking" in screen, timeout=30)
                assert taken.count("MIDTURN-HI") == 1 and "MIDTURN-HI" not in bubble_texts(master), taken
                applied = inspect()
                matched = next(m for m in applied["full"]["messages"] if m["command_key"] == original["command_key"])
                assert matched["admission"] == original["admission"] and matched["application"] == "applied", matched
                next_release.set()
                done = chrome.frame(master, b"", lambda screen: "SECOND-DONE" in screen, timeout=30)
                assert done.count("MIDTURN-HI") == 1 and "MIDTURN-HI" not in bubble_texts(master), done
                chrome.leave(master, caller)
            finally:
                first_release.set()
                next_release.set()
    print("session chrome: a mid-Thinking submission is queued once, then shown once as a taken Message at both sizes", flush=True)


def pending_second_enter_case():
    first_release, second_release, send_started, send_release = (threading.Event() for _ in range(4))
    first = fixture.sse_answer("held-first", "held-r1", "held-m1", "FIRST-DONE")[0]
    second = fixture.sse_answer("held-second", "held-r2", "held-m2", "SECOND-DONE")[0]
    third = fixture.sse_answer("held-third", "held-r3", "held-m3", "THIRD-DONE")[0]
    with Chrome("rui-held-second-enter.", [(first, first_release), (second, second_release), third]) as chrome:
        session = chrome.session()
        master, caller, _ = chrome.open(session, lambda screen: True)
        proxy = None
        try:
            chrome.frame(master, b"FIRST-QUESTION\r", lambda screen: "Thinking" in screen and "FIRST-QUESTION" in screen)

            def gate_send(_record):
                send_started.set()
                assert send_release.wait(45), "first local submission gate watchdog"
                return True

            proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/message", lambda response: response,
                before_forward=gate_send)
            local = chrome.frame(master, b"ORIGINAL-HELD\r", lambda screen:
                "ORIGINAL-HELD" in bubble_texts(master) and composing(screen, ""))
            fixture.wait_for(send_started.is_set, "original submission reaching the gate", timeout=8)
            assert local.count("ORIGINAL-HELD") == 1 and not sent_rows(master, "ORIGINAL-HELD"), local
            draft = chrome.frame(master, b"NEXT-ONE\nNEXT-TWO", lambda screen: composing_lines(screen, "NEXT-ONE", "NEXT-TWO"))
            assert composing_lines(draft, "NEXT-ONE", "NEXT-TWO"), draft
            refused = chrome.frame(master, b"\r", lambda screen: "Input still pending" in screen and
                composing_lines(screen, "NEXT-ONE", "NEXT-TWO"))
            assert "Ctrl-R retries the original" in refused, refused

            def inspect():
                return json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                    "--session", session, "--profile", "full"))

            before = inspect()
            assert not [m for m in before["full"]["messages"] if m["content"].get("text") in ("ORIGINAL-HELD", "NEXT-ONE\nNEXT-TWO")], before
            assert len(proxy.mutations) == 1, proxy.mutations
            send_release.set()
            admitted = fixture.wait_for(inspect, "original input admitted", timeout=15,
                ready=lambda state: any(m["content"].get("text") == "ORIGINAL-HELD" for m in state["full"]["messages"]))
            original = next(m for m in admitted["full"]["messages"] if m["content"].get("text") == "ORIGINAL-HELD")
            assert original["application"] == "pending" and original["turn"] is None, original
            first_release.set()
            applied_frame = chrome.frame(master, b"", lambda screen: sent_rows(master, "ORIGINAL-HELD") and
                composing_lines(screen, "NEXT-ONE", "NEXT-TWO"), timeout=30)
            assert applied_frame.count("ORIGINAL-HELD") == 1, applied_frame
            applied = inspect()
            matched = next(m for m in applied["full"]["messages"] if m["command_key"] == original["command_key"])
            assert matched["admission"] == original["admission"] and matched["application"] == "applied", matched
            assert not [m for m in applied["full"]["messages"] if m["content"].get("text") == "NEXT-ONE\nNEXT-TWO"], applied
            chrome.frame(master, b"\r", lambda screen: composing(screen, ""))
            final = fixture.wait_for(inspect, "explicit next input admitted", timeout=15,
                ready=lambda state: any(m["content"].get("text") == "NEXT-ONE\nNEXT-TWO" for m in state["full"]["messages"]))
            originals = [m for m in final["full"]["messages"] if m["content"].get("text") == "ORIGINAL-HELD"]
            subsequent = [m for m in final["full"]["messages"] if m["content"].get("text") == "NEXT-ONE\nNEXT-TWO"]
            assert len(originals) == 1 and originals[0]["command_key"] == original["command_key"], final
            assert len(subsequent) == 1 and int(subsequent[0]["admission"]) > int(original["admission"]), final
            assert len(proxy.mutations) == 2, proxy.mutations
            assert json.loads(proxy.mutations[0][1])["key"] == original["command_key"]
            assert json.loads(proxy.mutations[1][1])["key"] == subsequent[0]["command_key"]
            chrome.leave(master, caller)
        finally:
            send_release.set()
            first_release.set()
            second_release.set()
            if proxy is not None:
                proxy.close()
    print("session chrome: a second Enter during capture keeps its exact multiline draft and requires one explicit retry", flush=True)


def stopped_local_input_case():
    for capped in (False, True):
        model_release, read_release, read_started = threading.Event(), threading.Event(), threading.Event()
        busy = fixture.sse_answer("stopped-busy", "stopped-reason", "stopped-message", "BUSY-DONE")[0]
        following = fixture.sse_answer("stopped-next", "stopped-next-reason", "stopped-next-message", "NEXT-DONE")[0]
        with Chrome("rui-stopped-local.", [(busy, model_release), (following, model_release)]) as chrome:
            session = chrome.session()
            run(chrome.home, "session", "send", "--store", chrome.store, "--session", session, input="busy")
            fixture.wait_for(lambda: len(chrome.endpoint.requests) == 1, "first model request held")
            for index in range(20):
                run(chrome.home, "session", "send", "--store", chrome.store, "--session", session,
                    input=f"OLDER-{index:02d} " + "x" * 2200)
            master, caller, _ = chrome.open(session, lambda screen: "OLDER-19" in screen, columns=120, height=36)
            read_started.clear()

            def hold_activity(response):
                if not read_started.is_set():
                    read_started.set()
                    assert read_release.wait(45), "Activity response gate watchdog"
                return response

            proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/activity-page", hold_activity)
            try:
                # The chat reads only when its Session changes, so one more queued Message starts the held read.
                run(chrome.home, "session", "send", "--store", chrome.store, "--session", session,
                    input="OLDER-20 " + "x" * 2200)
                fixture.wait_for(read_started.is_set, "gated Activity response", timeout=8)
                chrome.frame(master, b"LOCAL-EXCLUDED-UNIQUE\r", lambda screen:
                    "LOCAL-EXCLUDED-UNIQUE" in bubble_texts(master) and composing(screen, ""))
                def inspect():
                    return json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                        "--session", session, "--profile", "full"))
                admitted = fixture.wait_for(inspect, "local input admitted", timeout=10,
                    ready=lambda state: any(m["content"].get("text") == "LOCAL-EXCLUDED-UNIQUE" for m in state["full"]["messages"]))
                original = next(m for m in admitted["full"]["messages"] if m["content"].get("text") == "LOCAL-EXCLUDED-UNIQUE")
                assert original["application"] == "pending" and original["turn"] is None, original
                if capped:
                    for index in range(20):
                        run(chrome.home, "session", "send", "--store", chrome.store, "--session", session,
                            input=f"LATER-{index:02d} " + "y" * 2200)
                run(chrome.home, "session", "stop", "--store", chrome.store, "--session", session)
                excluded = fixture.wait_for(inspect, "original excluded by stop", timeout=10,
                    ready=lambda state: any(m["command_key"] == original["command_key"] and m["application"] == "excluded" for m in state["full"]["messages"]))
                stopped = next(m for m in excluded["full"]["messages"] if m["command_key"] == original["command_key"])
                assert stopped["admission"] == original["admission"] and stopped["exclusion"]["code"] == "session_stopped", stopped
                read_release.set()
                frame = chrome.frame(master, b"", lambda screen: "Stopped before it ran" in screen and
                    ("more summaries" in screen if capped else "LOCAL-EXCLUDED-UNIQUE" in screen), timeout=20)
                assert not sent_rows(master, "LOCAL-EXCLUDED-UNIQUE") or frame.count("LOCAL-EXCLUDED-UNIQUE") == 1, frame
                if not capped:
                    assert frame.count("LOCAL-EXCLUDED-UNIQUE") == 1, frame
                chrome.frame(master, b"NEXT-DRAFT-UNIQUE", lambda screen: composing(screen, "NEXT-DRAFT-UNIQUE"))
                chrome.frame(master, b"\r", lambda screen: composing(screen, ""), timeout=15)
                final = fixture.wait_for(inspect, "next input admitted once", timeout=15,
                    ready=lambda state: len([m for m in state["full"]["messages"] if m["content"].get("text") == "NEXT-DRAFT-UNIQUE"]) == 1)
                assert len([m for m in final["full"]["messages"] if m["content"].get("text") == "NEXT-DRAFT-UNIQUE"]) == 1, final
                chrome.leave(master, caller)
            finally:
                read_release.set()
                model_release.set()
                proxy.close()
    print("session chrome: exact stopped local input releases custody, preserves the next draft and admits it once, including bounded stop output", flush=True)


def send_recovery_case():
    with Chrome("rui-chrome-send-recovery.", [fixture.sse_answer("recovered", "r", "m", "RECOVERED-ANSWER")[0]]) as chrome:
        session = chrome.session()
        master, caller, _ = chrome.open(session, lambda screen: True)
        attempts = []

        def drop_first(record):
            attempts.append(record)
            return len(attempts) != 1

        proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/message", lambda response: response,
            before_forward=drop_first)
        try:
            note = "Not confirmed · ctrl+r retries original"
            failed = chrome.frame(master, b"RECOVER-ME\r", lambda screen: note in screen)
            transcript = "\n".join(transcript_rows(failed))
            assert transcript.count("RECOVER-ME") == 1 and "RECOVER-ME" in bubble_texts(master) and transcript.count(note) == 1, failed
            assert transcript.index("RECOVER-ME") < transcript.index(note), failed
            assert note not in footer(failed) and note not in status(failed), failed
            assert "Sending" not in failed and composing(failed, ""), failed
            original = attempts[0]
            key = json.loads(original)["key"]
            record = chrome.home / ".config/rui/requests" / f"{key}.json"
            saved = record.read_bytes()
            assert json.loads(saved)["text"]["value"] == "RECOVER-ME", saved
            chrome.frame(master, b"NEXT-DRAFT", lambda screen: composing(screen, "NEXT-DRAFT"))
            frames = frames_until(master, b"\x12", lambda screen:
                "RECOVERED-ANSWER" in screen and composing(screen, "NEXT-DRAFT") and note not in screen)
            assert attempts == [original, original], attempts
            assert proxy.mutations == [("/v1/message", original), ("/v1/message", original)], proxy.mutations
            assert record.read_bytes() == saved, "recovery changed the original saved Message"
            assert json.loads(run(chrome.home, "request", "inspect", key))["observation"]["status"] == "accepted"
            for frame in frames:
                assert "Sending" not in frame, frame
                assert len(feed_text_rows(frame, "RECOVER-ME")) <= 1, frame
            assert len(sent_rows(master, "RECOVER-ME")) == 1, frames[-1]
            chrome.leave(master, caller)
        finally:
            proxy.close()
    print("session chrome: unconfirmed note stays with its Message; Ctrl-R recovers identical saved bytes/key once without losing the next draft", flush=True)


def assert_plain_panel(master, screen, *, left=None):
    capture = terminal_capture(master)
    frame = capture.frame
    assert frame.text == screen, (frame.text, screen)
    box = composer_box(screen)
    if box is None:
        return

    def pane_cells(index):
        return frame.cells[index][box.column:]

    # The draft is one line, so it is the box's last row; the panel takes the rows above it.
    prompt = box.bottom - 1
    assert prompt > box.top + 1 and box.row(prompt).strip(), ("panel between lifted rule and draft", screen)
    plain = frame.colors(pane_cells(prompt)[-1])[1]
    if left is not None:
        assert footer(screen).split() == left.split() + ["esc"], screen
        for cell in pane_cells(chat_footer_row(screen)):
            # The bottom rule keeps the rule colour; only the footer's text takes the plain style.
            assert cell.data in (HORIZONTAL_RULE, BOX_BOTTOM_RIGHT, " ") or frame.colors(cell)[1] == plain, screen
    backgrounds = set()
    for index in range(box.top + 1, prompt):
        assert not any(char in box.row(index) for char in ("┌┐└┘" + VERTICAL_DIVIDER)), screen
        for cell in pane_cells(index):
            backgrounds.add(frame.colors(cell)[1])
    assert plain in backgrounds and len(backgrounds) <= 2, ("plain panel plus selection bar", backgrounds, screen)


def pages_case():
    release = threading.Event()
    with Chrome("rui-chrome-pages.", []) as chrome:
        session = chrome.session()
        chrome.endpoint.responses += [
            fixture.sse_answer("seed", "r", "m", "SEED-ANSWER")[0],
            (fixture.ResponseSpec(chrome.held_call("Held call", "release"), {}), release),
            fixture.sse_answer("done", "r", "m", "PAGES-DONE")[0],
        ]
        chrome.answered(session, "seed")
        master, caller, _ = chrome.open(session, lambda screen: "SEED-ANSWER" in screen)
        try:
            chrome.frame(master, b"kept draft", lambda screen: composing(screen, "kept draft"))
            status = chat_info_open(master)
            assert "Folder" in status and "Model" in status, status
            assert not any(row.startswith("Browsing") for row in transcript_rows(status)), status
            choice = model_choice_frame(master, b"\x1b[B\x1b[B\x1b[B\r", query="")
            assert "kept draft" in choice, choice
            assert_chat_info_layout(choice, context=True)
            assert_plain_panel(master, choice)
            chrome.frame(master, b"\x1b", lambda screen: not model_choice_shown(screen) and "Copy last answer" in screen)
            chrome.frame(master, b"\x1b[B\rCANCELLED-NAME", lambda screen: "CANCELLED-NAME" in screen)
            chrome.frame(master, b"\x1b", lambda screen: "CANCELLED-NAME" not in screen and "Copy last answer" in screen)
            before_name = json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                                         "--session", session))["session"]["label"]
            chrome.frame(master, b"\rkept-name", lambda screen: "kept-name" in screen)
            refused = chrome.frame(master, b"\x1b[200~\xff\x1b[201~\r",
                                   lambda screen: "text couldn't be entered" in screen)
            assert "kept-name" in refused and "kept draft" in refused, refused
            assert json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                                  "--session", session))["session"]["label"] == before_name
            chrome.frame(master, b"\x01\x0bRecovered rename\r", lambda screen:
                         "Recovered rename" in screen and "saving" not in screen
                         and "text couldn't be entered" not in screen)
            assert json.loads(run(chrome.home, "session", "inspect", "--store", chrome.store,
                                  "--session", session))["session"]["label"] == "Recovered rename"
            returned = chrome.frame(master, b"\x1b", lambda screen:
                                    latest(screen, "SEED-ANSWER") and composing(screen, "kept draft")
                                    and "Copy last answer" not in screen and "esc close" not in screen)
            assert "Copy last answer" not in returned and not model_choice_shown(returned), returned
            assert len(chrome.endpoint.requests) == 1, chrome.endpoint.requests
            chrome.frame(master, b"\x15", lambda screen: composing(screen, ""))
            chrome.frame(master, b"", lambda screen: latest(screen, "SEED-ANSWER"))
            os.write(master, b"HOLD-QUESTION\r")
            release.set()
            chrome.frame(master, b"", lambda screen: "◝ Held call · " in screen)
            working = chat_info_open(master)
            assert footer(working).endswith("esc"), working
            returned = chrome.frame(master, b"\x1b", lambda screen:
                                    "◝ Held call · " in screen and marker(screen) is None
                                    and footer(screen).endswith("▪ stop")
                                    and "esc close" not in screen)
            assert footer(returned).endswith("▪ stop"), returned
            (chrome.workspace / "release").write_text("")
            chrome.frame(master, b"", lambda screen: latest(screen, "PAGES-DONE"), timeout=30)
            chrome.leave(master, caller)
        finally:
            release.set()
            (chrome.workspace / "release").write_text("")
    print("session chrome: chat info has one substituted footer; Esc returns its draft and the live work stop hint; Settings > Keys owns the shortcuts", flush=True)



def info_natural_height_case():
    answer = "\n".join(f"FEED-{index:02d}" for index in range(1, 25))
    with Chrome("rui-chrome-info-height.", [fixture.sse_answer("feed", "r", "m", answer)[0]]) as chrome:
        session = chrome.session()
        run(chrome.home, "session", "configure", "--store", chrome.store, "--session", session,
            "--label", "Natural height")
        chrome.answered(session, "Show the saved feed")
        for width, height in ((140, 40), (46, 30), (46, 18)):
            master, slave = open_pty(width, height)
            chrome.descriptors += [master, slave]
            caller = spawn([str(fixture.RUI), "session", "resume", "--", session],
                env={**os.environ, "HOME": str(chrome.home)}, cwd=str(chrome.workspace),
                stdin=slave, stdout=slave, stderr=subprocess.PIPE)
            chrome.callers.append(caller)
            chrome.frame(master, b"", lambda screen: "FEED-24" in screen and "Opening…" not in screen)
            live = chrome.frame(master, b"kept draft", lambda screen:
                                "FEED-24" in screen and "kept draft" in screen)
            draft_row = next(index for index in range(height) if composer_box(live).row(index) == "kept draft")
            for field, marker in (("Model", "gpt-6-sol"), ("Effort", "low")):
                choice = chrome.frame(master, footer_click(live, marker=marker),
                                      lambda screen, field=field: field in conversation_text(screen)
                                      and "✓" in conversation_text(screen))
                assert "kept draft" in choice and "FEED-24" in choice, choice
                assert "Copy last answer" not in choice and "Permissions" not in choice, choice
                assert composer_line(choice, draft_row) == composer_line(live, draft_row), (live, choice)
                live = chrome.frame(master, b"\x1b", lambda screen:
                                    "✓" not in conversation_text(screen) and "FEED-24" in screen and "kept draft" in screen)
            assert "alt+i info" not in live, live
            # The info chip is the footer's last cell, just inside the bottom rule's closing "─╯".
            columns = [cell_width(live.split("\n")[chat_footer_row(live)].rstrip()) - 3]
            opened = None
            for column in columns:
                opened = chrome.frame(master, footer_click(live, column=column),
                                      lambda screen: "Copy last answer" in screen and footer(screen).endswith("esc") and "unavailable" not in screen)
                assert_chat_info_layout(opened, context=True)
                assert_plain_panel(master, opened, left="Natural height")
                base = chat_info_geometry(opened)
                if height >= 30:
                    assert base["top"] > 0 and any("FEED-" in row for row in base["feed"]), opened
                chrome.frame(master, footer_click(opened, marker="Natural height") + b"\x1b[B\r",
                             lambda screen: "ask first" in screen and "run without asking" in screen)
                clicked = chrome.frame(master, b"\x1b",
                                       lambda screen: "ask first" not in screen and "Copy last answer" in screen)
                chrome.frame(master, b"\x1b[A", lambda screen: "Copy last answer" in screen)
                assert chat_info_geometry(clicked) == base, clicked
                live = chrome.frame(master, b"\x1b", lambda screen:
                                    "Copy last answer" not in screen and "FEED-24" in screen and "kept draft" in screen)
            alt = chat_info_open(master)
            assert chat_info_geometry(alt) == base, (opened, alt)
            choice = model_choice_frame(master, b"\x1b[B\x1b[B\x1b[B\r", query="")
            grown = assert_model_choice(choice, query="")
            if height >= 30:
                expanded = chat_info_geometry(choice)
                growth = len(grown["matches"]) + (grown["more"] is not None)
                assert base["top"] - expanded["top"] == growth, (alt, choice)
                assert expanded["input"] == base["input"] and expanded["footer"] == base["footer"], choice
                assert any("FEED-" in row for row in expanded["feed"]), choice
                filtered = model_choice_frame(master, b"luna", query="luna", more=False)
                shrunk = assert_model_choice(filtered, query="luna", more=False)
                short = chat_info_geometry(filtered)
                assert len(shrunk["matches"]) == 2, filtered
                assert short["top"] - expanded["top"] == growth - 2, (choice, filtered)
                assert short["input"] == base["input"], filtered
            else:
                assert "kept draft" in choice and footer(choice).endswith("esc"), choice
            closed = chrome.frame(master, b"\x1b", lambda screen:
                                  not model_choice_shown(screen) and "Copy last answer" in screen)
            assert chat_info_geometry(closed) == base, closed
            chrome.frame(master, b"\x1b", lambda screen:
                         "Copy last answer" not in screen and "FEED-24" in screen and "kept draft" in screen)
            chrome.leave(master, caller)
        assert len(chrome.endpoint.requests) == 1, chrome.endpoint.requests
    print("session chrome: natural-height info leaves saved feed above; Model grows/shrinks by its rows; model/effort clicks keep feed and draft; the footer and Alt-I share one transition", flush=True)


def approval_glyph_domain():
    with Chrome("rui-chrome-approval-glyph.", []) as chrome:
        session = chrome.session(permission="ask")
        chrome.endpoint.responses.append(fixture.sse_tool_calls("glyph", [
            ("bash", "glyph-call", json.dumps({
                "cmd": "printf done", "description": "Review approval glyph", "timeout_ms": None}))]))
        request = admit(chrome.home, "session", "send", "--session", session, input="Review this")["request"]
        fixture.wait_for(lambda: fixture.observe(chrome.store, request)["state"] == "waiting_for_permission", "pending request")
        for locale, glyph in (("C", "?"), ("C.UTF-8", "●")):
            for width, height in ((140, 40), (46, 30)):
                master, slave = open_pty(width, height)
                chrome.descriptors += [master, slave]
                caller = spawn([str(fixture.RUI), "session", "resume", "--", session],
                    env={**os.environ, "HOME": str(chrome.home), "LC_ALL": locale}, cwd=str(chrome.workspace),
                    stdin=slave, stdout=slave, stderr=subprocess.PIPE)
                chrome.callers.append(caller)
                title = f"{glyph} Review approval glyph"
                shown = chrome.frame(master, b"", lambda screen: title in screen and "Allow once" in screen)
                assert title in shown and ("●" if glyph == "?" else "?") + " Review approval glyph" not in shown, shown
                chrome.detach(master, caller)
    print("session chrome: approval headings match the terminal locale at both widths", flush=True)


def opening_case():
    release = threading.Event()
    long_text = "\n".join(f"LONG line {i:02d}" for i in range(40))
    with Chrome("rui-chrome-opening.", []) as chrome:
        session = chrome.session()
        chrome.endpoint.responses += [
            fixture.sse_answer("long", "r", "m", "LONG-ANSWER")[0],
            (fixture.ResponseSpec(chrome.held_call("Held call", "release"), {}), release),
            fixture.sse_answer("held-after", "r", "m", "HELD-DONE")[0],
        ]
        chrome.answered(session, long_text)
        try:
            admit(chrome.home, "session", "send", "--session", session, input="HOLD-QUESTION")
            fixture.wait_for(lambda: len(chrome.endpoint.requests) >= 2, "held request", timeout=20)
            for index in range(2):
                admit(chrome.home, "session", "send", "--session", session, input=f"WAITING-{index}")
            release.set()
            master, caller, opened = chrome.open(session, lambda screen: "2 · WAITING-1" in screen and "◝ Held call · " in screen)
            # The bubble of a waiting Message is faded text, so its count prefix reads only from the bubble.
            lines, bottom = transcript_rows(opened), feed_end(opened)
            assert faded_text(terminal_capture(master)) == {bottom - 2: "2 · WAITING-1"}, opened
            held = [index for index, line in enumerate(lines[:bottom]) if line.startswith("◝")]
            assert held and lines[held[-1]].startswith("◝ Held call · ") and not any(
                line.strip() for line in lines[held[-1] + 1:bottom - 2]), opened
            assert footer(opened).endswith("▪ stop"), opened
            (chrome.workspace / "release").write_text("")
            chrome.frame(master, b"", lambda screen: latest(screen, "HELD-DONE") and "◌" not in screen, timeout=30)
            chrome.leave(master, caller)
            master, caller, reopened = chrome.open(session, lambda screen: "HELD-DONE" in screen)
            assert "    done" not in reopened, reopened
            folded = chrome.frame(master, b"\x1b[5~\x1b[5~", lambda screen: "┄ 38 more lines" in screen)
            tool = chrome.frame(master, b"\x0f", lambda screen: "    done" in screen)
            assert "Message · 40 lines" not in tool, tool
            chrome.frame(master, b"\x0f", lambda screen: "    done" not in screen)
            chrome.leave(master, caller)
            chrome.endpoint.responses.append(fixture.sse_answer("later-long", "r", "m", "LATER-LONG-ANSWER")[0])
            chrome.answered(session, long_text)
            master, caller, reopened = chrome.open(session, lambda screen: "LATER-LONG-ANSWER" in screen and "┄ 38 more lines" in screen)
            assert "    done" not in reopened, reopened
            whole = chrome.frame(master, b"\x0f", lambda screen: transcript_rows(screen)[0].startswith("Message · 40 lines"))
            assert "LONG line 11" in whole and marker(whole) == "↓", whole
            chrome.frame(master, b"\x1b", lambda screen: "Message · 40 lines" not in screen)
            chrome.leave(master, caller)
            assert folded
        finally:
            release.set()
            (chrome.workspace / "release").write_text("")
    print("session chrome: Host-admitted waiting Messages preserve aggregate and FIFO; Ctrl-O selects the lowest tool or Message, and reopening keeps tools folded", flush=True)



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
                # Opening the picker can request Current even when its cached choices are already visible.
                if current["session"]["revision"] == initial["session"]["revision"]:
                    return response
                statuses.append(current)
                captured.set()
                assert release.wait(15), "Current gate not released"
                return response
            proxy = canonical_fixture.ReplyProxy(chrome.host, "/v1/inspect-session", hold_current)
            try:
                picker = chrome.frame(master, click, lambda frame: "✓" in frame)
                if field == "model":
                    # Enter picks what the filter shows, so wait for the typed filter before picking.
                    chrome.frame(master, b"gpt-5.5", lambda frame: re.search(r"│\s+gpt-5\.5\s+│", frame) is not None)
                os.write(master, b"\x1b[A\r" if field == "effort" else b"\r")
                try:
                    # wait_for drains the terminal: a bare Event wait leaves the TUI's frames unread, and once the PTY
                    # buffer fills (a few KB on macOS) the TUI blocks writing a frame and never reads the keys.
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
                failed = chrome.frame(master, b"\x1b[A\r", lambda frame: "not confirmed" in frame.lower(), timeout=20)
                fixture.wait_for(lambda: len(attempts) == 1, "first original Configure")
                a = json.loads(attempts[0])["key"]
                assert draft_visible(failed), failed
                # The unconfirmed choice reopens as an edit after the notice; Esc before it opens only cancels the pending open.
                settled = chrome.frame(master, b"", lambda frame: "gpt-6.1-terra · high" in frame and "Effort" in conversation_text(frame)
                                       and footer(frame).endswith("enter edit · esc close"))
                closed = chrome.frame(master, b"\x1b", lambda frame: "Effort" not in conversation_text(frame))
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
                    # A card row with nothing in the chat pane beside it ends at the card's edge and is all sidebar.
                    left = split_pane_row(line)[0] or line
                    if label in left:
                        col = left.index(label) + 1
                        return f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m".encode()
                raise AssertionError((label, frame))

            try:
                switched = chrome.frame(master, sidebar_click(second, "other-config"),
                                        lambda frame: composing(frame, "") and "other-config" in frame)
            except AssertionError:
                import subprocess as _sp, sys as _sys
                for _pid in (caller.pid, chrome.host.pid):
                    for _argv in (["ps", "-M", "-o", "pid,stat,wchan,time,command", "-p", str(_pid)], ["sample", str(_pid), "3"]):
                        _out = _sp.run(_argv, capture_output=True, text=True, timeout=60)
                        print(f"DIAG2697 {_argv[0]} {_pid}:\n{_out.stdout}{_out.stderr}", file=_sys.stderr, flush=True)
                raise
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

def main():
    for _ in range(25):
        configure_receipt_case()
    return
    configure_refresh_case()
    configure_receipt_case()
    send_recovery_case()
    activity_case()
    thinking_queue_case()
    pending_second_enter_case()
    stopped_local_input_case()
    pages_case()
    info_natural_height_case()
    approval_glyph_domain()
    opening_case()
