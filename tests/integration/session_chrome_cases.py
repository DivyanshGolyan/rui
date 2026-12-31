from terminal_screen import (ESCAPE, PLACEHOLDER, DIVIDER_GLYPHS, PANE_COLUMN, cell_width, chat_footer_row,
                             composer_box, composer_bounds, composer_line, footer_text, split_pane_row, fence_key)
import contextlib
import json
import os
import re
import shutil
import subprocess
import threading

import model_fixture as fixture
import canonical_fixture
from host_process import WaitTimeout, dispose_all, screen_fixture_root, stop_process
from human_cli_fixture import (
    chat_content_row,
    draining,
    explain_unsettled,
    footer_click,
    conversation_text,
    keyed_frame,
    resize_live,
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

    def __init__(self, prefix, responses, *, proxied=False):
        self.state = screen_fixture_root(prefix)
        self.home = self.state / "home"
        self.home.mkdir(mode=0o700)
        self.store = self.state / "store"
        self.workspace = self.state / "workspace"
        self.workspace.mkdir()
        self.endpoint = fixture.SuccessEndpoint(responses)
        self.endpoint.start()
        self.host = None
        self.callers = []
        self.renderers = {}
        self.descriptors = []
        self.fence = 0
        self.proxied = proxied
        self.proxy = None

    def __enter__(self):
        self.host = fixture.start_host(self.store, f"http://127.0.0.1:{self.endpoint.server_port}/responses")
        run(self.home, "defaults", "configure", "--store", self.store)
        if self.proxied:
            self.proxy = canonical_fixture.ReplyProxy(self.host)
        return self

    def __exit__(self, kind, value, traceback):
        dispose_all(
            *(lambda caller=caller: stop_process(caller, timeout=5) for caller in self.callers),
            *(lambda fd=fd: close_pty(fd) for fd in self.descriptors),
            lambda: self.proxy.close() if self.proxy is not None else None,
            lambda: fixture.stop_host(self.host) if self.host is not None else None,
            self.endpoint.retire,
        )
        if kind is None:
            shutil.rmtree(self.state)

    @contextlib.contextmanager
    def inject(self, route, rewrite, *, before_forward=None, match_record=None):
        gate = self.proxy.arm(route, rewrite, before_forward=before_forward, match_record=match_record)
        try:
            yield gate
        finally:
            self.proxy.disarm()

    def send_while_held(self, master, keys):
        self.fence += 1
        os.write(master, keys + fence_key(self.fence))

    def await_release(self, master):
        capture = terminal_capture(master)
        try:
            fixture.wait_for(draining(master, lambda: capture.settled == self.fence), "chat settled after held read")
        except WaitTimeout as error:
            raise AssertionError(f"{error}; held report: {explain_unsettled(master, capture, self.fence)}") from error

    def session(self, permission="bypass", model="gpt-6-sol"):
        flags = ("--reasoning-effort", "high") if model == "gpt-6.1-terra" else ()
        reply = json.loads(private_chrome_command(self, "session", "configure", "--store", self.store,
            "--connection", "codex", "--model", model, "--permission-mode", permission, *flags))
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
                            cwd=chrome.state, capture_output=True, text=True, input=input, timeout=20)
    assert result.returncode == 0, (arguments, result.stdout, result.stderr)
    return result.stdout


def verify_private_chrome(chrome):
    expected_endpoint = f"providers.codex.endpoint=http://127.0.0.1:{chrome.endpoint.server_port}/responses"
    assert chrome.host.poll() is None and expected_endpoint in chrome.host.args, chrome.host.args
    assert "providers.codex.unauthenticated=true" in chrome.host.args, chrome.host.args
    status = json.loads(private_chrome_command(chrome, "host", "status", "--store", chrome.store))
    assert status["store"] == str(chrome.store), status
    assert len(chrome.endpoint.requests) == 0


def slash_text_case():
    answer = fixture.sse_answer("review", "reason", "message", "REVIEW RECEIVED")[0]
    with Chrome("rui-chrome-slash.", [answer]) as chrome:
        skill = chrome.home / ".agents/skills/review/SKILL.md"
        skill.parent.mkdir(parents=True)
        skill.write_text("---\nname: review\ndescription: Private skill marker\n---\nPrivate skill body\n")
        (chrome.workspace / "AGENTS.md").write_text("Private project marker")
        session = chrome.session()
        master, caller, opened = chrome.open(session, lambda frame: "gpt-6-sol" in frame, columns=120)
        assert str(chrome.workspace) not in opened, opened
        directory = chrome.home / ".config/rui/requests"
        before = set(directory.glob("*.json"))
        menu = chrome.settled(master, b"/re")
        assert "/reload-tools" in menu and "/rename" in menu, menu
        assert "/review" not in menu and "/reload-skills" not in menu and "Private skill" not in menu, menu
        chrome.frame(master, b"load-skills\r", lambda frame: "/reload-skills is no longer available." in frame)
        assert set(directory.glob("*.json")) == before and not chrome.endpoint.requests
        draft = chrome.settled(master, b"\x15/review")
        assert composing(draft, "/review") and "Private skill" not in draft, draft
        chrome.frame(master, b"\r", lambda frame: "REVIEW RECEIVED" in frame)
        chrome.leave(master, caller)
        record, = set(directory.glob("*.json")) - before
        captured = json.loads(record.read_text())
        assert captured["kind"] == "message" and captured["session"] == session, captured
        assert captured["text"] == {"state": "value", "value": "/review"}, captured
        body, = chrome.endpoint.requests
        request = json.loads(body)
        assert [item["content"] for item in request["input"] if item.get("role") == "user"] == [
            [{"type": "input_text", "text": "/review"}]], request
        assert not any(marker in body for marker in (b"Private skill", b"Private project", bytes(chrome.workspace))), request
    print("session chrome: retired reload stays local and /review sends exactly one plain Message", flush=True)


def configure_refresh_case():
    for field in ("effort", "model"):
        release = threading.Event()
        captured = threading.Event()
        statuses = []
        with Chrome("rui-chrome-configure-refresh.", [fixture.sse_answer("r", "q", "m", "DONE")[0]], proxied=True) as chrome:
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
            with chrome.inject("/v1/inspect-session", hold_current) as proxy:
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
            chrome.frame(master, b"", lambda frame: f"{expected_model} · {expected_effort}" in frame)
            chrome.leave(master, caller)
    print("session chrome: a pending Current refresh does not display stale settings for a send", flush=True)


def sidebar_point(frame, label):
    for row, line in enumerate(frame.splitlines(), 1):
        left = split_pane_row(line)[0] or line
        if label in left:
            return cell_width(left[:left.index(label)]), row - 1
    raise AssertionError((label, frame))


def sidebar_click(frame, label, *, ctrl=False):
    col, row = sidebar_point(frame, label)
    button = 16 if ctrl else 0
    return f"\x1b[<{button};{col+1};{row+1}M\x1b[<{button};{col+1};{row+1}m".encode()


def sidebar_switch_case():
    chats = (("alpha", "FIRST 東京 BODY"), ("beta", "SECOND BODY"), ("gamma", "THIRD BODY"))
    replies = [fixture.sse_answer(label, "reason-" + label, "message-" + label, body)[0] for label, body in chats]
    with Chrome("rui-switch.", replies, proxied=True) as chrome:
        verify_private_chrome(chrome)
        sessions = {}
        for label, _ in chats:
            session = sessions[label] = chrome.session()
            args = ("--store", chrome.store, "--session", session)
            private_chrome_command(chrome, "session", "configure", *args, "--label", label)
            private_chrome_command(chrome, "session", "send", *args, input="seed")
            fixture.wait_for(lambda: json.loads(private_chrome_command(chrome, "session", "inspect", *args))
                             ["work"]["state"]["kind"] == "finished", "seeded Session finished")
        master, caller, screen = chrome.open(sessions["alpha"], lambda frame:
            chats[0][1] in frame and all(label in frame for label, _ in chats), columns=120)
        draft = chrome.frame(master, b"saved draft", lambda frame: composing(frame, "saved draft"))
        captured, release = threading.Event(), threading.Event()

        def hold_destination(record):
            if sessions["beta"].encode() not in record:
                return True
            captured.set()
            release.wait(30)
            return False

        def visible(frame):
            assert "Chat still opening." not in frame, "sidebar switch showed the full overview"
            bodies = [label for label, body in chats if body in frame]
            assert len(bodies) == 1, "sidebar switch cleared or mixed conversations"
            assert "LEAK" not in frame and "PASTED" not in frame, "input reached a hidden composer"
            return bodies[0]

        capture = terminal_capture(master)

        def point(action, label, **kwargs):
            return capture.mouse(action, *sidebar_point(capture.completed, label), **kwargs)

        def gesture(keys):
            chrome.send_while_held(master, keys)
            chrome.await_release(master)

        for route in ("/v1/inspect-session", "/v1/activity-page"):
            gesture(point("move", "beta"))
            current = capture.frame.colors(capture.style("alpha"))
            captured.clear()
            release.clear()
            with chrome.inject(route, lambda response: response, before_forward=hold_destination) as proxy:
                try:
                    capture.listener = lambda frame, *_: visible(frame)
                    chrome.send_while_held(master, sidebar_click(draft, "beta"))
                    fixture.wait_for(draining(master, captured.is_set), "pending beta read")
                    assert visible(capture.completed) == "alpha"
                    assert capture.frame.colors(capture.style("alpha")) == current, "the held chat lost its current row"
                    stale = b"\x1b[<0;78;23M\x1b[<0;78;23mLEAK\x1b[200~PASTED\x1b[201~\r"
                    chrome.frame(master, stale, lambda frame:
                        visible(frame) == "alpha" and "Input ignored while opening chat." in frame)
                    latest = sidebar_click(draft, "gamma")

                    def arrived(frame):
                        active = visible(frame)
                        assert active != "beta", "an obsolete choice replaced the visible conversation"
                        return active == "gamma"
                    switched = chrome.frame(master, latest, arrived)
                    assert composing(switched, "") and not proxy.mutations
                finally:
                    release.set()
            chrome.await_release(master)
            draft = chrome.frame(master, sidebar_click(switched, "alpha"), lambda frame: visible(frame) == "alpha")
            assert composing(draft, "saved draft")
        gesture(point("move", "beta"))
        gesture(point("press", "beta"))
        gesture(b"x")
        gesture(point("release", "beta"))
        assert visible(capture.completed) == "alpha" and composing(capture.completed, "saved draftx")
        gesture(b"\x7f")
        gesture(point("move", "beta"))
        kept = capture.frame.colors(capture.style("alpha"))

        def still_composing(frame, *_):
            assert visible(frame) == "alpha" and composing(frame, "saved draft")
            assert capture.frame.visible, "sidebar gesture took the composer caret"
            assert capture.frame.colors(capture.style("alpha")) == kept, "sidebar gesture flashed the previous row"

        capture.listener = still_composing
        try:
            gesture(point("press", "beta"))
            gesture(point("release", "gamma"))
            gesture(point("press", "beta"))
            gesture(point("move", "gamma", pressed=True))
            gesture(point("release", "beta"))
            gesture(point("press", "beta"))
            still_composing(capture.completed)
        finally:
            capture.listener = None
        beta = chrome.frame(master, point("release", "beta"), lambda frame: visible(frame) == "beta")
        assert "Input ignored" not in beta
        chrome.frame(master, b"other draft", lambda frame: composing(frame, "other draft"))
        chrome.frame(master, sidebar_click(beta, "alpha"), lambda frame: visible(frame) == "alpha")

        def cancel_switch(route, keys, *, rapid, from_list):
            captured.clear()
            release.clear()
            replacing = threading.Event()

            def hold_both(record):
                if sessions["gamma"].encode() in record:
                    replacing.set()
                    release.wait(30)
                    return False
                return hold_destination(record)

            with chrome.inject(route, lambda response: response, before_forward=hold_both) as proxy:
                try:
                    capture.listener = lambda frame, *_: visible(frame)
                    chrome.send_while_held(master, keys)
                    fixture.wait_for(draining(master, captured.is_set), "pending beta before Escape")
                    if rapid:
                        chrome.send_while_held(master, sidebar_click(capture.completed, "gamma"))
                        fixture.wait_for(draining(master, replacing.is_set), "pending gamma before Escape")
                    if from_list:
                        assert "A Archive" in capture.completed, "opening a chat discarded the selection before it arrived"
                    chrome.frame(master, ESCAPE, lambda frame:
                        visible(frame) == "alpha" and composing(frame, "saved draft") and capture.frame.visible != from_list)
                finally:
                    release.set()
            chrome.await_release(master)
            assert visible(capture.completed) == "alpha" and capture.frame.visible != from_list

        for route in ("/v1/inspect-session", "/v1/activity-page"):
            for rapid in (False, True):
                cancel_switch(route, sidebar_click(capture.completed, "beta"), rapid=rapid, from_list=False)

        gesture(sidebar_click(capture.completed, "beta", ctrl=True))
        assert "A Archive" in capture.completed and not capture.frame.visible
        marked = capture.frame.colors(capture.style("beta"))
        for rapid in (False, True):
            keys = sidebar_click(capture.completed, "beta") if rapid else b"\r"
            cancel_switch("/v1/activity-page", keys, rapid=rapid, from_list=True)
            assert capture.frame.colors(capture.style("beta")) == marked
            gesture(b" ")
            assert "A Archive" not in capture.completed and composing(capture.completed, "saved draft")
            gesture(b" ")
            assert "A Archive" in capture.completed
        beta = chrome.frame(master, sidebar_click(capture.completed, "beta"), lambda frame: visible(frame) == "beta")
        assert composing(beta, "other draft") and "A Archive" not in beta
        chrome.leave(master, caller)


def search_landing_case():
    needle = "historicalneedle"

    def result_visible(frame):
        return frame.count(needle) >= 2 and f"Assistant · {needle}" not in frame

    messages = [needle, *(f"recent{i}" for i in range(10)), "sourcebody"]
    replies = [fixture.sse_answer(text, "reason-" + text, "message-" + text, text)[0] for text in messages]
    with Chrome("rui-landing.", replies, proxied=True) as chrome:
        verify_private_chrome(chrome)
        target, source = chrome.session(), chrome.session()
        for index, text in enumerate(messages):
            session = source if text == "sourcebody" else target
            args = ("--store", chrome.store, "--session", session)
            private_chrome_command(chrome, "session", "send", *args, input=f"turn {index}")
            fixture.wait_for(lambda: json.loads(private_chrome_command(chrome, "session", "inspect", *args))
                             ["work"]["state"]["kind"] == "finished", "search fixture finished")

        def search(master):
            with chrome.inject("/v1/session-search", lambda response: response, match_record={"query": needle}) as proxy:
                chrome.frame(master, b"\x13" + needle.encode(), result_visible)
            _, response = proxy.exchanges[-1]
            hit, = json.loads(response.split(b"\r\n\r\n", 1)[1])["hits"]
            assert hit["session"] == target and hit["kind"] == "assistant" and hit["snippet"] == needle, hit
            return {field: hit[field] for field in ("session", "position", "ordinal")}

        reveal, confirmation = "/v1/activity-content", "/v1/inspect-session"
        captured, release = threading.Event(), threading.Event()

        def hold_reply(response):
            captured.set()
            assert release.wait(30), "historical selection not released"
            return response

        panes = []
        def observe(frame, *_):
            panes.append("\n".join(row[PANE_COLUMN:] for row in frame.splitlines()))

        master, caller, _ = chrome.open(source, lambda frame: "sourcebody" in frame, columns=130, height=28)
        selected = search(master)
        with chrome.inject(reveal, hold_reply, match_record=selected):
            try:
                capture = terminal_capture(master)
                capture.listener = observe
                chrome.send_while_held(master, b"\r")
                fixture.wait_for(draining(master, captured.is_set), "historical reveal requested")
                observe(capture.completed)
                assert "sourcebody" in panes[-1], "source chat disappeared while the hit was held"
                release.set()
                fixture.wait_for(draining(master, lambda: needle in panes[-1]), "requested hit visible in chat")
                chrome.await_release(master)
                assert all(("sourcebody" in pane) != (needle in pane) and "recent9" not in pane for pane in panes), \
                    "search exposed an empty or unrelated page before the requested hit"
            finally:
                release.set()
        chrome.leave(master, caller)

        for origin, cancel, route in ((source, True, confirmation), (source, True, reveal),
                                      (target, True, reveal), (target, False, reveal)):
            body = "sourcebody" if origin == source else "recent9"
            master, caller, _ = chrome.open(origin, lambda frame: body in frame, columns=75, height=28)
            chrome.frame(master, b"LEFT", lambda frame: composing(frame, "LEFT"))
            selected = search(master)
            captured.clear()
            release.clear()
            request = {"session": target} if route == confirmation else selected
            with chrome.inject(route, hold_reply, match_record=request) as proxy:
                try:
                    capture = terminal_capture(master)
                    frames = []
                    capture.listener = lambda frame, *_: frames.append(frame)
                    chrome.send_while_held(master, b"\r")
                    fixture.wait_for(draining(master, captured.is_set), "compact historical selection held")
                    chrome.send_while_held(master, b"IGNORED" if cancel else b"\x1b[200~")
                    fixture.wait_for(draining(master, lambda: "Input ignored" in capture.completed or "recent9" in capture.completed), "pending input notice")
                    assert frames and all(result_visible(frame) and "recent9" not in frame for frame in frames), \
                        "compact reveal exposed the old viewport before the hit"
                    if cancel:
                        chrome.send_while_held(master, ESCAPE)
                        fixture.wait_for(draining(master, lambda: capture.frame.visible and "Input ignored" not in capture.completed),
                                         "Search regained the caret")
                    release.set()
                    if not cancel:
                        chrome.send_while_held(master, b"PASTED\x1b[201~")
                    chrome.await_release(master)
                    assert not proxy.mutations and all("IGNORED" not in frame and "PASTED" not in frame for frame in frames)
                    if origin == source:
                        chrome.frame(master, b"EDIT", lambda frame: needle + "EDIT" in frame)
                        assert capture.frame.visible, "restored Search must own the terminal cursor"
                    elif cancel:
                        assert all(result_visible(frame) for frame in frames)
                        restored = chrome.frame(master, ESCAPE, lambda frame: composing(frame, "LEFT"))
                        assert "recent9" in restored and needle not in restored
                    else:
                        assert needle in capture.completed and composing(capture.completed, "LEFT")
                    if origin == target:
                        chrome.frame(master, b"OK", lambda frame: composing(frame, "LEFTOK"))
                finally:
                    release.set()
            chrome.leave(master, caller)


def compact_navigation_case():
    replies = [fixture.sse_answer(label, "reason-" + label, "message-" + label, label + " body")[0]
               for label in ("alpha", "beta")]
    with Chrome("rui-compact.", replies, proxied=True) as chrome:
        verify_private_chrome(chrome)
        sessions = {}
        for label in ("alpha", "beta"):
            session = sessions[label] = chrome.session()
            args = ("--store", chrome.store, "--session", session)
            private_chrome_command(chrome, "session", "configure", *args, "--label", label)
            private_chrome_command(chrome, "session", "send", *args, input="seed")
            fixture.wait_for(lambda: json.loads(private_chrome_command(chrome, "session", "inspect", *args))
                             ["work"]["state"]["kind"] == "finished", "compact fixture finished")
        master, caller, _ = chrome.open(sessions["alpha"], lambda frame: "alpha body" in frame, columns=75, height=28)
        listing = chrome.frame(master, ESCAPE, lambda frame: "Archived" in frame and "beta" in frame)
        captured, release = threading.Event(), threading.Event()

        def hold(record):
            if sessions["beta"].encode() not in record:
                return True
            captured.set()
            return release.wait(30)

        with chrome.inject("/v1/activity-page", lambda response: response, before_forward=hold) as proxy:
            try:
                frames = []
                capture = terminal_capture(master)
                capture.listener = lambda frame, *_: frames.append(frame)
                click = sidebar_click(listing, "beta")
                chrome.send_while_held(master, click)
                fixture.wait_for(draining(master, captured.is_set), "compact Activity held")
                chrome.send_while_held(master, click + b"blocked")
                fixture.wait_for(draining(master, lambda: "Input ignored" in capture.completed or "Opening…" in capture.completed),
                                 "input during repeated selection")
                assert all("Search" in frame and "New" in frame and "Archived" in frame for frame in frames), \
                    "compact chat selection replaced or rearranged list controls"
                release.set()
                destination = chrome.frame(master, b"", lambda frame: "beta body" in frame and composing(frame, ""))
                chrome.await_release(master)
                assert "Chat still opening." not in destination and "Input ignored" not in destination, "stale opening notice"
                assert not proxy.mutations
            finally:
                release.set()
        chrome.leave(master, caller)


def configure_receipt_case():
    def draft_visible(frame):
        box = composer_box(frame)
        return box is not None and "next draft" in box.rows
    for b_unknown in (False, True):
        responses = [fixture.sse_answer("seed-a", "r1", "m1", "SEED A")[0],
                     fixture.sse_answer("seed-b", "r2", "m2", "SEED B")[0]]
        with Chrome("rui-chrome-configure-receipt.", responses, proxied=True) as chrome:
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
            with chrome.inject("/v1/configure", lambda response: response, before_forward=forward) as proxy:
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
            output = bytearray()
            settled_frame(master, mouse("move", col, row), output=output)
            assert b"\x1b]22;ew-resize\x1b\\" in output, (col, output)
            chrome.settled(master, mouse("press", col, row))
            for distance in (delta // 2, delta):
                screen = chrome.settled(master, mouse("move", col + distance, row, pressed=True))
                assert border(screen) == start + distance, (col, distance, screen)
            screen = chrome.settled(master, mouse("release", col + delta, row))
            assert border(screen) == start + delta, screen
            print(f"sidebar resize: hover ew-resize at {col}, border {start} -> {border(screen)}", flush=True)
        chrome.leave(master, caller)


def peer_disclosure_case():
    with Chrome("rui-peer-disclosure.", []) as chrome:
        verify_private_chrome(chrome)
        sender, receiver = chrome.session(), chrome.session()
        private_chrome_command(chrome, "session", "configure", "--store", chrome.store,
                               "--session", sender, "--label", "Courier")
        heading = "Received message from Courier"
        body = "Inspect the widget."
        message = {"id": receiver, "text": "**Inspect** the widget."}
        chrome.endpoint.responses.extend([
            fixture.sse_tool_calls("relay", [("message_agent", "deliver", json.dumps(message))]),
            *(fixture.sse_answer(name, name + "-reason", name + "-answer", "Acknowledged.")[0]
              for name in ("first", "second")),
        ])
        master, caller, _ = chrome.open(receiver, lambda frame: "gpt-6-sol" in frame, columns=80)
        private_chrome_command(chrome, "session", "send", "--store", chrome.store,
                               "--session", sender, input="Deliver this task")

        def received(frame):
            return heading in frame and "Acknowledged." in frame

        live = chrome.frame(master, b"", received)
        assert "widget" not in live, live
        chrome.leave(master, caller)
        master, caller, initial = chrome.open(receiver, received, columns=46, height=30)
        assert "widget" not in initial, initial
        chrome.settled(master, b"\x1b[Z")
        chrome.settled(master, b"\x1b[A")
        opened = chrome.settled(master, b"\r")
        assert opened.count(body) == 1 and "**Inspect**" not in opened, opened
        resize_live(master, 140, 40)
        wide = chrome.frame(master, b"", lambda frame: len(rows(frame)) == 40 and body in frame)
        assert f"Received message from {sender}" in wide and wide.count(body) == 1, wide
        chrome.endpoint.responses.append(fixture.sse_answer("refresh", "reason", "reply", "Updated.")[0])
        private_chrome_command(chrome, "session", "send", "--store", chrome.store,
                               "--session", receiver, input="Check status")
        refreshed = chrome.frame(master, b"", lambda frame: "Updated." in frame)
        assert refreshed.count(body) == 1 and "Check status" in refreshed, refreshed

        def click(frame, marker, text):
            row, = [index for index, line in enumerate(rows(frame)) if marker in line]
            line = rows(frame)[row]
            col = cell_width(line[:line.index(text)])
            mouse = terminal_capture(master).mouse
            return mouse("press", col, row) + mouse("release", col, row)

        closed = chrome.settled(master, click(refreshed, heading, "Received"))
        assert heading in closed and "widget" not in closed, closed
        linked = chrome.frame(master, click(closed, heading, "Courier"),
                              lambda frame: "Deliver this task" in frame and "→ Messaged" in frame)
        assert heading not in linked and "widget" not in linked, linked
        details = chrome.settled(master, click(linked, "→ Messaged", "Messaged"))
        assert message["text"] in details and "Input" in details and "Output" in details, details
        collapsed = chrome.settled(master, click(details, "→ Messaged", "Messaged"))
        assert "→ Messaged" in collapsed and "widget" not in collapsed, collapsed
        chrome.leave(master, caller)
    print("peer disclosure: live and initial, keyboard, resize, refresh, mouse and sender link", flush=True)


def main():
    slash_text_case()
    peer_disclosure_case()
    sidebar_switch_case()
    search_landing_case()
    compact_navigation_case()
    sidebar_resize_case()
    configure_refresh_case()
    configure_receipt_case()
