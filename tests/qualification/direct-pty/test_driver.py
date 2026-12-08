import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from driver import DirectPty, ScreenCapture
from terminal_screen import composer_drawing
from matrix import inventory, run_one
import host_process


class NavigationTests(unittest.TestCase):
    @staticmethod
    def scenarios():
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            import scenarios
        return scenarios

    def check(self, screen, top, browsing, feed_rows):
        self.scenarios().assert_navigation_history(screen, top, browsing, feed_rows)

    def screen(self, top, count, chip="↓"):
        feed = self.scenarios().HISTORY_FEED
        box = composer_drawing(80, [""], "‹ fixture")
        if chip:
            label = f" {chip} "
            start = (80 - 4 - len(label)) // 2 + 2
            box[0] = box[0][:start] + label + box[0][start + len(label):]
        return "\n".join(feed[top:top + count] + box)

    def test_continuous_feed_ranges_and_edge_chip(self):
        for feed_rows in (8, 18, 19, 27):
            live_top = len(self.scenarios().HISTORY_FEED) - feed_rows
            self.check(self.screen(live_top, feed_rows, ""), live_top, False, feed_rows)
            for back in (1, 3, feed_rows // 2, 2 * (feed_rows // 2)):
                top = live_top - back
                with self.subTest(feed_rows=feed_rows, top=top):
                    self.check(self.screen(top, feed_rows), top, True, feed_rows)
                    for actual, count in ((top, feed_rows + 1), (top, feed_rows - 1),
                                          (top - 1, feed_rows), (top + 1, feed_rows)):
                        with self.assertRaisesRegex(AssertionError, "navigation (history anchor/distance|feed capacity changed)"):
                            self.check(self.screen(actual, count), top, True, feed_rows)
            for chip in ("", "↓ 1 new"):
                with self.assertRaisesRegex(AssertionError, "navigation marker"):
                    self.check(self.screen(live_top - 1, feed_rows, chip), live_top - 1, True, feed_rows)

    def test_capacity_comes_from_composer_not_history_count(self):
        scenarios = self.scenarios()
        for rows in (8, 18, 19, 27):
            screen = self.screen(0, rows)
            self.assertEqual(scenarios.navigation_rows(screen.replace("History line", "Other output")), rows)
            self.assertEqual(scenarios.navigation_top(rows, {"pages": 2, "lines": 1}),
                             len(scenarios.HISTORY_FEED) - rows - 2 * (rows // 2) - 1)
            with self.assertRaisesRegex(AssertionError, "navigation composer"):
                scenarios.navigation_rows(screen.replace("─", " "))

    def test_chrome_geometry_comes_from_input_rules_with_one_footer(self):
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            from human_cli_fixture import footer_click
            from terminal_screen import composer_bounds
            from session_chrome_cases import composing, feed_end, status, transcript_rows
        for persistent in ([], ["Opening…"], ["held line 1", "held line 2", "held line 3"]):
            for draft in ("", "kept draft"):
                for split in (False, True):
                    for right in ("details", "! Unknown command /nosuch"):
                        with self.subTest(persistent=persistent, draft=draft, split=split, right=right):
                            feed = 24 - len(persistent) - 3
                            # The open line box: a top rule ending in ╮, the text row with │ at the right edge, and the
                            # bottom rule carrying the footer inline and closing with ─╯.
                            bottom = "── ‹ Archived " + "─" * (46 - 14 - len(right) - 4) + " " + right + " ─╯"
                            lines = (["history"] * feed + ["─" * 45 + "╮", draft.ljust(45) + "│", bottom]
                                     + persistent)
                            if split:
                                lines = [" " * 40 + "│" + line for line in lines]
                            screen = "\n".join(lines)
                            self.assertEqual(composer_bounds(screen), (feed, feed + 2))
                            self.assertTrue(composing(screen, draft))
                            self.assertFalse(composing(screen, draft + "x"))
                            self.assertEqual(feed_end(screen), feed)
                            self.assertEqual(len(transcript_rows(screen)), feed)
                            self.assertEqual(status(screen), "\n".join(persistent))
                            self.assertIn(f";{24 - len(persistent)}M".encode(), footer_click(screen, column=1))
                            self.assertIn(f";{24 - len(persistent)}M".encode(), footer_click(screen, marker="Archived"))
                            self.assertFalse(composing(screen.replace("╮", " "), draft))

    def test_chat_info_observes_fields_footer_and_fitted_folder(self):
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            from scenarios import chat_info_ready

        class Terminal:
            def __init__(self, lines):
                self.completed = "\n".join(lines)
                self.screen = self

            def wait(self, predicate, *, label):
                assert predicate(), label

        # The panel sits inside the composer box above the empty typing row; the footer is on the bottom rule.
        lines = ["History line 099", "TD4 history end", *composer_drawing(80, [
                 "   Effort          low", "   Permissions     run without asking",
                 "   Allowed tools   bash", "   Folder          …/long-parent/specimen",
                 "   Model           gpt-6-luna", "",
                 "   Rename     Archive     Copy last answer", "", ""], "Chat", "esc")]
        chat_info_ready(Terminal(lines), "specimen")
        for label in ("Effort", "Permissions", "Allowed tools", "Folder", "Model", "Rename", "Archive", "Copy last answer", "Chat", "esc"):
            with self.subTest(missing=label), self.assertRaisesRegex(AssertionError, "chat info fields and footer"):
                chat_info_ready(Terminal([line.replace(label, "missing") for line in lines]), "specimen")
        for label in ("Tools", "Loaded tools", "Model offer"):
            with self.subTest(misleading_tools_label=label), self.assertRaisesRegex(AssertionError, "chat info fields and footer"):
                chat_info_ready(Terminal([line.replace("Allowed tools", label) for line in lines]), "specimen")
        with self.assertRaisesRegex(AssertionError, "chat info fields and footer"):
            chat_info_ready(Terminal([line.replace("…/long-parent/specimen", "unavailable") for line in lines]), "specimen")
        for changed, expected in (
                ([*lines, " Chat                esc"], "single bottom info footer"),
                ([line.replace("…/long-parent/specimen", "…/long-parent/spec    ") for line in lines], "Folder retains basename"),
                ([*lines[:8], composer_drawing(80, ["not a gap"])[1], *lines[9:]], "chat info action separator")):
            with self.subTest(expected=expected), self.assertRaisesRegex(AssertionError, expected):
                chat_info_ready(Terminal(changed), "specimen")

    def test_all_navigation_vectors_keep_their_input_intent(self):
        rows = inventory()
        self.assertEqual(len(rows), 50)
        navigation = {row["name"]: row for row in rows if row["scenario"] == "navigation"}
        self.assertEqual(set(navigation), {
            "key-pgup", "key-pgdn", "key-shift-pgup", "key-shift-up",
            "key-up-csi", "key-up-ss3", "key-end-csi-f", "key-end-ss3-f",
            "key-end-csi-4", "key-esc", "chat-info"})
        self.assertTrue(navigation["chat-info"]["chat_info"])
        self.assertEqual(navigation["chat-info"]["chunks"][0]["hex"], "")
        self.assertEqual(navigation["chat-info"]["return_chunks"][0]["hex"], b"\x1b".hex())
        for name, encoded in (("key-up-csi", b"\x1b[A"), ("key-up-ss3", b"\x1bOA")):
            self.assertEqual(navigation[name]["recall"], "seed history")
            self.assertNotIn("back", navigation[name])
            self.assertEqual(navigation[name]["chunks"][0]["hex"], encoded.hex())
            self.assertEqual(navigation[name]["return_chunks"][0]["hex"], b"\x1b[B".hex())
        for name, encoded in (("key-end-csi-f", b"\x1b[F"),
                              ("key-end-ss3-f", b"\x1bOF"),
                              ("key-end-csi-4", b"\x1b[4~")):
            self.assertEqual(navigation[name]["return_chunks"][0]["hex"], encoded.hex())
        self.assertEqual([step["back"] for step in navigation["key-pgdn"]["middle"]], [{"pages": 1, "lines": 0}])
        self.assertEqual(navigation["key-shift-up"]["back"], {"pages": 1, "lines": 0})


class OverviewTests(unittest.TestCase):
    def test_expired_escape_requires_list_without_an_editor(self):
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            from scenarios import escaped_overview

        class Terminal:
            def __init__(self, frame):
                self.completed = frame
                self.screen = self

            def wait(self, predicate, *, label):
                assert predicate(), label

        frame = "     Chats  Archived     +\n     TD4 saved conversation\n     Settings"
        escaped_overview(Terminal(frame), "TD4 saved conversation")
        for marker in ("Chats  Archived", "TD4 saved conversation", "Settings"):
            with self.subTest(missing=marker), self.assertRaisesRegex(AssertionError, "overview after expired standalone Esc"):
                escaped_overview(Terminal(frame.replace(marker, "missing")), "TD4 saved conversation")
        with self.assertRaisesRegex(AssertionError, "overview after expired standalone Esc"):
            escaped_overview(Terminal(frame.replace("  TD4 saved conversation", "○ a1b2c3")),
                             "TD4 saved conversation")
        box = composer_drawing(30, ["ab"], "low")
        for editor, failure in (("What shall we work on?", "overview has an editor"),
                                ("\n".join(box), "overview has a composer"),
                                ("\n".join(row.translate(str.maketrans("─╮│╯", "-+|+")) for row in box),
                                 "overview has a composer"),
                                ("\n".join("sidebar".ljust(40) + "│ " + row for row in box), "overview has a composer")):
            with self.subTest(editor=editor), self.assertRaisesRegex(AssertionError, failure):
                escaped_overview(Terminal(frame + "\n" + editor), "TD4 saved conversation")


    def test_editor_reopen_waits_for_restored_draft_not_empty_chat_reference(self):
        from types import SimpleNamespace
        from unittest.mock import Mock, call
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            import scenarios

        tty = Mock()
        fixture = SimpleNamespace(answer=Mock(), terminal=lambda: tty, session="a1b2c3",
                                  endpoint=SimpleNamespace(requests=[]))
        row = next(row for row in inventory() if row["name"] == "bare-esc-expiry")
        self.assertEqual((row["reopen_draft"], row["reopen_caret"], row["expected"]), ("ab", 0, "Zab"))
        with patch.object(scenarios, "chunks") as chunked, patch.object(scenarios, "escaped_overview") as overview, \
                patch.object(scenarios, "assert_submitted") as submitted, patch.object(scenarios, "leave"):
            order = Mock()
            order.attach_mock(chunked, "chunks")
            order.attach_mock(tty.marker, "marker")
            scenarios.editor(fixture, row)
        # The notice proves the Esc arrived alone, so it must be seen before any Left is sent.
        esc_steps = [step for step in order.mock_calls if step != call.marker("TD4 saved conversation answer")][:3]
        self.assertEqual(esc_steps, [call.chunks(tty, row["chunks"]), call.marker("esc again to clear"),
                                     call.chunks(tty, row["leave_chunks"])])
        fixture.answer.assert_has_calls([call("TD4 saved conversation answer"), call("TD4 exact answer")])
        overview.assert_called_once_with(tty, "TD4 saved conversation")
        self.assertEqual(tty.send.call_args_list, [call(b"TD4 saved conversation\r"), call(b"\x1b[H\x1b[B\x1b[B\r")])
        self.assertEqual(tty.draft.call_args_list, [call("", 0), call("ab", 0), call("", 0)])
        self.assertEqual(tty.marker.call_args_list, [call("TD4 saved conversation answer"), call("esc again to clear"),
                                                     call("TD4 exact answer")])
        self.assertEqual(submitted.call_args_list, [
            call(fixture.endpoint.requests, ["TD4 saved conversation"]),
            call(fixture.endpoint.requests, ["TD4 saved conversation", "Zab"]),
            call(fixture.endpoint.requests, ["TD4 saved conversation", "Zab"]),
        ])


    def test_editor_without_reopen_keeps_single_exact_message(self):
        from types import SimpleNamespace
        from unittest.mock import Mock, call
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            import scenarios

        tty = Mock()
        fixture = SimpleNamespace(answer=Mock(), terminal=lambda: tty,
                                  endpoint=SimpleNamespace(requests=[]))
        row = next(row for row in inventory() if row["name"] == "ctrl-u")
        with patch.object(scenarios, "chunks") as sent, patch.object(scenarios, "escaped_overview") as overview, \
                patch.object(scenarios, "assert_submitted") as submitted, patch.object(scenarios, "leave"):
            scenarios.editor(fixture, row)
        fixture.answer.assert_called_once_with("TD4 exact answer")
        sent.assert_called_once_with(tty, row["chunks"])
        overview.assert_not_called()
        tty.send.assert_not_called()
        tty.draft.assert_called_once_with("", 0)
        self.assertEqual(submitted.call_args_list, [call(fixture.endpoint.requests, ["keep"])] * 2)


class ExitTests(unittest.TestCase):
    def test_leave_sends_ctrl_c_then_checks_restoration(self):
        with patch.object(sys, "argv", [sys.argv[0], sys.executable]):
            from scenarios import leave
        calls = []
        class Terminal:
            def send(self, data):
                calls.append(("send", data))
            def finish(self):
                calls.append(("finish",))
        leave(Terminal())
        self.assertEqual(calls, [("send", b"\x03"), ("finish",)])


class DriverTests(unittest.TestCase):
    def test_master_bytes_and_restoration(self):
        payload = b"A\x00\xff\r\x12\x1b[D\x1b[200~x\nY\x1b[201~"
        child = r'''
import os, sys, termios, tty
original = termios.tcgetattr(0)
try:
    tty.setraw(0)
    os.write(1, b'\x1b[?1049h\x1b[?2026hready\x1b[?2026l')
    data = b''
    while len(data) < int(sys.argv[1]):
        data += os.read(0, int(sys.argv[1]) - len(data))
    os.write(1, b'\x1b[?2026h\r\n' + data.hex().encode() + b'\x1b[?2026l')
finally:
    termios.tcsetattr(0, termios.TCSANOW, original)
    os.write(1, b'\x1b[?1049l\x1b[?2004l\x1b[?25h')
'''
        with tempfile.TemporaryDirectory() as directory:
            with DirectPty([sys.executable, "-c", child, str(len(payload))], env=os.environ,
                           cwd=directory, output=directory) as tty:
                tty.marker("ready")
                tty.send(payload)
                tty.finish()
            self.assertEqual((pathlib.Path(directory) / "input.bin").read_bytes(), payload)
            self.assertIn(payload.hex().encode(), (pathlib.Path(directory) / "output.bin").read_bytes())
            events = [json.loads(line) for line in (pathlib.Path(directory) / "events.jsonl").read_text().splitlines()]
            self.assertEqual([event["event"] for event in events], ["launch", "observed", "input", "retired"])

    def test_open_or_erased_frame_does_not_establish_readiness(self):
        screen = ScreenCapture()
        screen.feed(b"\x1b[?1049h\x1b[?2026hready")
        self.assertFalse(screen.reached("ready"), "open frame supplied readiness")
        screen.feed(b"\r\x1b[2Kgone\x1b[?2026l")
        self.assertFalse(screen.reached("ready"), "erased marker supplied readiness")
        screen.feed(b"\x1b[?2026h\r\x1b[2Kready\x1b[?2026l")
        self.assertTrue(screen.reached("ready"))

    def test_restoration_excludes_only_darwin_kernel_bits(self):
        import fcntl
        child = "import os; os.write(1, b'\\x1b[?1049l\\x1b[?2004l\\x1b[?25h')"
        for platform, delta, accepted in (
            ("darwin", 0x10000, True),
            ("linux", 0x10000, False),
            ("darwin", 0x10000 | os.O_NONBLOCK, False),
            ("darwin", 0x10000 | os.O_RDWR, False),
            ("darwin", 0x10000 | os.O_APPEND, False),
            ("darwin", 0x10000 | 0x200000, False),
            ("darwin", 0x1000, True),
            ("darwin", 0x1000 | 0x10000, True),
            ("linux", 0x1000, False),
            ("darwin", 0x1000 | os.O_NONBLOCK, False),
        ):
            with self.subTest(platform=platform, delta=hex(delta)), tempfile.TemporaryDirectory() as directory:
                with DirectPty([sys.executable, "-c", child], env=os.environ,
                               cwd=directory, output=directory) as tty:
                    real_fcntl = fcntl.fcntl
                    def flags(fd, command, *args):
                        value = real_fcntl(fd, command, *args)
                        return tty.flags ^ delta if fd == tty.slave and command == fcntl.F_GETFL else value
                    with patch("driver.sys.platform", platform), patch("driver.fcntl.fcntl", flags):
                        if accepted:
                            tty.finish()
                        else:
                            with self.assertRaisesRegex(AssertionError, "file flags"):
                                tty.finish()

    def test_primary_failure_survives_cleanup_and_child_retires(self):
        child = "import time; time.sleep(30)"
        with tempfile.TemporaryDirectory() as directory:
            tty = DirectPty([sys.executable, "-c", child], env=os.environ, cwd=directory, output=directory)
            with self.assertRaisesRegex(RuntimeError, "original body failure"):
                with tty:
                    raise RuntimeError("original body failure")
            self.assertIsNotNone(tty.process.poll())
            with self.assertRaises(OSError):
                os.fstat(tty.master)

    def test_pass_receipt_requires_successful_worker_exit(self):
        launch = subprocess.Popen
        for status in (0, 17, -signal.SIGTERM):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as directory:
                def child(args, **kwargs):
                    output = args[args.index("--output") + 1]
                    source = '''import json, os, pathlib, signal, sys
pathlib.Path(sys.argv[1], "result.json").write_text(json.dumps({"row": "probe", "status": "passed"}))
status = int(sys.argv[2])
if status < 0:
    os.kill(os.getpid(), -status)
sys.exit(status)
'''
                    return launch([sys.executable, "-c", source, output, str(status)], **kwargs)
                with patch("matrix.subprocess.Popen", child):
                    result = run_one(pathlib.Path(sys.executable), pathlib.Path(directory), {"name": "probe"})
                self.assertEqual(result["worker_exit"], status)
                self.assertEqual(result["status"], "passed" if status == 0 else "exit-receipt-mismatch")


if __name__ == "__main__":
    host_process.enter()
    unittest.main()
