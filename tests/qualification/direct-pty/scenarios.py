import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import threading

from driver import DirectPty, defer_signals
from host_process import canonical_fixture_root, dispose_all
import model_fixture as model
import codex_fixture as codex
from canonical_fixture import ReplyProxy
from human_cli_fixture import conversation_text, info_click
from terminal_screen import chat_footer_row, composer_box, composer_line, composer_shown, footer_text


def assert_submitted(requests, expected):
    actual = [next(item["content"][0]["text"] for item in reversed(json.loads(body)["input"])
                   if item.get("role") == "user") for body in requests]
    assert actual == expected, ("exact submitted Message bytes", actual, expected)


class Fixture:
    def __init__(self, binary, output):
        self.binary, self.output = str(binary), pathlib.Path(output)
        self.root = None
        self.env = dict(os.environ)
        model.RUI = pathlib.Path(binary)
        self.host = self.endpoint = self.thread = self.proxy = self.tty = None
        self.gates = []

    def start(self):
        with defer_signals():
            self.root = canonical_fixture_root(tempfile.mkdtemp(prefix="td4-"))
            self.home, self.store = self.root / "h", self.root / "s"
            self.home.mkdir(mode=0o700)
            self.env.update(HOME=str(self.home), TERM="xterm-256color")
            os.environ.update(HOME=str(self.home))
        with defer_signals():
            self.endpoint = model.SuccessEndpoint([])
        self.thread = threading.Thread(target=self.endpoint.serve_forever)
        with defer_signals():
            self.thread.start()
        with defer_signals():
            self.host = model.start_host(self.store, f"http://127.0.0.1:{self.endpoint.server_port}/responses")
        (self.output / "ownership.json").write_text(json.dumps({"root": str(self.root), "host_pid": self.host.pid}))
        result = subprocess.run([self.binary, "session", "configure", "--store", str(self.store),
            "--workspace", str(self.root), "--connection", "codex", "--model", "gpt-6-luna"],
            env=self.env, capture_output=True, timeout=20)
        assert result.returncode == 0, ("configuration setup", result.stdout, result.stderr)
        configuration = json.loads(result.stdout)
        assert configuration["answer"]["status"] == "accepted", configuration
        self.session = configuration["context"]["session"]
        assert len(self.session) == 6 and all(c in "0123456789abcdefghjkmnpqrstvwxyz" for c in self.session), configuration
        assert configuration["answer"]["created"] is True, configuration
        codex.credentials(self.home / ".config/rui/codex.json")
        self.capture_baseline = set((self.home / ".config/rui/requests").glob("*.json"))

    def answer(self, marker, gate=None, *, text=None):
        payload = model.sse_answer(marker, marker + "-reason", marker + "-message", marker if text is None else text)[0]
        self.endpoint.responses.append(payload if gate is None else (payload, gate))
        if gate is not None:
            self.gates.append(gate)

    def terminal(self):
        with defer_signals():
            self.tty = DirectPty([self.binary, "session", "resume", "--store", str(self.store), "--", self.session],
                                 env=self.env, cwd=self.root, output=self.output)
        self.tty.draft("", 0)
        return self.tty

    def save(self):
        if self.endpoint is not None:
            (self.output / "requests.json").write_text(json.dumps(
                [json.loads(body) for body in self.endpoint.requests], ensure_ascii=False, indent=2))
        if self.proxy is not None:
            (self.output / "message-exchanges.json").write_text(json.dumps(
                [{"request_hex": body.hex(), "reply_hex": reply.hex()} for body, reply in self.proxy.exchanges],
                indent=2))
        if self.tty is not None:
            (self.output / "screen.txt").write_text(self.tty.screen.completed)

    def close(self):
        dispose_all(*(gate.set for gate in self.gates),
            lambda: self.tty.close() if self.tty is not None else None,
            self.save,
            lambda: self.proxy.close() if self.proxy is not None else None,
            lambda: model.stop_host(self.host) if self.host is not None else None,
            lambda: self.endpoint.shutdown() if self.thread is not None and self.thread.ident is not None else None,
            lambda: self.endpoint.server_close() if self.endpoint is not None else None,
            lambda: self.thread.join(timeout=5) if self.thread is not None and self.thread.ident is not None else None,
            self.retired)

    def retired(self):
        assert self.host is None or self.host.poll() is not None, "owned Host survived disposal"
        assert self.tty is None or self.tty.process is None or self.tty.process.poll() is not None, "owned caller survived disposal"
        assert self.thread is None or not self.thread.is_alive(), "provider thread survived disposal"
        if self.root is not None:
            shutil.rmtree(self.root)
        (self.output / "cleanup.json").write_text(json.dumps({"host_reaped": True,
            "caller_reaped": True, "provider_joined": True, "private_root_removed": True}))

    def __enter__(self):
        try:
            self.start()
        except BaseException:
            self.close()
            raise
        return self

    def __exit__(self, *exception):
        self.close()


def chunks(tty, vector):
    for chunk in vector:
        tty.pause(chunk.get("delay_before", 0))
        if "resize" in chunk:
            tty.resize(*chunk["resize"])
        else:
            tty.send(bytes.fromhex(chunk["hex"]))


def leave(tty):
    tty.send(b"\x03")
    tty.finish()


def escaped_overview(tty, conversation):
    tty.wait(lambda: all(marker in tty.screen.completed for marker in
                         ("Chats  Archived", conversation, "Settings")),
             label="overview after expired standalone Esc")
    assert "What shall we work on?" not in tty.screen.completed, ("overview has an editor", tty.screen.completed)
    assert not composer_shown(tty.screen.completed), ("overview has a composer", tty.screen.completed)


def editor(fixture, row):
    expected = []
    if "reopen_draft" in row:
        fixture.answer("TD4 saved conversation answer")
    fixture.answer("TD4 exact answer")
    tty = fixture.terminal()
    if "reopen_draft" in row:
        tty.send(b"TD4 saved conversation\r")
        tty.marker("TD4 saved conversation answer")
        tty.draft("", 0)
        expected.append("TD4 saved conversation")
        assert_submitted(fixture.endpoint.requests, list(expected))
    chunks(tty, row["chunks"])
    if "esc_notice" in row:
        tty.marker(row["esc_notice"])
        chunks(tty, row["leave_chunks"])
    if "reopen_draft" in row:
        escaped_overview(tty, "TD4 saved conversation")
        tty.send(b"\x1b[H\x1b[B\x1b[B\r")
        tty.draft(row["reopen_draft"], row.get("reopen_caret", len(row["reopen_draft"])))
        chunks(tty, row["submit_chunks"])
    tty.marker("TD4 exact answer")
    tty.draft("", 0)
    expected.append(row["expected"])
    assert_submitted(fixture.endpoint.requests, list(expected))
    leave(tty)
    assert_submitted(fixture.endpoint.requests, list(expected))


def rejection(fixture, row):
    fixture.answer("TD4 valid after rejection")
    tty = fixture.terminal()
    chunks(tty, row["chunks"])
    tty.marker("Input rejected; nothing sent.")
    assert fixture.endpoint.requests == [], "rejected input reached provider"
    assert set((fixture.home / ".config/rui/requests").glob("*.json")) == fixture.capture_baseline, "rejected input captured intent"
    tty.send(b"valid\r")
    tty.marker("TD4 valid after rejection")
    assert_submitted(fixture.endpoint.requests, ["valid"])
    leave(tty)


def feed_text(screen):
    """The conversation above the composer box. The box's top rule carries the chat name, which a new chat takes from
    its first Message, so counting a Message across the whole frame would also count that name."""
    box = composer_box(screen)
    rows = screen.split("\n")
    return conversation_text("\n".join(rows[:box.top] if box is not None else rows))


def recovery(fixture, row):
    release = threading.Event()
    fixture.answer("TD4 original answer", release)
    fixture.answer("TD4 next answer")
    with defer_signals():
        fixture.proxy = ReplyProxy(fixture.host, "/v1/message",
            lambda response: b"" if len(fixture.proxy.exchanges) == 1 else response)
    tty = fixture.terminal()
    tty.send("original éZ\r".encode())
    note = "Not confirmed · ctrl+r retries original"
    tty.wait(lambda: note in feed_text(tty.screen.completed)
        and feed_text(tty.screen.completed).count("original éZ") == 1,
        label="unconfirmed note attached to the original optimistic Message")
    failed = tty.screen.completed
    transcript = feed_text(failed)
    assert transcript.count(note) == 1 and transcript.index("original éZ") < transcript.index(note), failed
    assert "Sending" not in failed and "! Not confirmed" not in failed, failed
    assert note not in "\n".join(composer_line(failed, index)
        for index in range(chat_footer_row(failed), len(failed.split("\n")))), failed
    assert len(fixture.proxy.exchanges) == 1, "original not transmitted exactly once"
    original = fixture.proxy.exchanges[0][0]
    original_request = json.loads(original)
    assert original_request["text"]["value"] == "original éZ", "wrong original capture"
    record = fixture.home / ".config/rui/requests" / f"{original_request['key']}.json"
    assert record.read_bytes() == original, "saved original differs from transmitted Message"
    tty.send("next café!\x1b[D\x1b[DX".encode())
    tty.draft("next cafXé!", 9)
    release.set()
    tty.marker("TD4 original answer")
    chunks(tty, row["chunks"])
    tty.wait(lambda: len(fixture.proxy.exchanges) == 2
        and feed_text(tty.screen.completed).count("original éZ") == 1
        and "Not confirmed" not in tty.screen.completed
        and "ctrl+r retries original" not in tty.screen.completed,
        label="original Message recovered once with its failure note cleared")
    assert "Original confirmed" not in tty.screen.completed and "Sending" not in tty.screen.completed, tty.screen.completed
    assert len(fixture.proxy.exchanges) == 2, "recovery did not replay exactly once"
    assert fixture.proxy.exchanges[1][0] == original, "recovery changed original key or bytes"
    assert record.read_bytes() == original, "recovery changed the saved original Message"
    tty.draft("next cafXé!", 9)
    tty.send(b"Y\r")
    tty.marker("TD4 next answer")
    assert len(fixture.proxy.exchanges) == 3, "next Enter did not create exactly one new intent"
    next_request = json.loads(fixture.proxy.exchanges[2][0])
    assert next_request["text"]["value"] == "next cafXYé!", next_request
    assert next_request["key"] != json.loads(original)["key"], "next draft reused original key"
    assert_submitted(fixture.endpoint.requests, ["original éZ", "next cafXYé!"])
    leave(tty)


HISTORY_LINES = 100
# The navigation chat's feed, row by row: the answer's history lines, its last line, then the blank row under the last
# answer where a click reveals its time (#2730). A view is a window of feed_rows consecutive rows of it.
HISTORY_FEED = [f"History line {number:03d}" for number in range(HISTORY_LINES)] + ["TD4 history end", ""]
# The way back to the end sits centred on the composer's top edge (#2585 follow-up), so it reserves no feed row.
NAVIGATION_MARKER = re.compile(r"─ ↓( \d+ new)? ─")


def navigation_rows(screen):
    box = composer_box(screen)
    assert box is not None and box.boxed and box.top > 1, ("navigation composer", screen)
    return box.top


def navigation_top(feed_rows, back):
    """The feed row at the top of the view, `back` pages and lines above the live view."""
    return len(HISTORY_FEED) - feed_rows - back["pages"] * max(1, feed_rows // 2) - back["lines"]


def navigation_browsing(screen):
    return any(NAVIGATION_MARKER.search(line) for line in screen.splitlines())


def assert_navigation_history(screen, top, browsing, feed_rows):
    assert navigation_rows(screen) == feed_rows, ("navigation feed capacity changed", screen)
    window = HISTORY_FEED[top:top + feed_rows]
    expected = [line for line in window if line.startswith("History line")]
    lines = screen.splitlines()
    actual = [found.group(0) for found in (re.match(r"History line \d{3}", line.strip()) for line in lines) if found]
    assert actual == expected, ("navigation history anchor/distance", actual, expected)
    marked = [number for number, line in enumerate(lines) if NAVIGATION_MARKER.search(line)]
    assert len(marked) == (1 if browsing else 0), ("navigation marker", marked)
    assert not browsing or (NAVIGATION_MARKER.search(lines[marked[0]]).group(1) is None and marked[0] == feed_rows
                            and window[-1] in lines[marked[0] - 1]), \
        ("navigation marker row", lines[marked[0]], lines[marked[0] - 1], window[-1])


def chat_info_ready(tty, folder):
    fields = ("Effort", "Permissions", "Allowed tools", "Folder", "Model")
    actions = ("Rename", "Archive", "Copy last answer")
    def ready():
        box = composer_box(tty.screen.completed)
        return box is not None and re.fullmatch(r"Chat +esc", footer_text(tty.screen.completed)) and all(
            any(row.strip().startswith(label) and "unavailable" not in row for row in box.rows) for label in fields) and all(
                any(action in row for row in box.rows) for action in actions)
    tty.wait(ready, label="chat info fields and footer")
    lines = tty.screen.completed.split("\n")
    assert [index for index, line in enumerate(lines) if re.search(r"Chat[ ─]+esc", line)] == [chat_footer_row(tty.screen.completed)], \
        ("single bottom info footer", tty.screen.completed)
    rows = composer_box(tty.screen.completed).rows
    value = next(row.split("Folder", 1)[1].strip() for row in rows if row.strip().startswith("Folder"))
    assert value.endswith("/" + folder), ("read-only Folder retains basename", value, folder)
    action = next(index for index, row in enumerate(rows) if "Rename" in row)
    assert not rows[action - 1].strip(), ("chat info action separator", tty.screen.completed)
    assert not any(line.strip().startswith("Context") and "unknown" in line for line in lines), tty.screen.completed


def navigation(fixture, row):
    fixture.answer("TD4 history end", text="\n".join(
        [f"History line {number:03d}" for number in range(HISTORY_LINES)] + ["TD4 history end"]))
    tty = fixture.terminal()
    tty.send(b"seed history\r")
    tty.marker("TD4 history end")
    tty.draft("", 0)
    captures = set((fixture.home / ".config/rui/requests").glob("*.json"))
    feed_rows = navigation_rows(tty.screen.completed)
    live_top = navigation_top(feed_rows, {"pages": 0, "lines": 0})

    def scrolled_back():
        return navigation_browsing(tty.screen.completed)

    def history(first, browsing):
        tty.send(b"~")
        tty.draft("~", 1)
        assert scrolled_back() == browsing, "navigation view changed before ordered marker"
        assert_navigation_history(tty.screen.completed, first, browsing, feed_rows)
        tty.send(b"\x15")
        tty.draft("", 0)
    history(live_top, False)
    generation = tty.screen.generation
    chunks(tty, row["chunks"])
    if row.get("chat_info"):
        tty.send(info_click(tty.screen.completed))
        chat_info_ready(tty, fixture.root.name)
    elif row.get("recall"):
        tty.draft(row["recall"], len(row["recall"]))
        assert not scrolled_back(), ("recall scrolled the chat back", tty.screen.completed)
    else:
        tty.wait(scrolled_back, label="navigation moved feed anchor", after=generation)
        history(navigation_top(feed_rows, row["back"]), True)
        for step in row.get("middle", []):
            generation = tty.screen.generation
            chunks(tty, step["chunks"])
            if not step.get("still"):
                tty.wait(scrolled_back, label="navigation intermediate movement", after=generation)
            history(navigation_top(feed_rows, step["back"]), True)
    generation = tty.screen.generation
    chunks(tty, row["return_chunks"])
    tty.wait(lambda: not scrolled_back() and tty.screen.draft("", 0),
             label="navigation returned to live empty composer", after=generation)
    history(live_top, False)
    tty.marker("TD4 history end")
    assert_submitted(fixture.endpoint.requests, ["seed history"])
    assert set((fixture.home / ".config/rui/requests").glob("*.json")) == captures, "navigation captured intent"
    leave(tty)


SCENARIOS = {"editor": editor, "rejection": rejection, "recovery": recovery,
             "navigation": navigation}
