import difflib
import json
import pathlib
import re
import threading

import model_fixture as fixture
from host_process import wait_for
from overview_fixture import world
from terminal_screen import card_inside, chat_footer_shown, names_chat

MODEL = "gpt-6-luna"
WIDTH = 99
PEER_PREFIX = (pathlib.Path(__file__).resolve().parents[2] / "src" / "peer_message.txt").read_text().split("{}")[0]


def answer(name, text):
    return fixture.sse_answer(f"{name}-answer", f"{name}-reasoning", f"{name}-message", text)[0]


class FanOutReplies(dict):

    def __init__(self):
        super().__init__()
        self.peers = []
        self.lead_requests = 0

    def __bool__(self):
        return True

    def __getitem__(self, text):
        if text == "fan out":
            self.lead_requests += 1
            if self.lead_requests == 1:
                return fixture.sse_tool_calls("lead-calls", [
                    ("message_agent", f"lead-call-{n}", json.dumps({"id": peer, "text": "hi"}))
                    for n, peer in enumerate(self.peers)])
            return answer("lead", "lead done")
        assert text.startswith(PEER_PREFIX), text
        return answer("peer", "peer done")


def wait_for_host(w, sessions, predicate, description, timeout=60):
    wait_for(lambda: [w.inspect(session) for session in sessions], description, timeout,
             ready=lambda reports: all(predicate(report) for report in reports))


def finished(report):
    return report["work"]["state"]["kind"] == "finished"


def row_of(frame, label):
    found = [n + 1 for n, line in enumerate(frame.split("\n"))
             if re.match(rf"   . (?:  )*{re.escape(label)}( |$)", card_inside(line))]
    assert len(found) == 1, (label, found, frame)
    return found[0]


def line_of(frame, predicate, description):
    found = [n + 1 for n, line in enumerate(frame.split("\n")) if predicate(line)]
    assert len(found) == 1, (description, found, frame)
    return found[0]


def click_new_chat(screen, frame):
    """Click the `+` new-chat mark at the right end of the tab row."""
    row = line_of(frame, lambda line: "Chats  Archived" in line, "tab row")
    screen.click(frame.split("\n")[row - 1].rindex("+") + 1, row)


def click_label(screen, frame, label):
    row = row_of(frame, label)
    screen.click(frame.split("\n")[row - 1].index(label) + 1, row)


def is_overview(frame):
    return "Chats  Archived" in frame and "Settings" in frame and "enter open" not in frame and "What shall we work on?" not in frame and not chat_footer_shown(frame)


def conversation_of(screen, label):
    return lambda frame: names_chat(screen.title, label) and chat_footer_shown(frame)


def back_to_overview(screen, *markers):
    screen.keys(b"\x1b")
    return screen.wait(lambda frame: is_overview(frame) and all(marker in frame for marker in markers),
                       ("Esc returns to the overview", markers))


def opening_and_views():
    replies = {f"ask {name}": answer(name, f"answer from {name}") for name in ("alpha", "bravo")}
    with world("clicks-open", replies) as w:
        sessions = {name: w.session("--label", name) for name in ("alpha", "bravo")}
        for name, session in sessions.items():
            w.run("session", "send", "--store", w.store, "--session", session, input=f"ask {name}")
        wait_for_host(w, sessions.values(), finished, "both Sessions answer")
        charlie = w.session("--label", "charlie")
        w.run("session", "archive", "--store", w.store, "--session", charlie)
        wait_for_host(w, [charlie], lambda report: report["archive_state"] == "archived", "charlie archived")

        with w.overview(columns=WIDTH, rows=30) as screen:
            screen.wait(lambda frame: "   alpha" in frame and "   bravo" in frame, "both answered rows")
            screen.keys(b"\r")
            opened = screen.wait(lambda frame: conversation_of(screen, "alpha")(frame) or conversation_of(screen, "bravo")(frame),
                                 "Enter opens the selected Session")
            selected = "alpha" if names_chat(screen.title, "alpha") else "bravo"
            other = "bravo" if selected == "alpha" else "alpha"
            assert f"answer from {selected}" in opened and f"answer from {other}" not in opened, opened
            listed = back_to_overview(screen, "   alpha", "   bravo")

            click_label(screen, listed, other)
            screen.wait(conversation_of(screen, other), f"a click opens {other}")
            screen.wait(lambda frame: f"answer from {other}" in frame, f"{other}'s answer")
            assert f"answer from {selected}" not in screen.text, screen.text
            assert f"ask {other}" in screen.text, screen.text
            listed = back_to_overview(screen, "   alpha", "   bravo")

            click_label(screen, listed, other)
            screen.wait(lambda frame: conversation_of(screen, other)(frame) and f"answer from {other}" in frame,
                        f"a click on selected {other} opens it")
            back_to_overview(screen, "   alpha", "   bravo")
        print("overview clicks: a click on a Session row other than the selected one opens the clicked Session's "
              "conversation, a click on the selected row opens it, and Esc returns to the overview", flush=True)

        with w.overview(columns=WIDTH, rows=30) as screen:
            screen.wait(lambda frame: "   alpha" in frame, "the default view")
            listed = screen.text
            alpha_row = row_of(listed, "alpha")
            screen.keys(b"\x1b[F\r")
            screen.wait(lambda frame: "Notifications" in frame and "Version" in frame, "app settings")
            screen.keys(b"\x1b[B" * 6 + b"\r")
            panel = screen.wait(lambda frame: "earlier message" in frame and "tool output" in frame, "the keys panel")
            assert all(stale not in panel for stale in ("/help", "Commands", "Marks", "Esc returns", "Ctrl-X twice")), panel
            # The dialog clears the screen: the list is not shown, but clicking where its row was must still do nothing.
            assert "alpha" not in panel and "bravo" not in panel, panel
            under = panel.split("\n")[alpha_row - 1]
            edges = [col for col, char in enumerate(under) if char in "\u2502|"]
            assert len(edges) == 2, (under, panel)
            inside = under[edges[0] + 1:edges[1]]
            assert inside.strip(), (under, panel)
            screen.click(listed.split("\n")[alpha_row - 1].index("alpha") + 1, alpha_row)
            screen.click(edges[0] + 1 + len(inside) - len(inside.lstrip()) + 1, alpha_row)
            screen.keys(b"\x1b")
            settings = screen.wait(lambda frame: "Notifications" in frame and "Version" in frame, "Esc closes only Keys after inert clicks")
            assert "earlier message" not in settings, settings
            screen.keys(b"\x1b")
            screen.wait(lambda frame: is_overview(frame) and "   alpha" in frame, "Esc returns from Settings to the overview")
        print("overview clicks: neither the cleared screen nor a line of the Settings dialog where a Session's row was opens it", flush=True)


def flat_list():
    replies = FanOutReplies()
    peers_by_label = {}
    with world("clicks-flat", replies) as w:
        for n in range(7):
            peers_by_label[f"peer-{n}"] = w.session("--label", f"peer-{n}")
        lead = w.session("--label", "lead", "--tools", "message_agent", "--permission-mode", "bypass")
        replies.peers = list(peers_by_label.values())
        w.run("session", "send", "--store", w.store, "--session", lead, input="fan out")
        wait_for_host(w, [lead, *peers_by_label.values()], finished, "the lead and every peer finish")
        assert replies.lead_requests == 2, replies.lead_requests

        with w.overview(columns=WIDTH, rows=30) as screen:
            listed = screen.wait(lambda frame: all(f"   {label}" in frame for label in peers_by_label),
                                 "every finished peer without folding")
            lines = [card_inside(line) for line in listed.split("\n")]
            assert any(re.fullmatch(r"     (?:lead|peer-[0-6]) +(?:now|\d+[mhd])", line) for line in lines), listed
            assert not any(re.fullmatch(r"   \S.* · \d+", line) for line in lines), listed
            assert " more" not in listed, listed
            click_new_chat(screen, listed)
            screen.wait(lambda frame: "What shall we work on?" in frame and not is_overview(frame), "New Session opens chat")
            listed = back_to_overview(screen, *peers_by_label)
            lines = [card_inside(line) for line in listed.split("\n")]
            # Nesting is indent only: no guide glyph, and the mark moves in two cells with its name.
            assert all(re.match(r"     [^│╰] peer-[0-6] ", lines[row_of(listed, peer) - 1]) for peer in peers_by_label), listed
            label = max(peers_by_label, key=lambda peer: row_of(listed, peer))
            click_label(screen, listed, label)
            screen.wait(lambda frame: conversation_of(screen, label)(frame) and "peer done" in frame,
                        f"a click opens the last peer {label}")
            back_to_overview(screen, f"   {label}")
        print("overview clicks: all finished rows remain visible under their lead without headings or folds, and the last opens directly", flush=True)


def empty_list():
    for columns in (46, 140):
        with world("clicks-empty", {"first task": answer("new", "first task answered")}) as w, w.overview(columns=columns, rows=30) as screen:
            frame = screen.wait(lambda frame: "Chats  Archived" in frame and "No chats yet." in frame,
                                "listed empty view")
            assert "What shall we work on?" not in frame, frame
            known = {row["reference"] for row in json.loads(w.run("session", "list", "--store", w.store, "--all"))["sessions"]}
            assert len(known) == (1 if columns >= 100 else 0), known
            abandoned = set(known)
            for gesture in ("click", "Enter"):
                before = set((w.home / ".config/rui/requests").glob("*.json"))
                if gesture == "click":
                    click_new_chat(screen, frame)
                else:
                    screen.keys(b"\x1b[H\r")
                chat = screen.wait(lambda frame: "What shall we work on?" in frame and not is_overview(frame), f"{gesture} opens an empty chat")
                sessions = json.loads(w.run("session", "list", "--store", w.store, "--all"))["sessions"]
                current = {row["reference"] for row in sessions}
                created, = current - known
                assert len(current) == len(known) + 1, sessions
                known = current
                report = w.inspect(created)
                assert report["selected_message"] is None and report["recent_messages"] == [], report
                assert report["session"]["model"] == MODEL, report
                assert MODEL in chat and w.endpoint.requests == [], chat
                assert all(reference not in chat for reference in abandoned), (abandoned, chat)
                captured, = set((w.home / ".config/rui/requests").glob("*.json")) - before
                assert json.loads(captured.read_bytes())["kind"] == "configure", captured.read_text()
                if gesture == "Enter":
                    screen.keys(b"first task")
                    screen.wait(lambda _: screen.capture.draft("first task", 10), "typing reaches the new chat")
                    screen.keys(b"\r")
                    screen.contains("first task answered")
                    wait_for_host(w, [created], finished, "the chat Message finishes")
                    assert len(w.endpoint.requests) == 1, w.endpoint.requests
                    report = w.inspect(created)
                    sent, = report["recent_messages"]
                    assert sent["outcome"] == "completed", report
                else:
                    abandoned.add(created)
                frame = back_to_overview(screen)
                frame = screen.wait(lambda frame: is_overview(frame)
                                    and all(reference not in frame for reference in abandoned)
                                    and (gesture != "Enter" or "first task" in frame),
                                    "only the same Session with an admitted Message becomes a named list row")
                for reference in abandoned:
                    report = w.inspect(reference)
                    assert report["selected_message"] is None and report["recent_messages"] == [], report
                assert set(row["reference"] for row in json.loads(w.run("session", "list", "--store", w.store, "--all"))["sessions"]) == known
        print(f"overview clicks: {columns} columns: empty chats stay stored but vanish on leave; only the original sent Session becomes a named row", flush=True)


def wide_launch_reuses_empty():
    with world("launch-reuse") as w:
        for _ in range(2):
            with w.overview(columns=140, rows=30, keep_launch=True) as screen:
                screen.keys(b"hello")
                screen.wait(lambda _: screen.capture.draft("hello", 5), "typing reaches the launch input")
                screen.keys(b"\x7f" * 5)
                screen.wait(lambda _: screen.capture.draft("", 0), "empty launch draft")
                back_to_overview(screen)
            rows = json.loads(w.run("session", "list", "--store", w.store, "--all"))["sessions"]
            references = {row["reference"] for row in rows}
            assert len(references) == 1, rows
            if _ == 0:
                original = references
            else:
                assert references == original, (original, references)
        report = w.inspect(next(iter(original)))
        assert report["selected_message"] is None and report["recent_messages"] == [], report
    print("wide launch: reopening reuses the saved empty Session", flush=True)


def narrow_launch_resize():
    with world("launch-resize") as w, w.overview(columns=46, rows=30) as screen:
        assert is_overview(screen.text), screen.text
        screen.resize(140, 30)
        frame = screen.wait(lambda frame: is_overview(frame) and any(len(line) >= 140 for line in frame.split("\n")),
                            "widening retains the full overview")
        assert "What shall we work on?" not in frame, frame
        rows = json.loads(w.run("session", "list", "--store", w.store, "--all"))["sessions"]
        assert not rows, rows
    print("narrow launch: widening leaves the overview open", flush=True)


def settled_inspection(w, session):
    return wait_for(lambda: w.inspect(session), "finished Session and retired Host resources", timeout=60,
                    ready=lambda report: finished(report) and report["execution"]["custody_occupied"] == "0"
                    and report["execution"]["scratch_used_bytes"] == "0")


def assert_inspection_unchanged(before, after):
    assert after == before, "\n" + "".join(difflib.unified_diff(
        json.dumps(before, indent=2, sort_keys=True).splitlines(keepends=True),
        json.dumps(after, indent=2, sort_keys=True).splitlines(keepends=True),
        fromfile="before", tofile="after"))


def new_chat_aliases():
    with world("new-chat-aliases", {"old task": answer("old", "Old answer retained")}) as w:
        old = w.session("--label", "Old unchanged", "--reasoning-effort", "high")
        w.run("session", "send", "--store", w.store, "--session", old, input="old task")
        before = settled_inspection(w, old)
        with w.overview(columns=WIDTH, rows=30) as screen:
            for alias in ("/new", "/clear"):
                listed = screen.contains("Old unchanged")
                click_label(screen, listed, "Old unchanged")
                screen.wait(conversation_of(screen, "Old unchanged"), "open the old chat")
                screen.keys(alias + " foo\r")
                screen.contains("! Usage:")
                assert_inspection_unchanged(before, settled_inspection(w, old))
                screen.keys(alias + "\r")
                screen.wait(lambda frame: not is_overview(frame) and "What shall we work on?" in frame
                            and "Old unchanged" not in frame, "alias opens a new empty chat")
                assert_inspection_unchanged(before, settled_inspection(w, old))
                listed = back_to_overview(screen, "Old unchanged")
                assert "Old unchanged" in listed
        rows = json.loads(w.run("session", "list", "--store", w.store))["sessions"]
        assert len(rows) == 3, rows
        for row in rows:
            if row["reference"] != old:
                report = w.inspect(row["reference"])
                assert report["work"]["state"]["kind"] == "idle", report
    print("overview aliases: no Message and old Current unchanged", flush=True)


def inspection_waits_for_host_retirement():
    release = threading.Event()
    observed = threading.Event()
    responses = {"old task": answer("old", "Old answer retained"),
                 "held task": (answer("held", "Held answer"), release)}
    with world("inspect-retirement", responses) as w:
        try:
            old = w.session("--label", "Old unchanged")
            w.run("session", "send", "--store", w.store, "--session", old, input="old task")
            before = settled_inspection(w, old)
            held = w.session("--label", "Held work")
            w.run("session", "send", "--store", w.store, "--session", held, input="held task")
            busy = wait_for(lambda: w.inspect(old), "unrelated Host custody", timeout=60,
                            ready=lambda report: report["execution"]["custody_occupied"] != "0")
            assert busy != before
            assert {**busy, "execution": before["execution"]} == before

            class Observer:
                def inspect(self, session):
                    report = w.inspect(session)
                    if report["execution"]["custody_occupied"] != "0":
                        observed.set()
                    return report

            def release_after_observation():
                if observed.wait(30):
                    release.set()

            thread = threading.Thread(target=release_after_observation, daemon=True)
            thread.start()
            after = settled_inspection(Observer(), old)
            thread.join(timeout=30)
            assert observed.is_set() and not thread.is_alive()
            assert_inspection_unchanged(before, after)
        finally:
            release.set()
    print("overview inspect: finished Session reports wait for unrelated Host custody to retire", flush=True)


def cases():
    opening_and_views()
    flat_list()
    empty_list()
    wide_launch_reuses_empty()
    narrow_launch_resize()
    inspection_waits_for_host_retirement()
    new_chat_aliases()
