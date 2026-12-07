from terminal_screen import (VERTICAL_DIVIDER, chat_footer_row, composer_box, composer_empty,
                             composer_ready, composer_shown, footer_text, names_chat, pane_content, split_pane_row)
import errno
import itertools
import fcntl
import json
import os
import re
import select
import struct
import subprocess
import sys
import termios
import threading
import time

import os_semantics
import terminal_process as terminal_process_module
from terminal_process import answers_to


def _fixture():
    import model_fixture
    return model_fixture


CHOICE = "Allow once    Deny"


ALLOW = b"\r"


# The choice row: inside the composer's box (│  Allow once), or before the box (› Allow once) on earlier builds.
CHOICE_ROW = re.compile(r"(?:^(?: [›>])?|[│|] ) Allow once", re.M)


def highlighted(capture):
    rows = capture.completed.split("\n")
    for index, row in enumerate(rows):
        if CHOICE_ROW.search(row):
            cells = capture.completed_cells[index]
            marked = [label for label in ("Allow once", "Deny")
                      if label in row and cells[row.index(label)].underline != 0]
            assert len(marked) <= 1, (row, marked)
            return marked[0] if marked else None
    return None


def pick_deny(master):
    capture = terminal_capture(master)
    return keyed_frame(master, b"\x1b[C", lambda screen, x, y: highlighted(capture) == "Deny")


def run(home, *args, success=True, environment=None, input=None):
    env = {**os.environ, "HOME": str(home), **(environment or {})}
    result = subprocess.run([str(_fixture().RUI), *map(str, args)], env=env, capture_output=True, text=True, timeout=20, input=input)
    if success:
        assert result.returncode == 0, (args, result.stdout, result.stderr)
    else:
        assert result.returncode != 0, (args, result.stdout, result.stderr)
    return result.stdout


CAPTURE_NOTICE = re.compile(r"request: (\S+) \(wait: rui request wait \1; if unconfirmed: rui request recover \1\)\n")


def admit(home, *args, expect=0, environment=None, input=None, cwd=None):
    env = {**os.environ, "HOME": str(home), **(environment or {})}
    result = subprocess.run([str(_fixture().RUI), *map(str, args)], env=env, capture_output=True,
        text=True, timeout=20, input=input, cwd=cwd)
    assert result.returncode == expect, (args, result.stdout, result.stderr)
    notice = CAPTURE_NOTICE.match(result.stderr)
    assert notice, (args, result.stderr)
    admission = json.loads(result.stdout)
    assert admission["context"]["key"] == notice.group(1), (admission, result.stderr)
    return {"request": notice.group(1), "admission": admission, "stderr": result.stderr}


_captures = terminal_process_module.CAPTURES


def terminal_capture(master, *, fresh=False, silent=False):
    from terminal_screen import ScreenCapture
    try:
        rows, columns = struct.unpack("HHHH", fcntl.ioctl(master, termios.TIOCGWINSZ, b"\0" * 8))[:2]
    except OSError:
        rows, columns = 24, 80
    rows, columns = rows or 24, columns or 80
    capture = None if fresh else _captures.get(master)
    if capture is None:
        capture = ScreenCapture(columns, rows, reply=None if silent else answers_to(master))
        terminal_process_module.register_capture(master, capture)
    elif (capture.screen.columns, capture.screen.lines) != (columns, rows):
        capture.resize(columns, rows)
    return capture


def draining(master, observe, feed=None):
    feed = feed or terminal_capture(master).feed

    def drained():
        terminal_process_module.drain_ready(master, feed)
        return observe()
    return drained


def current_screen(master):
    return terminal_capture(master).completed


def faded_text(capture):
    """Rows holding the faded bubble, {row index: its text}: the faint cells on a tinted background (or reversed where no colour is set)."""
    found = {}
    for index, row in enumerate(capture.completed_cells):
        text = "".join(cell.data if cell.faint and (cell.bg or cell.reverse) else "\n" for cell in row)
        runs = [run.strip() for run in text.split("\n") if run.strip()]
        if runs:
            found[index] = " ".join(runs)
    return found


def shown(text, screen):
    from terminal_screen import shown as wrapped
    return wrapped(text, screen)


def command_frame(master, command, accept, timeout=15, *, end="\r"):
    capture = terminal_capture(master)
    found = []
    state = {"typed": end != "\r"}

    def observe(screen, x, y):
        if not state["typed"]:
            if not composer_empty(screen, y):
                state["typed"] = True
                assert not accept(screen), ("command result shown before the command ran", command, screen)
                os.write(master, end.encode())
        elif not found and accept(screen) and composer_ready(screen, x, y) and (end != "\r" or composer_empty(screen, y)):
            found.append(screen)

    capture.listener = observe
    try:
        os.write(master, (command if end == "\r" else command + end).encode())
        deadline = time.monotonic() + timeout
        while not found:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([master], [], [], remaining)[0], (
                "command result frame", command, capture.completed)
            chunk = os.read(master, 65536)
            assert chunk, ("terminal closed before command result", command)
            capture.feed(chunk)
    finally:
        capture.listener = None
    return found[0]


def chat_content_row(row):
    return row.removeprefix(" ")


def conversation_text(frame):
    rows = (split_pane_row(row) for row in frame.split("\n"))
    return "\n".join(chat_content_row(content.removeprefix(" ") if divider else content)
                     for _, divider, content in rows)


DIALOG_EDGES = "\u2502\u2595\u258f\u2506|"


def dialog_content(row):
    edges = [index for index, char in enumerate(row) if char in DIALOG_EDGES]
    if len(edges) < 2:
        return pane_content(row)
    # The box's side (│, or the previous release's ▕▏ edge) sits in its outer ring, three cells from the content; the
    # release before that drew a ┆ stitch one cell nearer.
    inset = 2 if row[edges[0]] == "\u2506" else 3
    return row[edges[0] + inset:edges[-1]].rstrip()


def terminal_stall_evidence(master):
    """Where the program in the terminal's foreground is waiting, for a frame that never came."""
    try:
        pid = os.tcgetpgrp(master)
    except OSError as error:
        return f"terminal stall: no foreground process ({error})"
    if pid <= 0:
        return "terminal stall: no foreground process"
    try:
        result = subprocess.run(os_semantics.thread_waits_command(pid), capture_output=True, text=True, timeout=30)
        report = result.stdout + result.stderr
    except (OSError, subprocess.SubprocessError) as error:
        report = repr(error)
    return f"terminal stall: foreground process {pid}\n{report[-20000:]}"


def keyed_frame(master, keys, accept, timeout=15, *, chat=None):
    capture = terminal_capture(master)
    found = []

    def arrived(screen, x, y):
        return accept(screen, x, y) and (chat is None or names_chat(capture.title, chat))

    def observe(screen, x, y):
        if not found and arrived(screen, x, y):
            found.append(screen)

    capture.listener = observe
    try:
        if keys:
            os.write(master, keys)
        elif arrived(capture.completed, capture.screen.cursor.x, capture.screen.cursor.y):
            return capture.completed
        deadline = time.monotonic() + timeout
        while not found:
            remaining = deadline - time.monotonic()
            silent = remaining > 0 and not select.select([master], [], [], remaining)[0]
            if silent:
                print(terminal_stall_evidence(master), file=sys.stderr, flush=True)
            if remaining <= 0 or silent:
                raise AssertionError(("keyed frame", keys, chat, capture.completed))
            chunk = os.read(master, 65536)
            assert chunk, ("terminal closed before keyed frame", keys)
            capture.feed(chunk)
            if not found and chat is not None and arrived(capture.completed, capture.screen.cursor.x, capture.screen.cursor.y):
                found.append(capture.completed)
    finally:
        capture.listener = None
    return found[0]


_fences = itertools.count(1)


def settled_frame(master, keys=b"", timeout=15):
    """Sends keys and a fence, and returns the frame the TUI drew once it had handled them and settled."""
    from terminal_screen import FENCES, fence_key
    assert not keys.endswith(b"\x1b"), "a bare Esc joins the fence as Alt; send terminal_screen.ESCAPE"
    capture = terminal_capture(master)
    fence = next(_fences) % FENCES
    os.write(master, keys + fence_key(fence))
    deadline = time.monotonic() + timeout
    while capture.settled != fence:
        remaining = deadline - time.monotonic()
        silent = remaining > 0 and not select.select([master], [], [], remaining)[0]
        if silent:
            print(terminal_stall_evidence(master), file=sys.stderr, flush=True)
        if remaining <= 0 or silent:
            raise AssertionError(("TUI never settled", keys, capture.completed))
        chunk = os.read(master, 65536)
        assert chunk, ("terminal closed before the TUI settled", keys)
        capture.feed(chunk)
    return capture.settled_frame


SETTINGS_TOP = re.compile(r"[╭+][─-] Settings [─-]+[╮+]")
SETTINGS_BOTTOM = re.compile(r"[╰+][─-]+ esc [─-][╯+]")


def settings_dialog_open(frame):
    # The Settings dialog's box carries its name on the top edge and esc on the bottom edge.
    rows = [row.strip() for row in frame.split("\n")]
    return any(SETTINGS_TOP.fullmatch(row) for row in rows) and any(SETTINGS_BOTTOM.fullmatch(row) for row in rows)


def _list_edge(row):
    """A list row without the list card's corners, sides and edge line, so the tabs and Settings read alike either way."""
    return row.strip().strip("╭╮╰╯│|+").strip("─- ")


def overview_title(frame):
    rows = [_list_edge(row) for row in frame.split("\n")]
    return (any(row.startswith("Chats  Archived") for row in rows) and any(row.startswith("Settings") for row in rows)
            and "What shall we work on?" not in frame and not settings_dialog_open(frame))


def overview_frame(master, accept, keys=b"", timeout=15, *, ready=True):
    return keyed_frame(master, keys, lambda screen, x, y: accept(screen) and overview_title(screen)
                       and not composer_shown(screen), timeout)


def open_new_chat(master, timeout=15):
    return keyed_frame(master, b"\x1b[H\r", lambda screen, x, y: "What shall we work on?" in screen
                       and composer_ready(screen, x, y), timeout)



def panel_frame(master, accept, keys=b"", timeout=15):
    return keyed_frame(master, keys, lambda screen, x, y: accept(screen), timeout)


def chat_info_rows(screen):
    """The chat info panel inside the composer box: screen rows of its Effort field, its actions and the typing row below."""
    box = composer_box(screen)
    assert box is not None, ("composer rules", screen)
    rows = list(enumerate(box.rows, box.top + 1))
    effort = next(index for index, row in rows if row.startswith("   Effort"))
    actions = [index for index, row in rows if row.strip().startswith(("Rename", "Archive", "Copy last answer"))]
    assert actions, ("chat actions inside the composer", screen)
    # The typing row is the first drawn row below the actions; an empty draft without a placeholder is the last row.
    typing = next((index for index, row in rows if index > actions[-1] and row.strip()), box.bottom - 1)
    assert box.top < effort <= actions[-1] < typing < box.bottom, ("panel above the input", screen)
    return box, effort, actions, typing


def assert_chat_info_layout(screen, *, context=None):
    contents = [pane_content(row) for row in screen.split("\n")]
    box, _, actions, _ = chat_info_rows(screen)
    # The footer row ends in esc; no other row does, inside the box (its side dropped) or outside it.
    others = [*contents[:box.top], *box.rows, *contents[box.bottom + 1:]]
    assert re.search(r"(?:^|\s)esc$", footer_text(screen)) and not any(
        re.search(r"(?:^|\s)esc$", row.rstrip()) for row in others), ("one plain panel footer after the input", screen)
    assert " · info" not in screen and "esc close" not in screen, screen
    assert "alt+i info" not in screen, ("live chat footer must be substituted", screen)
    assert not any(any(char in row for char in ("┌┐└┘" + VERTICAL_DIVIDER)) for row in box.rows), screen
    assert not box.row(actions[0] - 1).strip(), ("blank row before chat actions", screen)
    # Rows inside the box are read without its sides, so a field reads the same in a closed or an open box.
    assert not any(row.strip().startswith("Context") and "unknown" in row for row in others), screen
    if context is not None:
        assert any(row.strip().startswith("Context") for row in others) == context, screen



def chat_info_geometry(screen):
    content = [pane_content(row) for row in screen.split("\n")]
    box, _, _, typing = chat_info_rows(screen)
    return {"top": box.top, "input": typing, "footer": chat_footer_row(screen),
            "feed": content[:box.top], "rows": content}



def footer_click(screen, *, column=None, marker=None):
    content = screen.split("\n")
    row = chat_footer_row(screen)
    line = content[row]
    if marker is not None:
        column = line.index(marker)
    assert column is not None and 0 <= column < len(content[row - 1]), (column, line)
    return f"\x1b[<0;{column + 1};{row + 1}M\x1b[<0;{column + 1};{row + 1}m".encode()


def chat_info_open(master, timeout=15):
    screen = panel_frame(master, lambda screen: "unavailable" not in screen and all(word in screen for word in
                         ("Effort", "Permissions", "Allowed tools", "Folder", "Model", "Rename", "Archive", "Copy last answer")),
                         b"\x1bi", timeout)
    assert_chat_info_layout(screen)
    return screen


def chat_info_frame(master, timeout=15):
    screen = chat_info_open(master, timeout)
    chat_info_close(master, timeout=timeout)
    return screen


def chat_info_close(master, accept=lambda frame: True, timeout=15):
    """Esc out of Chat info. Its action row reads "Copied" after a copy, so only a field row proves it closed."""
    return panel_frame(master, lambda frame: "Allowed tools" not in frame and accept(frame), b"\x1b", timeout)


def app_settings_open(master):
    overview_frame(master, lambda screen: "Settings" in screen, b"\x1b[F")
    return panel_frame(master, settings_dialog_open, b"\r")



def model_choice_details(screen):
    # The chat-info panel draws inside the composer box: read its rows from the box's edge, without the side. Settings
    # is a dialog in the same box, but its content sits at the dialog's inset, so read it as dialog content.
    box = None if settings_dialog_open(screen) else composer_box(screen)
    box = box if box is not None and box.boxed else None
    rows = [dialog_content(row) if box is None or box.row(y) is None else box.row(y)
            for y, row in enumerate(screen.split("\n"))]
    field = next((index for index, row in enumerate(rows) if row.startswith("   Model")), None)
    matches = []
    more = None
    if field is not None:
        for index, row in enumerate(rows[field + 1:], field + 1):
            hit = re.match(r"^   [✓+ ] ([A-Za-z0-9][^ ]*)", row)
            remaining = re.fullmatch(r"   [↓v] ([1-9][0-9]*) more", row)
            if hit:
                matches.append((index, hit[1], row))
            elif remaining:
                more = int(remaining[1])
                break
            else:
                break
    value = rows[field][19:].strip() if field is not None else None
    return {"rows": rows, "field": field, "value": value, "matches": matches, "more": more}


def model_choice_shown(screen, query=None):
    choice = model_choice_details(screen)
    return bool(choice["matches"]) and (query is None or choice["value"] == query)


def assert_model_choice(screen, *, query=None, more=None):
    choice = model_choice_details(screen)
    assert "Filter:" not in screen, screen
    assert not any(re.match(r"^   ↑(?: |$)", row) for row in choice["rows"]), screen
    assert model_choice_shown(screen, query), screen
    hits = choice["matches"]
    assert hits[0][0] == choice["field"] + 1, ("matches immediately follow inline input", screen)
    assert [hit[0] for hit in hits] == list(range(hits[0][0], hits[0][0] + len(hits))), screen
    assert len(hits) <= 8, ("bounded Model match list", screen)
    if more is not None:
        assert (choice["more"] is not None) == more, screen
    if choice["more"] is not None:
        assert len(hits) < 8, ("overflow count has its own bounded row", screen)
    return choice


def model_choice_frame(master, keys=b"", *, query=None, more=None):
    shown = panel_frame(master, lambda screen: model_choice_shown(screen, query), keys)
    assert_model_choice(shown, query=query, more=more)
    return shown


class AppModelCatalog:

    def __init__(self, host):
        from canonical_fixture import ReplyProxy
        self.entered = threading.Event()
        self.release = threading.Event()
        self.proxy = ReplyProxy(host, "/v1/model-list", lambda response: response,
                                before_forward=self.hold)

    def hold(self, _):
        self.entered.set()
        _fixture().wait_for(self.release.is_set, "initial Model catalog release", timeout=20)
        return True

    def close(self):
        self.release.set()
        if self.proxy is not None:
            proxy, self.proxy = self.proxy, None
            proxy.close()


def app_model_open(master, query=b"", *, catalog=None):
    app_settings_open(master)
    shown = model_choice_frame(master, b"\r", query="")
    if catalog is not None:
        _fixture().wait_for(catalog.entered.is_set, "initial Model catalog requested")
        catalog.release.set()
        _fixture().wait_for(lambda: bool(catalog.proxy.exchanges), "initial Model catalog reply")
        # The reply replaces the menu under the open picker. The replacement may draw the same rows, so no visible change
        # is awaited: once the screen settles, the picker must still be open on the replacement with no reopen Enter.
        shown = settle_screen(master, quiet=0.5)
        assert_model_choice(shown, query="")
        catalog.close()
    if query:
        shown = model_choice_frame(master, query, query=query.decode())
    return shown


def read_terminal(master, marker=None, timeout=15, preserve_colour=False, *, composer=False, redraw=False, initial=b"", fresh=False):
    del preserve_colour, redraw
    capture = terminal_capture(master)
    limit = 1024 * 1024
    # Without a marker the wait is for the chat to take typing: the composer drawn with the cursor in it.
    assert marker is None or len(marker.encode()) < limit, "terminal marker exceeds retained output bound"
    frames = []
    state = {"marker": marker is None, "ready": False, "retained": 0}
    received = 0
    raw = bytearray()

    def observe(screen, x, y):
        if not frames or frames[-1] != screen:
            frames.append(screen)
            state["retained"] += len(screen.encode()) + 1
            while state["retained"] >= limit and len(frames) > 1:
                state["retained"] -= len(frames.pop(0).encode()) + 1
        if not state["marker"] and marker in conversation_text(screen):
            state["marker"] = True
        if state["marker"] and composer_ready(screen, x, y):
            state["ready"] = True

    def reached():
        return state["marker"] and (state["ready"] or (not composer and marker is not None))

    capture.listener = observe
    plain_start = capture.plain_total

    def plain():
        return capture.plain_since(plain_start)

    def reached_plain():
        if marker is not None and not composer and marker in plain():
            state["marker"] = True
        return reached()

    try:
        if not fresh:
            observe(capture.completed, capture.screen.cursor.x, capture.screen.cursor.y)
        if initial:
            capture.feed(initial)
        deadline = time.monotonic() + timeout
        while not reached_plain():
            remaining = deadline - time.monotonic()
            assert remaining > 0, (marker, capture.completed, plain())
            assert select.select([master], [], [], remaining)[0], (marker, capture.completed, plain())
            try:
                chunk = os.read(master, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                chunk = b""
            assert chunk, ("terminal closed before marker", marker, capture.completed, plain())
            received += len(chunk)
            raw.extend(chunk[-limit:])
            del raw[:-limit]
            before = time.monotonic()
            capture.feed(chunk)
            deadline += time.monotonic() - before
    except AssertionError as error:
        error.terminal_metadata = {"received_bytes": received, "frames": len(frames),
            "marker_bytes": len((marker or "").encode()), "composer": composer, "tail": bytes(raw[-4096:])}
        raise
    finally:
        capture.listener = None
    return "\n".join(frames + ([plain()] if plain() else []))


def terminal_exit(caller, master, timeout=5):
    errors_fd = caller.stderr.fileno()
    streams = {master: bytearray(), errors_fd: bytearray()}
    pending = set(streams)
    deadline = time.monotonic() + timeout
    while True:
        exited = caller.poll() is not None
        remaining = deadline - time.monotonic()
        assert remaining > 0, ("terminal exit timeout", bytes(streams[master]), bytes(streams[errors_fd]))
        ready = select.select(list(pending), [], [], 0 if exited else min(remaining, 0.1))[0]
        if exited and not ready:
            caller.stderr.close()
            return bytes(streams[master]), bytes(streams[errors_fd])
        for fd in ready:
            try:
                chunk = os.read(fd, 65536) if fd == master else os.read(fd, 65536)
            except OSError as error:
                if fd != master or error.errno != errno.EIO:
                    raise
                chunk = b""
            if chunk:
                streams[fd].extend(chunk)
                assert sum(map(len, streams.values())) < 1024 * 1024, "unexpected unbounded terminal output"
            else:
                pending.remove(fd)


def terminal_gate(caller, master, reached, context, timeout=10):
    capture = terminal_capture(master)
    errors_fd = caller.stderr.fileno()
    streams = {master: bytearray(), errors_fd: bytearray()}
    pending = set(streams)
    deadline = time.monotonic() + timeout
    while not reached.is_set():
        remaining = max(0, deadline - time.monotonic())
        for fd in select.select(list(pending), [], [], min(0.1, remaining))[0]:
            try:
                data = os.read(fd, 65536) if fd == master else os.read(fd, 65536)
            except OSError as error:
                if fd != master or error.errno != errno.EIO:
                    raise
                data = b""
            if data:
                streams[fd].extend(data)
                if fd == master:
                    capture.feed(data)
                assert sum(map(len, streams.values())) < 1024 * 1024, "unexpected unbounded startup output"
            else:
                pending.remove(fd)
        assert reached.is_set() or (caller.poll() is None and time.monotonic() < deadline), (
            "terminal metadata gate not reached", context, caller.poll(),
            bytes(streams[master]), bytes(streams[errors_fd]))
    assert not streams[errors_fd], (context, bytes(streams[errors_fd]))
    return bytes(streams[master])


def next_frame(master, timeout=3):
    capture = terminal_capture(master)
    generation = capture.generation
    deadline = time.monotonic() + timeout
    while capture.generation == generation or capture.synchronized:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
            return None
        try:
            chunk = os.read(master, 65536)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            chunk = b""
        assert chunk, ("terminal closed before frame", capture.completed)
        capture.feed(chunk)
    return capture.completed


def await_screen(master, marker, *, composer=False, timeout=15):
    capture = terminal_capture(master)
    shown = capture.completed
    if marker in conversation_text(shown) and (not composer or composer_ready(shown, capture.screen.cursor.x, capture.screen.cursor.y)):
        return shown
    return read_terminal(master, marker, timeout, composer=composer)


def return_to_live(master, live, key=b"\x1b", timeout=15):
    return keyed_frame(master, key,
        lambda screen, x, y: composer_ready(screen, x, y) and live(screen), timeout)


LIVE_CLOCK = re.compile(r"^([◝◌●] .+ · )(?:retry \d+ in )?\d+[hms](?: \d+[ms])?$", re.M)


def settle_screen(master, quiet=1.0, timeout=15):
    deadline = time.monotonic() + timeout
    still = LIVE_CLOCK.sub(r"\1", current_screen(master))
    quiet_until = time.monotonic() + quiet
    while (frame := next_frame(master, max(0, quiet_until - time.monotonic()))) is not None:
        if LIVE_CLOCK.sub(r"\1", frame) != still:
            still = LIVE_CLOCK.sub(r"\1", frame)
            quiet_until = time.monotonic() + quiet
        assert time.monotonic() < deadline, ("screen never settled", current_screen(master))
    return current_screen(master)


def terminal_step(master, command, marker, *, composer=False):
    if composer:
        return command_frame(master, command, lambda frame: marker in conversation_text(frame))
    os.write(master, (command + "\r").encode())
    return read_terminal(master, marker, fresh=True)


def drop_spent_readiness(descriptor):
    while select.select([descriptor], [], [], 0)[0]:
        assert os.read(descriptor, 1) == b"x", "Action caller exited before readiness"


def action_ready(descriptor, master, timeout=15, *, shows=None, send=None):
    if send is not None:
        drop_spent_readiness(descriptor)
        os.write(master, send)
    capture = terminal_capture(master)
    deadline = time.monotonic() + timeout
    frames = []

    def observe(screen, x, y):
        if not frames or frames[-1] != screen:
            frames.append(screen)
            while sum(len(frame) for frame in frames) >= 1024 * 1024 and len(frames) > 1:
                frames.pop(0)

    capture.listener = observe
    try:
        while True:
            remaining = deadline - time.monotonic()
            assert remaining > 0, ("Action input flush did not finish", capture.completed)
            ready = select.select([descriptor, master], [], [], remaining)[0]
            assert ready, ("Action input flush did not finish", capture.completed)
            if master in ready:
                capture.feed(os.read(master, 65536))
            if descriptor in ready:
                assert os.read(descriptor, 1) == b"x", "Action caller exited before readiness"
                while select.select([master], [], [], 0)[0]:
                    assert time.monotonic() < deadline, "Action transcript exceeded readiness deadline"
                    chunk = os.read(master, 65536)
                    assert chunk, "Action terminal closed at readiness"
                    capture.feed(chunk)
                shown = capture.completed
                if shows(shown) if shows else CHOICE_ROW.search(shown):
                    return "\n".join(frames)
    finally:
        capture.listener = None
