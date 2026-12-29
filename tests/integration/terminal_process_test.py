
import errno
import fcntl
import json
import os
import pty
import resource
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest
from unittest.mock import patch

from host_process import stop_process, wait_for
import os_semantics
from terminal_process import (close_pty, CAPTURES, TerminalOutput, answers_to, capture_descriptors, open_pty,
                              register_capture, spawn, terminal_process)
from terminal_screen import ScreenCapture


DEVICE_ANSWER = b"\x1b[?62;22c"


class TerminalProcessTest(unittest.TestCase):
    def test_resize_reset_receipt_waits_for_full_paint_across_every_split(self):
        from terminal_screen import RESIZE_RESET

        paint = b"\x1b[?2026h\x1b[H + New chat\r\n Working row\r\n Finished row\r\n Waiting on you row\r\n Failed row\x1b[29;1H   Settings\x1b[?2026l"
        for split in range(len(RESIZE_RESET) + 1):
            with self.subTest(split=split):
                capture = ScreenCapture(140, 40)
                self.addCleanup(capture.free)
                capture.feed(b"\x1b[?1049h\x1b[?2026h\x1b[H What shall we work on?\x1b[?2026l")
                capture.resize(46, 30)
                before = capture.reset_generation
                capture.feed(b"\x1b[?2026h\x1b[4;2H" + "◜".encode() + b"\x1b[?2026l" + RESIZE_RESET[:split])
                self.assertEqual(capture.frame_reset_generation, before)
                capture.feed(RESIZE_RESET[split:] + paint[:-1])
                self.assertGreater(capture.reset_generation, before)
                self.assertEqual(capture.frame_reset_generation, before)
                capture.feed(paint[-1:])
                self.assertGreater(capture.frame_reset_generation, before)
                for text in ("New chat", "Working row", "Finished row", "Waiting on you row", "Failed row", "Settings"):
                    self.assertIn(text, capture.completed)
                for _ in range(10):
                    capture.feed(b"\x1b[?2026h\x1b[4;2H" + "◝".encode() + b"\x1b[?2026l")
                    self.assertEqual(capture.frame_reset_generation, capture.reset_generation)
                    self.assertIn("Working row", capture.completed)
                    self.assertIn("Finished row", capture.completed)

    def test_answer_writes_advance_only_by_the_bytes_each_write_accepted(self):
        from terminal_process import write_all

        report = b"\x1b[48;50;140;800;1120t"
        for split in range(1, len(report)):
            with self.subTest(split=split):
                written = []
                def short(fd, data):
                    accepted = bytes(data[:split]) if not written else bytes(data)
                    written.append(accepted)
                    return len(accepted)
                write_all(-1, report, write=short)
                self.assertEqual(b"".join(written), report)
                self.assertEqual(len(written), 2)
        with self.assertRaisesRegex(OSError, "no progress after 0 of"):
            write_all(-1, report, write=lambda fd, data: 0)
        def hung_up(fd, data):
            raise OSError(errno.EIO, "hung up")
        write_all(-1, report, write=hung_up)
        read, write = os.pipe()
        self.addCleanup(os.close, read)
        self.addCleanup(os.close, write)
        attempts = []
        def busy_once(fd, data):
            attempts.append(bytes(data))
            if len(attempts) == 1:
                raise BlockingIOError(errno.EAGAIN, "busy")
            return os.write(fd, data)
        write_all(write, report, write=busy_once)
        self.assertEqual(os.read(read, 64), report)
        self.assertEqual(attempts, [report, report])

    def test_live_resize_publishes_the_kernel_size_before_its_report_and_waits_for_the_repaint(self):
        from terminal_process import resize_live
        from terminal_screen import RESIZE_RESET

        master, slave = open_pty(80, 24)
        self.addCleanup(close_pty, slave)
        self.addCleanup(close_pty, master)
        replies = []
        def reply(data):
            rows, columns, width, height = struct.unpack("HHHH", fcntl.ioctl(master, termios.TIOCGWINSZ, b"\0" * 8))
            replies.append(((columns, rows, width, height), bytes(data)))
        capture = ScreenCapture(80, 24, reply=reply)
        self.addCleanup(capture.free)
        capture.feed(b"\x1b[?2048h\x1b[?2026h\x1b[H narrow\x1b[?2026l")
        capture.answer()
        replies.clear()
        before = capture.reset_generation
        os.write(slave, RESIZE_RESET + b"\x1b[?2026h\x1b[H wide repaint\x1b[?2026l")
        screen = resize_live(master, capture, 140, 50)
        self.assertEqual(replies, [((140, 50, 1120, 800), b"\x1b[48;50;140;800;1120t")])
        self.assertGreater(capture.frame_reset_generation, before)
        self.assertIn("wide repaint", screen)
        self.assertEqual((capture.frame.columns, capture.frame.lines), (140, 50))

    def test_live_resize_settles_and_refuses_a_frame_still_drawn_at_the_old_width(self):
        import re
        import tty
        from human_cli_fixture import resize_live
        from terminal_screen import FENCE_BASE, RESIZE_RESET, SETTLED_PREFIX

        for drawn, accepted in ((b"w" * 120, True), (b"narrow", False)):
            with self.subTest(drawn=drawn[:8], accepted=accepted):
                master, slave = open_pty(80, 24)
                self.addCleanup(close_pty, slave)
                self.addCleanup(close_pty, master)
                tty.setraw(slave)
                capture = ScreenCapture(80, 24, reply=lambda data: None)
                self.addCleanup(capture.free)
                os.write(slave, RESIZE_RESET + b"\x1b[?2026h\x1b[H" + drawn + b"\x1b[?2026l")

                def settle():
                    keys = b""
                    while not (fence := re.search(rb"\x1b\[(\d+)u", keys)):
                        keys += os.read(slave, 64)
                    os.write(slave, SETTLED_PREFIX + str(int(fence[1]) - FENCE_BASE).encode() + b"\x1b\\")
                answerer = threading.Thread(target=settle)
                answerer.start()
                try:
                    if accepted:
                        self.assertIn("w" * 120, resize_live(master, 140, 50, capture=capture, timeout=5))
                    else:
                        with self.assertRaisesRegex(AssertionError, "old width"):
                            resize_live(master, 140, 50, capture=capture, timeout=5)
                finally:
                    answerer.join(timeout=5)

    def test_chat_info_footer_does_not_confuse_folder_suffix_with_escape(self):
        from human_cli_fixture import assert_chat_info_layout
        from terminal_screen import composer_drawing

        screen = "\n".join(composer_drawing(46, ["   Effort          low", "   Folder          /home/user/rui-esc",
                                                 "", "   Rename     Archive     Copy last answer", "", ""], "Chat", "esc"))
        assert_chat_info_layout(screen)
        with self.assertRaisesRegex(AssertionError, "one plain panel footer"):
            assert_chat_info_layout(screen + "\n Duplicate esc")

    def test_composer_oracles_follow_the_box_in_either_pane(self):
        from terminal_screen import BOX_TEXT_INSET, composer_drawing, composer_empty, composer_ready

        for prefix in ("", *(left + divider + " " for left in ("list text".ljust(40), "中" + " " * 38)
                                   for divider in ("┆", "│", "|"))):
            for text, caret in (("café", 4), ("x │ y", 5)):
                with self.subTest(prefix=prefix, text=text):
                    column = len(prefix) + (1 if prefix.startswith("中") else 0)

                    def paint(draft):
                        rows = [prefix + row for row in composer_drawing(30, [draft])]
                        return ("\x1b[?2026h\x1b[2J\x1b[H" + "\r\n".join([text, *rows])
                                + f"\x1b[3;{column + BOX_TEXT_INSET + len(draft) + 1}H\x1b[?2026l").encode()

                    capture = ScreenCapture(columns=80, rows=5)
                    self.assertFalse(capture.draft("", 0))
                    capture.feed(paint(text))
                    cursor = capture.screen.cursor
                    self.assertTrue(capture.draft(text, caret))
                    self.assertFalse(capture.draft(text, caret - 1))
                    self.assertFalse(capture.draft("wrong", caret))
                    self.assertTrue(composer_ready(capture.completed, cursor.x, cursor.y))
                    self.assertFalse(composer_ready(capture.completed, cursor.x, cursor.y - 1))
                    self.assertFalse(composer_empty(capture.completed, cursor.y))
                    capture.feed(paint(""))
                    self.assertTrue(capture.draft("", 0))
                    self.assertTrue(composer_empty(capture.completed, capture.screen.cursor.y))
                    capture.feed(b"\x1b[C")
                    self.assertFalse(capture.draft("", 0))


    def test_composer_box_follows_rendered_edges(self):
        from human_cli_fixture import footer_click
        from terminal_screen import (BOX_BOTTOM_LEFT, BOX_BOTTOM_RIGHT, BOX_TOP_LEFT, BOX_TOP_RIGHT, HORIZONTAL_RULE,
                                     VERTICAL_DIVIDER, chat_footer_row, composer_box, composer_bounds, composer_line,
                                     footer_text, pane_content)

        left = " " * 40

        def line(pane):
            return left + VERTICAL_DIVIDER + pane.ljust(32)

        def bottom(width, facts, chip):
            lead = "─ " + facts + " "
            tail = " " + chip + " " + HORIZONTAL_RULE
            return (BOX_BOTTOM_LEFT + lead + HORIZONTAL_RULE * (width - 2 - len(lead) - len(tail)) + tail
                    + BOX_BOTTOM_RIGHT)

        top = BOX_TOP_LEFT + HORIZONTAL_RULE * 30 + BOX_TOP_RIGHT
        text = VERTICAL_DIVIDER + " " + "literal │ and +".ljust(28) + " " + VERTICAL_DIVIDER
        screen = "\n".join((line(" feed text"), line(top), line(text), line(bottom(32, "model · low", "▪ stop"))))
        self.assertEqual(composer_bounds(screen), (1, 3))
        self.assertEqual(composer_line(screen, 2).rstrip(), text)
        self.assertEqual(composer_box(screen), (1, 3, 43, ("literal │ and +",), True))
        self.assertEqual(chat_footer_row(screen), 3)
        self.assertEqual(footer_text(screen), "model · low" + " " * 9 + "▪ stop")
        self.assertEqual(footer_click(screen, marker="model"), b"\x1b[<0;45;4M\x1b[<0;45;4m")
        self.assertEqual(footer_click(screen, column=70), b"\x1b[<0;71;4M\x1b[<0;71;4m")
        with self.assertRaises(AssertionError):
            footer_click(screen, column=73)
        self.assertEqual(pane_content(top), top)
        self.assertIsNone(composer_bounds("\n".join((line(top), line("draft")))))
        narrow_row = VERTICAL_DIVIDER + " " + "literal │ and +".ljust(16) + " " + VERTICAL_DIVIDER
        narrow = "\n".join((
            BOX_TOP_LEFT + HORIZONTAL_RULE * 18 + BOX_TOP_RIGHT,
            narrow_row,
            bottom(20, "low", "▪ stop"),
        ))
        self.assertEqual(composer_bounds(narrow), (0, 2))
        self.assertEqual(composer_line(narrow, 1), narrow_row)
        self.assertEqual(composer_box(narrow), (0, 2, 2, ("literal │ and +",), True))
        self.assertEqual(chat_footer_row(narrow), 2)
        self.assertEqual(footer_text(narrow), "low" + " " * 5 + "▪ stop")
        self.assertIsNone(composer_bounds(HORIZONTAL_RULE * 20 + "x\n" + HORIZONTAL_RULE * 20))

    def test_composer_box_reads_each_drawing_from_its_left_edge(self):
        from terminal_screen import composer_box, composer_drawing, composer_text

        ascii_box = str.maketrans("─╭╮│╰╯", "-++|++")
        sidebar = "   Settings".ljust(40) + "│"
        for name, lines, expected in (
                ("narrow", composer_drawing(30, ["first", "  indented second"], "low"),
                 (0, 3, 2, ("first", "  indented second"), True)),
                ("title", [("╭" + "─" * 16 + " Fix retry ─╮"), *composer_drawing(30, ["draft"], "low")[1:]],
                 (0, 2, 2, ("draft",), True)),
                ("name over the lead", ["╭ emp…─╮", "│      │", "╰─ ‹ ──╯"], (0, 2, 2, ("",), True)),
                ("ascii", [line.translate(ascii_box) for line in composer_drawing(30, ["a | b"], "gpt-6-sol . low")],
                 (0, 2, 2, ("a | b",), True)),
                ("wide", ["─" * 40 + "│" + "       " + composer_drawing(30)[0],
                          *(sidebar + "       " + line for line in composer_drawing(30, ["中 draft"], "low")[1:])],
                 (0, 2, 50, ("中 draft",), True)),
                ("lowest", [*composer_drawing(30, ["quoted"]), *composer_drawing(30, ["draft"], "low")],
                 (3, 5, 2, ("draft",), True)),
                ("open left", ["─" * 29 + "╮", "draft".ljust(29) + "│", "── low " + "─" * 22 + "╯"],
                 (0, 2, 0, ("draft",), True)),
                ("open left ascii", ["-" * 29 + "+", "a | b".ljust(29) + "|", "-- low " + "-" * 22 + "+"],
                 (0, 2, 0, ("a | b",), True)),
                ("open left wide", [sidebar + "  " + "─" * 29 + "╮", sidebar + "  " + "中 draft".ljust(28) + "│",
                                    sidebar + "  " + "── low " + "─" * 22 + "╯"],
                 (0, 2, 43, ("中 draft",), True)),
                ("legacy", ["feed", " " + "─" * 29, " › draft", "   more", " " + "─" * 29, " model · low"],
                 (1, 4, 0, ("draft", "more"), False))):
            with self.subTest(name=name):
                screen = "\n".join(lines)
                self.assertEqual(composer_box(screen), expected)
                self.assertEqual(composer_text(screen), "\n".join(expected[3]))
        broken = composer_drawing(30, ["draft"], "low")
        for name, lines in (("ragged side", [broken[0], "│ draft".ljust(28) + "│", broken[2]]),
                            ("no side", [broken[0], "draft", broken[2]]),
                            ("no top", broken[1:]),
                            ("text before the edge", [broken[0], "x " + broken[1], broken[2]])):
            with self.subTest(name=name):
                self.assertIsNone(composer_box("\n".join(lines)))

    def test_split_pane_row_handles_rendered_dividers_and_unsplit_text(self):
        from human_cli_fixture import split_pane_row

        for horizontal, vertical, crossing, ending in (("┄", "┆", "┼", "┤"), ("─", "│", "┼", "┤"), ("-", "|", "+", "+")):
            sidebar = horizontal * 40
            for glyph, pane in ((crossing, horizontal * 30), (ending, " " * 30)):
                with self.subTest(glyph=glyph, pane=pane):
                    self.assertEqual(split_pane_row(sidebar + glyph + pane), (sidebar, glyph, pane))
            self.assertEqual(split_pane_row(" " * 40 + vertical + " › literal │ +"),
                             (" " * 40, vertical, " › literal │ +"))
            self.assertEqual(split_pane_row(horizontal * 46), ("", "", horizontal * 46))
        for column in (12, 20, 35):
            for glyph in ("┆", "│", "|", "┼", "┤", "+"):
                left = "中" + " " * (column - 2)
                self.assertEqual(split_pane_row(left + glyph + " pane", column), (left, glyph, " pane"))
                self.assertEqual(split_pane_row(left + glyph + " pane", column - 1), ("", "", left + glyph + " pane"))
        self.assertEqual(split_pane_row("中" + " " * 38 + "| pane"), ("中" + " " * 38, "|", " pane"))
        for left, right in (("╭", "╮"), ("│", "│"), ("╰", "╯"), ("+", "+"), ("|", "|")):
            card = left + "─ Chats ".ljust(38) + right
            for split in (None, 39):
                self.assertEqual(split_pane_row(card + " " + "  ╭─ pane", split), (card[:-1], right + " ", "  ╭─ pane"))
            self.assertEqual(split_pane_row(card), ("", "", card))
            self.assertEqual(split_pane_row(card + "x pane"), ("", "", card + "x pane"))
        self.assertEqual(split_pane_row("│ " + "中" * 18 + " │  pane"), ("│ " + "中" * 18 + " ", "│ ", " pane"))
        for text in (" › literal │ + ┼ ┤", " > literal │ +", "   + New chat", "plain | text",
                     "   │ ◌ Second peer task" + " " * 60 + "now", "   ╰ ◜ First peer task",
                     "   │ │ ╰ ◌ nested", "  ┆ a quoted line in a full-width chat",
                     " " * 39 + "│ a tree guide one column early", " " * 40 + "+ plain text"):
            self.assertEqual(split_pane_row(text), ("", "", text))

    def test_terminal_columns_agree_at_card_and_ordinary_dividers(self):
        from terminal_screen import cell_width, split_pane_row

        capture = ScreenCapture(80, 4)
        self.addCleanup(capture.free)
        for glyph, width in (("\u0301", 0), ("\u0301x", 1)):
            capture.feed(f"\x1b[?2027h\x1b[?2026h\x1b[H{glyph}\x1b[?2026l".encode())
            self.assertEqual(capture.frame.cursor.x, width)
            self.assertEqual(cell_width(glyph), width)
            self.assertEqual(split_pane_row(glyph), ("", "", glyph))
        for glyph, width in (("a", 1), ("界", 2), ("e\u0301", 1), ("界\u0301", 2), ("👩‍🚀", 2), ("👍🏽", 2)):
            for start, column, divider in (("x", 40, "│"), ("│", 39, "│ ")):
                with self.subTest(glyph=glyph, column=column):
                    left = start + " " * (column - width - 1) + glyph
                    row = left + divider + "chat"
                    capture.feed(f"\x1b[?2027h\x1b[?2026h\x1b[H{row}\x1b[?2026l".encode())
                    self.assertEqual(capture.frame.cells[0][column].data, "│")
                    self.assertEqual(capture.frame.cursor.x, 45)
                    self.assertEqual(cell_width(left), column)
                    self.assertEqual(cell_width(row), 45)
                    self.assertEqual(split_pane_row(row), (left, divider, "chat"))

    def test_conversation_text_preserves_content_across_panes(self):
        from human_cli_fixture import conversation_text

        sidebar = "list".ljust(40)
        self.assertEqual(conversation_text(f"{sidebar}│  › line1    01:23\n{sidebar}│    line2\n{' ' * 40}│  edited 2"),
                         "› line1    01:23\n  line2\nedited 2")
        self.assertEqual(conversation_text(" › narrow\n   continued"), "› narrow\n  continued")

        self.assertEqual(conversation_text("list".ljust(40) + "│  message │ ┼ ┤ +\n › literal │ +"),
                         "message │ ┼ ┤ +\n› literal │ +")
        self.assertEqual(conversation_text(" " * 40 + "|  message + |"), "message + |")

    def test_draft_oracle_matches_empty_placeholder_without_losing_text_or_caret(self):
        from types import SimpleNamespace
        import unicodedata
        from terminal_screen import BOX_TEXT_INSET, PLACEHOLDER, Cell, composer_drawing

        def capture(prefix, text, caret, *, quiet=False, colour=8, faint=False):
            top, row, bottom = composer_drawing(30, [text])
            lead = "".join(prefix)
            typed = len(prefix) + BOX_TEXT_INSET
            current = ScreenCapture.__new__(ScreenCapture)
            current.synchronized, current.generation = False, 1
            current.completed = "\n".join([" › earlier message", lead + top, lead + row, lead + bottom])
            cells = [Cell(value, 7, False) for value in [*prefix, *row]]
            if quiet:
                for index in range(typed, typed + len(text)):
                    cells[index] = cells[index]._replace(fg=colour, faint=faint)
            current.completed_cells = [[], [], cells, []]
            current.view = SimpleNamespace(cursor=SimpleNamespace(x=typed + caret, y=2))
            return current

        for prefix in ([], *(left + [divider, " "] for left in (["l"] + [" "] * 39, ["中", ""] + [" "] * 38)
                             for divider in ("┆", "│", "|"))):
            for text in ("", "kept", "café", "é", PLACEHOLDER):
                normalized = unicodedata.normalize("NFC", text)
                caret = len(normalized)
                for drawn in (("", PLACEHOLDER) if not text else (normalized,)):
                    with self.subTest(prefix=prefix, text=text, drawn=drawn):
                        current = capture(prefix, drawn, caret, quiet=not text and drawn == PLACEHOLDER)
                        self.assertTrue(current.draft(text, caret))
                        self.assertFalse(current.draft(text, caret - 1))
                        self.assertFalse(current.draft("wrong", caret))
                        if text:
                            self.assertFalse(current.draft("", 0))
        literal = capture([], PLACEHOLDER, 0)
        self.assertTrue(literal.draft(PLACEHOLDER, 0))
        self.assertFalse(literal.draft("", 0), "typed text that reads like the placeholder is not an empty editor")
        self.assertFalse(capture([], PLACEHOLDER, 0, quiet=True, colour=7).draft("", 0))
        self.assertTrue(capture([], PLACEHOLDER, 0, quiet=True, colour=7, faint=True).draft("", 0))
        self.assertFalse(capture([], PLACEHOLDER, 1, quiet=True).draft("", 1))
        current = capture([], PLACEHOLDER, 0, quiet=True)
        current.synchronized = True
        self.assertFalse(current.draft("", 0))
        current.synchronized, current.generation = False, 0
        self.assertFalse(current.draft("", 0))
        current.generation, current.completed = 1, current.completed + "\nOpening…"
        self.assertFalse(current.draft("", 0))
        outside = capture([], "kept", 4)
        outside.view.cursor.y = 3
        self.assertFalse(outside.draft("kept", 4), "the cursor on the bottom rule is not in the composer")

    def test_draft_checks_distinguish_hidden_rows_from_the_chat_title(self):
        from terminal_screen import composer_drawing, composer_empty

        capture = ScreenCapture(60, 4)
        self.addCleanup(capture.free)
        label = " ↑ 3 more lines "
        centered = label.center(58, "─")
        beside_marker = ("─" + label).ljust(27, "─") + " ↓ ".ljust(31, "─")
        title = label.rjust(57, "─") + "─"
        for rule, complete in ((centered, False), (beside_marker, False), (title, True)):
            rows = composer_drawing(60)
            rows[0] = "╭" + rule + "╮"
            screen = "\r\n".join(rows)
            capture.feed(f"\x1b[?2026h\x1b[H{screen}\x1b[2;3H\x1b[?2026l".encode())
            self.assertEqual(capture.draft("", 0), complete, rule)
            self.assertEqual(composer_empty(capture.completed, 1), complete, rule)

    def test_committed_graphemes_set_the_draft_edges_and_caret(self):
        for prefix, column in (("", 2), ("👩‍🚀" * 20 + "│", 43)):
            for glyph in ("🚀", "👩‍🚀", "👍🏽"):
                with self.subTest(prefix=prefix, glyph=glyph):
                    capture = ScreenCapture(90, 4)
                    self.addCleanup(capture.free)
                    rows = ["╭" + "─" * 28 + "╮", "│ " + glyph + " " * 25 + "│", "╰" + "─" * 28 + "╯"]
                    screen = "\r\n".join(prefix + row for row in rows)
                    for shift in (-1, 1, 0):
                        capture.feed(f"\x1b[?2027h\x1b[?2026h\x1b[H{screen}\x1b[2;{column + 3 + shift}H\x1b[?2026l".encode())
                        self.assertEqual(capture.draft(glyph, 2), shift == 0)

    def test_empty_composer_accepts_placeholder_in_the_focused_pane(self):
        from terminal_screen import composer_drawing, composer_empty

        for prefix in ("", "list text".ljust(40) + "│ ", "中" + " " * 38 + "│ "):
            for text in ("", "What shall we work on?", "/copy", "draft", "What shall we work on? extra", "x │ y"):
                with self.subTest(prefix=prefix, text=text):
                    screen = "\n".join([" › earlier message", *(prefix + row for row in composer_drawing(40, [text]))])
                    self.assertEqual(composer_empty(screen, 2), text in ("", "What shall we work on?"))
                    self.assertFalse(composer_empty(screen, 1))
        self.assertFalse(composer_empty("   + New chat\n     Settings", 0))

    def test_empty_composer_checks_the_whole_wrapped_command(self):
        from terminal_screen import composer_drawing, composer_empty, composer_text, shown

        leaf = "t" * 52 + 'xgws80mk/spaced store"'
        command = '/setup --store "/tmp/rui-human-cli.' + leaf
        rows = ['/setup --store', '"/tmp/rui-human-cli.', leaf, '']
        for prefix in ("", "Chats".ljust(40) + "│ "):
            with self.subTest(prefix=prefix):
                screen = "\n".join(prefix + row for row in composer_drawing(78, rows))
                self.assertTrue(shown(command, composer_text(screen)))
                self.assertFalse(shown(command + "x", composer_text(screen)))
                self.assertFalse(composer_empty(screen, 4))
                self.assertFalse(composer_empty(screen, 5))
                empty = "\n".join(prefix + row for row in composer_drawing(78, [""]))
                self.assertTrue(composer_empty(empty, 1))

    def test_command_frame_waits_past_placeholder_for_typed_command_and_reply(self):
        from human_cli_fixture import command_frame
        from types import SimpleNamespace

        from terminal_screen import BOX_TEXT_INSET, composer_drawing

        initial = "\n".join(composer_drawing(60, ["What shall we work on?"], "‹ gpt-6-sol · low"))
        typed = "\n".join(composer_drawing(60, ["/copy"], "‹ gpt-6-sol · low"))
        reply = "\n".join(composer_drawing(60, ["What shall we work on?"], "‹ gpt-6-sol · low", "No answer to copy"))
        frames = iter((initial, typed, reply))
        events = []
        capture = SimpleNamespace(completed=initial, listener=None)

        def feed(_chunk):
            capture.completed = next(frames)
            events.append(capture.completed)
            capture.listener(capture.completed, BOX_TEXT_INSET, 1)

        capture.feed = feed
        with patch("human_cli_fixture.terminal_capture", return_value=capture), \
                patch("human_cli_fixture.os.write", side_effect=lambda fd, data: events.append(data)), \
                patch("human_cli_fixture.os.read", return_value=b"committed frame"), \
                patch("human_cli_fixture.select.select", return_value=([17], [], [])):
            self.assertEqual(command_frame(17, "/copy", lambda screen: "No answer to copy" in screen), reply)
        self.assertEqual(events, [b"/copy", initial, typed, b"\r", reply])
        self.assertIsNone(capture.listener)

    def test_overview_oracle_requires_list_footer_without_editor(self):
        from human_cli_fixture import overview_frame
        from terminal_screen import composer_drawing

        with patch("human_cli_fixture.keyed_frame") as keyed:
            overview_frame(17, lambda screen: "Settings" in screen)
        predicate = keyed.call_args.args[2]
        listed = "     Chats  Archived\n     Settings"
        self.assertTrue(predicate(listed, 0, 0))
        for bottom in ("╰──── Settings ──────── 14 MB ─╯", "╰──── Settings ────────────────╯", "╰──── Settings ───────── 14 MB ╯"):
            card = ["╭──── Chats  Archived ───── + ─╮", "│   ● Asks before running  now │", bottom]
            self.assertEqual({len(row) for row in card}, {32})
            self.assertTrue(predicate("\n".join(card), 0, 0), card)
        self.assertFalse(predicate(listed.replace("Settings", ""), 0, 0))
        box = composer_drawing(30, ["draft"], "low")
        self.assertFalse(predicate(listed + "\n" + "\n".join(box), 0, 3))
        self.assertFalse(predicate(listed + "\n" + "\n".join(" " * 40 + "| " + row.translate(str.maketrans("─╭╮│╰╯", "-++|++"))
                                                              for row in box), 42, 3))
        self.assertFalse(predicate("\n".join(box) + "\ngpt-6-luna", 0, 1))

    def test_overview_title_refuses_a_frame_whose_settings_dialog_is_still_open(self):
        from human_cli_fixture import overview_title

        closed = "\n     Chats  Archived\n   No chats yet.\n     Settings            26 MB"
        self.assertTrue(overview_title(closed))
        for gap_width in (5, 90):
            with self.subTest(gap_width=gap_width):
                gap = " " * gap_width
                dialog = ("\n" + " " * 20 + "╭─ Settings " + "─" * gap_width + "╮"
                          + "\n" + " " * 20 + "│  Rui" + gap + "      │"
                          + "\n" + " " * 20 + "╰" + "─" * gap_width + "──── esc ─╯")
                self.assertFalse(overview_title(dialog))
        for text in ("   Settings esc regression", " Settings esc extra", " Model esc"):
            with self.subTest(chat=text):
                self.assertTrue(overview_title(closed + "\n" + text))

    def test_app_settings_open_recognizes_only_the_settings_dialog_box(self):
        from human_cli_fixture import app_settings_open

        with patch("human_cli_fixture.overview_frame") as overview, \
                patch("human_cli_fixture.panel_frame") as panel:
            app_settings_open(17)
        self.assertEqual(overview.call_args.args[2], b"\x1b[F")
        self.assertEqual(panel.call_args.args[2], b"\r")
        accept = panel.call_args.args[1]
        for unicode in (True, False):
            def frame(top, bottom):
                drawn = " " * 10 + top + "\n" + " " * 10 + "│   Rui" + " " * 20 + "│\n" + " " * 10 + bottom + "  "
                return drawn if unicode else drawn.translate(str.maketrans("─╭╮│╰╯", "-++|++"))
            with self.subTest(unicode=unicode):
                self.assertTrue(accept(frame("╭─ Settings ───────────────╮", "╰───────────────────── esc ─╯")))
                for top, bottom in (("╭─ Settings ───╮", "╰────────────╯"), ("╭──────────────╮", "╰──────── esc ─╯"),
                                    ("╭─ Keys ───────╮", "╰──────── esc ─╯"), ("╭─ Settings extra ─╮", "╰──── esc ─╯")):
                    self.assertFalse(accept(frame(top, bottom)))
        self.assertFalse(accept("body\n Settings     esc"))

    def test_overview_retained_notice_requires_explicit_relaxation_and_complete_list(self):
        from human_cli_fixture import overview_frame
        from terminal_screen import composer_drawing

        for notice in ("Sign-in saved; couldn't save default", "Not created: NotDir"):
            with self.subTest(notice=notice):
                accept = lambda screen: notice in screen
                with patch("human_cli_fixture.keyed_frame") as keyed:
                    overview_frame(17, accept)
                strict = keyed.call_args.args[2]
                with patch("human_cli_fixture.keyed_frame") as keyed:
                    overview_frame(17, accept, ready=False)
                relaxed = keyed.call_args.args[2]
                frame = "     Chats  Archived\n     Settings\n" + notice
                self.assertTrue(strict(frame, 0, 0))
                self.assertTrue(relaxed(frame, 0, 0))
                for marker in ("Chats  Archived", "Settings", notice):
                    self.assertFalse(relaxed(frame.replace(marker, "missing"), 0, 0))
                box = composer_drawing(30, ["draft"], "low")
                for editor in ("What shall we work on?", "\n".join(box),
                               "\n".join(row.translate(str.maketrans("─╭╮│╰╯", "-++|++")) for row in box),
                               "\n".join("sidebar".ljust(40) + "│ " + row for row in box)):
                    self.assertFalse(relaxed(frame + "\n" + editor, 3, 3))

    def test_screen_theme_queries_keep_defaults_and_report_light_terminal(self):
        replies = []
        default = ScreenCapture(8, 2, reply=replies.append)
        default.feed(b"\x1b]11;?\x1b\\\x1b[?996n")
        self.assertEqual(replies, [b"\x1b]11;rgb:2828/2c2c/3434\x1b\\", b"\x1b[?997;1n"])
        replies.clear()
        day = ScreenCapture(8, 2, reply=replies.append, background=(243, 238, 226),
                            foreground=(47, 43, 37), color_scheme="light")
        day.feed(b"\x1b]10;?\x1b\\\x1b]11;?\x1b\\\x1b[?996n")
        self.assertEqual(replies, [b"\x1b]10;rgb:2f2f/2b2b/2525\x1b\\",
                                   b"\x1b]11;rgb:f3f3/eeee/e2e2\x1b\\", b"\x1b[?997;2n"])
        day.feed(b"\x1b[?2026hX\x1b[?2026l")
        self.assertEqual((day.frame.background, day.frame.foreground), ("f3eee2", "2f2b25"))
        with self.assertRaises(ValueError):
            ScreenCapture(color_scheme="sepia")

    def test_settled_report_names_the_frame_before_it_in_any_split(self):
        from terminal_screen import SETTLED_PREFIX
        stream = (b"\x1b[?2026h\x1b[H\x1b[2JBEFORE\x1b[?2026l" + SETTLED_PREFIX + b"7\x1b\\"
                  + b"\x1b[?2026h\x1b[H\x1b[2JAFTER\x1b[?2026l")
        for split in range(len(stream) + 1):
            capture = ScreenCapture(8, 2)
            capture.feed(stream[:split])
            capture.feed(stream[split:])
            self.assertEqual((capture.settled, capture.settled_frame.split("\n")[0]), (7, "BEFORE"))
            self.assertIn("AFTER", capture.completed)
            self.assertNotIn("7777", capture.plain)

    def test_held_report_explains_the_withheld_state_in_any_split(self):
        from terminal_screen import HELD_PREFIX
        explanation = b"fence=3;reported=2;held=running;running=1"
        stream = (b"\x1b[?2026h\x1b[H\x1b[2JBEFORE\x1b[?2026l" + HELD_PREFIX + explanation + b"\x1b\\"
                  + b"\x1b[?2026h\x1b[H\x1b[2JAFTER\x1b[?2026l")
        for split in range(len(stream) + 1):
            capture = ScreenCapture(8, 2)
            capture.feed(stream[:split])
            capture.feed(stream[split:])
            self.assertEqual(capture.held, explanation.decode())
            self.assertIn("AFTER", capture.completed)
            self.assertNotIn("7777", capture.plain)
            self.assertNotIn("fence=3", capture.plain)

    def test_committed_style_resolves_native_palette_and_blank_backgrounds(self):
        from terminal_screen import Cell
        self.assertEqual(Cell("X", None, False), Cell("X", None, False, False))
        capture = ScreenCapture(12, 3, foreground=(47, 43, 37), background=(243, 238, 226))
        capture.feed(b"\x1b]4;1;rgb:12/34/56\x1b\\"
                     b"\x1b[?2026h\x1b[38;5;1;48;2;1;2;3;1;2;3;4:3;7;9;53mX"
                     b"\x1b[0;48;2;4;5;6m\x1b[K\x1b[?25l\x1b[?2026l")
        frame = capture.frame
        cell = frame.cells[0][0]
        self.assertEqual(cell.fg, 1)
        self.assertEqual((cell.fg_rgb, cell.bg), ("123456", "010203"))
        self.assertEqual(frame.colors(cell), ("010203", "123456"))
        self.assertTrue(all((cell.bold, cell.reverse, cell.italic, cell.faint, cell.strike, cell.overline)))
        self.assertEqual(cell.underline, 3)
        self.assertEqual(frame.cells[0][1].bg, "040506")
        self.assertFalse(frame.visible)
        self.assertEqual((frame.cursor.x, frame.cursor.y), (1, 0))
        capture.feed(b"\x1b[?2026h\x1b[0mY\x1b[?25h\x1b[?2026l")
        self.assertEqual(frame.cells[0][1].data, " ")
        self.assertTrue(capture.frame.visible)
        self.assertEqual(capture.frame.cells[0][1].data, "Y")

    def test_mouse_encoder_obeys_terminal_modes_and_held_button(self):
        capture = ScreenCapture()
        for action in ("press", "release", "move", "wheel-up", "wheel-down"):
            self.assertEqual(capture.mouse(action, 2, 3), b"")
        capture.feed(b"\x1b[?1000h")
        self.assertEqual(capture.mouse("press", 2, 3), b"\x1b[M #$")
        self.assertEqual(capture.mouse("release", 2, 3), b"\x1b[M##$")
        self.assertEqual(capture.mouse("move", 2, 3), b"")
        capture.feed(b"\x1b[?1000l\x1b[?1002h\x1b[?1006h")
        self.assertEqual(capture.mouse("press", 2, 3), b"\x1b[<0;3;4M")
        self.assertEqual(capture.mouse("release", 2, 3), b"\x1b[<0;3;4m")
        self.assertEqual(capture.mouse("press", 2, 3, "right"), b"\x1b[<2;3;4M")
        self.assertEqual(capture.mouse("press", 2, 3, "middle"), b"\x1b[<1;3;4M")
        self.assertEqual(capture.mouse("move", 2, 3), b"")
        self.assertEqual(capture.mouse("move", 2, 3, pressed=True), b"\x1b[<32;3;4M")
        self.assertEqual(capture.mouse("wheel-up", 2, 3), b"\x1b[<64;3;4M")
        self.assertEqual(capture.mouse("wheel-down", 2, 3), b"\x1b[<65;3;4M")
        capture.feed(b"\x1b[?1002l\x1b[?1003h")
        self.assertEqual(capture.mouse("move", 2, 3), b"\x1b[<35;3;4M")
        capture.feed(b"\x1b[?1003l")
        self.assertEqual(capture.mouse("press", 2, 3), b"")

    def setUp(self):
        self.descriptors = []
        real_openpty = pty.openpty

        def allocate():
            pair = real_openpty()
            self.descriptors.extend(pair)
            return pair

        self.allocation = patch("terminal_process.pty.openpty", side_effect=allocate)
        self.allocation.start()
        self.addCleanup(self.close_descriptors)

    def close_descriptors(self):
        self.allocation.stop()
        for fd in self.descriptors:
            try:
                close_pty(fd)
            except OSError as error:
                if error.errno != errno.EBADF:
                    raise

    def assert_descriptors_closed(self):
        self.assertEqual(len(self.descriptors), 2)
        for fd in self.descriptors:
            with self.assertRaises(OSError) as raised:
                os.fstat(fd)
            self.assertEqual(raised.exception.errno, errno.EBADF)

    def test_background_collection_drains_exited_job_before_releasing_slave(self):
        received, observation = bytearray(), {}
        completed = threading.Event()
        program = "import os, tty; tty.setraw(0); os.write(1, b'Detached. Host work continues.')"
        with terminal_process([sys.executable, "-c", program], env=os.environ) as (process, master):
            self.assertEqual(process.wait(timeout=5), 0)
            slave = self.descriptors[1]

            def collected(error):
                observation.update(error=error, data=bytes(received), slave_open=os.isatty(slave),
                                   raw=not (termios.tcgetattr(master)[3] & termios.ICANON))
                completed.set()

            output = TerminalOutput(process, master, received.extend, collected)
            try:
                wait_for(completed.is_set, "final retained-slave collection", drain=False)
                self.assertEqual(observation, {"error": None, "data": b"Detached. Host work continues.",
                                               "slave_open": True, "raw": True})
            finally:
                output.close()
        self.assert_descriptors_closed()

    def test_background_collection_preserves_every_chunk_and_reports_completion(self):
        received, observation = bytearray(), {}
        completed = threading.Event()
        count = 2 * 1024 * 1024
        program = ("import os, tty\ntty.setraw(0)\ndata = b'x' * " + str(count) + "\n"
                   "while data:\n n = os.write(1, data)\n data = data[n:]\nos.write(1, b'final tail')")

        def collected(error):
            observation.update(error=error, data=bytes(received), slave_open=os.isatty(self.descriptors[1]))
            completed.set()

        with terminal_process([sys.executable, "-c", program], env=os.environ,
                              feed=received.extend, collected=collected) as (process, _master):
            wait_for(completed.is_set, "continuous terminal collection", drain=False)
            self.assertEqual(process.returncode, 0)
            self.assertEqual(observation, {"error": None, "data": b"x" * count + b"final tail", "slave_open": True})
        self.assert_descriptors_closed()

    def test_background_feed_failure_reaches_scope_disposal(self):
        entered = threading.Event()

        def feed(_data):
            entered.set()
            raise RuntimeError("terminal feed failed")

        with self.assertRaisesRegex(RuntimeError, "terminal feed failed"):
            with terminal_process(child(), env=os.environ, feed=feed):
                wait_for(entered.is_set, "failing terminal feed", drain=False)
        self.assert_descriptors_closed()

    def test_background_feed_eio_is_reported_not_mistaken_for_terminal_eof(self):
        observation = {}
        completed = threading.Event()

        def feed(_data):
            raise OSError(errno.EIO, "consumer failure")

        def collected(error):
            observation["error"] = error
            completed.set()

        with self.assertRaisesRegex(OSError, "consumer failure"):
            with terminal_process(child(), env=os.environ, feed=feed, collected=collected) as (process, _master):
                wait_for(completed.is_set, "consumer EIO outcome", drain=False)
                self.assertIsInstance(observation["error"], OSError)
                self.assertEqual(observation["error"].errno, errno.EIO)
                with self.assertRaises(OSError) as retained:
                    process.output.check()
                self.assertIs(retained.exception, observation["error"])
        self.assert_descriptors_closed()

    def test_collector_failure_does_not_replace_a_primary_body_failure(self):
        entered = threading.Event()
        failure = RuntimeError("collector failure")

        def feed(_data):
            entered.set()
            raise failure

        with self.assertRaisesRegex(ValueError, "primary body failure") as primary:
            with terminal_process(child(), env=os.environ, feed=feed, collected=lambda _error: None) as (process, _master):
                wait_for(lambda: entered.is_set() and process.output.complete, "retained collector failure", drain=False)
                with self.assertRaises(RuntimeError) as retained:
                    process.output.check()
                self.assertIs(retained.exception, failure)
                raise ValueError("primary body failure")
        self.assertTrue(any("collector failure" in note for note in primary.exception.__notes__))
        self.assert_descriptors_closed()

    def test_final_collection_callback_failure_is_shared_by_check_and_close(self):
        failure = RuntimeError("final commit failure")

        def collected(_error):
            raise failure

        with self.assertRaises(RuntimeError) as disposed:
            with terminal_process([sys.executable, "-c", "pass"], env=os.environ,
                                  feed=lambda _data: None, collected=collected) as (process, _master):
                wait_for(lambda: process.output.complete, "final collection callback", drain=False)
                with self.assertRaises(RuntimeError) as retained:
                    process.output.check()
                self.assertIs(retained.exception, failure)
        self.assertIs(disposed.exception, failure)
        self.assert_descriptors_closed()

    def test_callback_failure_keeps_the_original_collection_error(self):
        failure = RuntimeError("original collection failure")

        def feed(_data):
            raise failure

        def collected(_error):
            raise ValueError("secondary callback failure")

        with self.assertRaises(RuntimeError) as disposed:
            with terminal_process(child(), env=os.environ, feed=feed, collected=collected) as (process, _master):
                wait_for(lambda: process.output.complete, "collection and callback failure", drain=False)
                with self.assertRaises(RuntimeError) as retained:
                    process.output.check()
                self.assertIs(retained.exception, failure)
        self.assertIs(disposed.exception, failure)
        self.assertTrue(any("secondary callback failure" in note for note in failure.__notes__))
        self.assert_descriptors_closed()

    def test_wait_drains_writer_and_opt_out_preserves_output(self):
        master, slave = open_pty()
        self.assertNotIn(master, capture_descriptors())
        received = bytearray()
        register_capture(master, type("Capture", (), {"feed": received.extend})())
        self.assertIn(master, capture_descriptors())
        os.write(slave, b"pending")
        wait_for(lambda: True, "without drainage", drain=False)
        self.assertEqual(received, b"")
        self.assertTrue(select.select([master], [], [], 0)[0])
        writer = subprocess.Popen([sys.executable, "-c", "import os; os.write(1, b'x' * 131072)"], stdout=slave)
        self.addCleanup(stop_process, writer, timeout=5)
        wait_for(lambda: writer.poll() is not None, "PTY writer", timeout=10)
        self.assertEqual(writer.returncode, 0)
        wait_for(lambda: len(received) == 131079, "all PTY output")

    def test_wait_wakes_for_small_terminal_refills(self):
        master, slave = open_pty()
        received = bytearray()
        register_capture(master, type("Capture", (), {"feed": received.extend})())
        writer = subprocess.Popen([sys.executable, "-c", "import os; os.write(1, b'x' * 131072)"], stdout=slave)
        self.addCleanup(stop_process, writer, timeout=5)
        real_read, real_select = os.read, select.select
        just_read = False

        def small_read(fd, size):
            nonlocal just_read
            chunk = real_read(fd, min(size, 1024) if fd == master else size)
            if fd == master and chunk:
                just_read = True
            return chunk

        def refilling(readers, writers, errors, timeout=None):
            nonlocal just_read
            if readers == [master] and timeout == 0 and just_read:
                just_read = False
                return [], [], []
            return real_select(readers, writers, errors, timeout)

        with patch("terminal_process.os.read", side_effect=small_read), \
             patch("terminal_process.select.select", side_effect=refilling):
            wait_for(lambda: writer.poll() is not None and len(received) == 131072,
                     "small-buffer PTY writer", timeout=2)
            self.assertEqual(writer.returncode, 0)
        self.assertEqual(received, b"x" * 131072)

    def test_other_thread_wait_does_not_steal_terminal_output(self):
        master, slave = open_pty()
        received = bytearray()
        register_capture(master, type("Capture", (), {"feed": received.extend})())
        os.write(slave, b"for the reader")
        self.assertTrue(select.select([master], [], [], 5)[0])
        watched = []

        def worker_wait():
            watched.extend(capture_descriptors())
            wait_for(lambda: True, "worker observation")

        worker = threading.Thread(target=worker_wait)
        worker.start()
        worker.join(timeout=5)
        self.assertFalse(worker.is_alive(), "worker wait did not finish")
        self.assertEqual(watched, [], "worker monitored another reader's PTY")
        self.assertEqual(received, b"")
        self.assertTrue(select.select([master], [], [], 0)[0], "worker stole the reader's bytes")
        self.assertEqual(os.read(master, 14), b"for the reader")
        os.write(slave, b"owner drains")
        wait_for(lambda: received == b"owner drains", "owner drainage")

    def test_continuously_readable_terminal_yields_to_observer(self):
        import human_cli_fixture as human
        master, slave = open_pty()
        received = bytearray()
        register_capture(master, type("Capture", (), {"feed": received.extend})())
        for observe in (lambda: wait_for(lambda: len(received), "continuous output"),
                        lambda: human.draining(master, lambda: len(received), received.extend)()):
            received.clear()
            with patch("terminal_process.select.select", return_value=([master], [], [])), \
                 patch("terminal_process.os.read", side_effect=[b"x"] * 32 + [b""]):
                self.assertEqual(observe(), 16)

    def test_short_terminal_reads_make_progress_between_observations(self):
        master, slave = open_pty()
        received = bytearray()
        register_capture(master, type("Capture", (), {"feed": received.extend})())
        observations = []

        def observe():
            observations.append(len(received))
            return len(received) >= 65536

        with patch("terminal_process.select.select", return_value=([master], [], [])), \
             patch("terminal_process.os.read", return_value=b"x" * 128):
            wait_for(observe, "short terminal reads", interval=0)
        self.assertLessEqual(len(observations), 32)

    def test_reused_pipe_is_not_drained(self):
        master, slave = open_pty()
        register_capture(master, type("Capture", (), {"feed": lambda _, data: self.fail(data)})())
        close_pty(master)
        read, write = os.pipe()
        self.addCleanup(close_quietly, write)
        if read != master:
            os.dup2(read, master)
            os.close(read)
        os.write(write, b"keep")
        wait_for(lambda: True, "unrelated pipe")
        self.assertEqual(os.read(master, 4), b"keep")
        self.assertNotIn(master, CAPTURES)
        self.assertNotIn(master, capture_descriptors())

    def test_reused_other_pty_is_not_drained(self):
        master, slave = open_pty()
        register_capture(master, type("Capture", (), {"feed": lambda _, data: self.fail(data)})())
        close_pty(master, slave)
        other_master, other_slave = pty.openpty()
        self.assertEqual(other_master, master)
        os.write(other_slave, b"keep")
        wait_for(lambda: True, "unrelated PTY")
        self.assertEqual(os.read(other_master, 4), b"keep")
        self.assertNotIn(master, CAPTURES)
        self.assertNotIn(master, capture_descriptors())

    def test_read_terminal_accepts_already_drained_frame(self):
        import human_cli_fixture as human
        master, slave = open_pty()
        human.terminal_capture(master)
        os.write(slave, b"\x1b[?2026h\x1b[H\x1b[2Jalready visible\x1b[?2026l")
        wait_for(lambda: "already visible" in human.current_screen(master), "drained marker")
        self.assertIn("already visible", human.read_terminal(master, "already visible", timeout=.1))
        with self.assertRaises(AssertionError):
            human.read_terminal(master, "already visible", timeout=.05, fresh=True)
        from terminal_screen import BOX_TEXT_INSET, composer_drawing
        box = "\r\n".join(composer_drawing(20))
        os.write(slave, f"\x1b[?2026h\x1b[H\x1b[2Janswer\r\n{box}\x1b[3;{BOX_TEXT_INSET + 1}H\x1b[?2026l".encode())
        wait_for(lambda: "answer" in human.current_screen(master), "drained composer")
        self.assertIn("answer", human.read_terminal(master, "answer", timeout=.1, composer=True))

    def test_approval_title_count_uses_one_committed_frame_not_read_history(self):
        import human_cli_fixture as human

        title = "● Check successful shell exit"
        for history, expected_titles in ((True, 2), (False, 1)):
            with self.subTest(history=history):
                master, slave = open_pty()
                capture = human.terminal_capture(master)
                capture.feed(("\x1b[?1049h\x1b[?2026h\x1b[H\x1b[2J" + title +
                              "\r\n● Needs approval\x1b[?2026l").encode())
                generation = capture.generation
                capture.feed(("\x1b[?2026h\x1b[H\x1b[2J  " + title +
                              "\r\n    $ true\r\n────────────────────────\r\n"
                              " › " + human.CHOICE + "\r\n────────────────────────").encode())
                self.assertEqual(capture.generation, generation)
                self.assertNotIn(human.CHOICE, capture.completed)
                os.write(slave, b"\x1b[?2026l")
                if history:
                    proposal = human.read_terminal(master, human.CHOICE)
                else:
                    proposal = human.keyed_frame(master, b"",
                        lambda frame, x, y: human.CHOICE in frame and title in frame)
                rows = [row.strip() for row in proposal.splitlines()]
                self.assertEqual(rows.count(title), expected_titles)
                self.assertIn("$ true", rows)
                self.assertIn(human.CHOICE, proposal)
                current = [row.strip() for row in capture.completed.splitlines()]
                self.assertEqual(current.count(title), 1)
                self.assertLess(current.index(title), current.index("› " + human.CHOICE))
                self.assertLess(current.index("$ true"), current.index("› " + human.CHOICE))

    def test_capture_reads_the_window_title_from_osc_0_and_2(self):
        from terminal_screen import names_chat

        capture = ScreenCapture(80, 24)
        self.addCleanup(capture.free)
        self.assertEqual(capture.title, "")
        capture.feed("\x1b]2;Lead: check · rui\x1b\\".encode())
        self.assertEqual(capture.title, "Lead: check · rui")
        capture.feed("\x1b]0;雪 · rui · 2 needs you\x07".encode())
        self.assertEqual(capture.title, "雪 · rui · 2 needs you")
        for title, label, named in (("Lead: check · rui", "Lead: check", True), ("Lead: check · rui · 1 needs you", "Lead: check", True),
                                    ("Lead: check · rui", "Lead", False), ("rui", "Lead: check", False),
                                    ("Lead: check · rui2", "Lead: check", False), ("", "Lead: check", False)):
            with self.subTest(title=title, label=label):
                self.assertEqual(names_chat(title, label), named)

    def test_keyed_frame_waits_for_the_title_that_arrives_after_the_frame(self):
        import human_cli_fixture as human

        master, slave = open_pty()
        capture = human.terminal_capture(master)
        capture.feed("\x1b]2;rui\x1b\\\x1b[?1049h\x1b[?2026h\x1b[H ‹ gpt-6-sol\x1b[?2026l".encode())
        threading.Timer(.2, lambda: os.write(slave, "\x1b]2;Worker: multiply · rui\x1b\\".encode())).start()
        frame = human.keyed_frame(master, b"", lambda screen, x, y: " ‹" in screen, chat="Worker: multiply")
        self.assertIn(" ‹ gpt-6-sol", frame)
        self.assertEqual(capture.title, "Worker: multiply · rui")
        with self.assertRaises(AssertionError):
            human.keyed_frame(master, b"", lambda screen, x, y: True, timeout=.2, chat="Lead: check")

    def test_silent_keyed_frame_reports_where_the_foreground_program_waits(self):
        import contextlib
        import io
        import human_cli_fixture as human

        master, slave = open_pty()
        process = spawn(["sleep", "30"], stdin=slave, stdout=slave, stderr=slave)
        self.addCleanup(stop_process, process, timeout=5)
        human.terminal_capture(master)
        printed = io.StringIO()
        with contextlib.redirect_stderr(printed), self.assertRaises(AssertionError):
            human.keyed_frame(master, b"", lambda screen, x, y: False, timeout=.3)
        header, report = printed.getvalue().split("\n", 1)
        self.assertEqual(header, f"terminal stall: foreground process {process.pid}")
        self.assertIn(str(process.pid), report)

    def test_stall_report_keeps_the_stacks_ahead_of_the_image_list(self):
        sample = "Call graph:\n    Thread_1 main-thread\n      Wake.wait\n" + "\nBinary Images:\n" + "image\n" * 10000
        report = os_semantics.sampled_waits(sample, "Sampling completed\n")
        self.assertEqual(report, "Call graph:\n    Thread_1 main-thread\n      Wake.wait\nSampling completed\n")

    def test_failed_launch_closes_terminal(self):
        with self.assertRaises(FileNotFoundError):
            with terminal_process(["/nonexistent/rui-terminal-test"], env=os.environ):
                self.fail("failed launch entered the conversation")
        self.assert_descriptors_closed()

    def start_dialogue(self, process, master):
        self.addCleanup(stop_process, process, timeout=5)
        self.assertTrue(select.select([master], [], [], 5)[0], "child did not write readiness")
        self.assertEqual(os.read(master, 1), b"!")
        self.assertIsNone(process.poll(), "child must still need retirement")
        for fd in self.descriptors:
            os.fstat(fd)

    def assert_retired(self, process):
        self.assertIsNotNone(process.returncode)
        with self.assertRaises(ProcessLookupError):
            os.kill(process.pid, 0)
        self.assert_descriptors_closed()

    def test_scope_retires_live_child(self):
        with terminal_process(child(), env=os.environ) as (process, master):
            self.start_dialogue(process, master)
        self.assert_retired(process)

    def test_body_failure_stays_primary_when_close_fails(self):
        primary = AssertionError("conversation assertion failed")
        real_close = os.close

        def close(fd):
            real_close(fd)
            if fd == self.descriptors[0]:
                raise OSError("injected master close failure")

        with patch("terminal_process.os.close", side_effect=close):
            with self.assertRaises(AssertionError) as raised:
                with terminal_process(child(), env=os.environ) as (process, master):
                    self.start_dialogue(process, master)
                    raise primary
        self.assertIs(raised.exception, primary)
        self.assertIn("injected master close failure", " ".join(primary.__notes__))
        self.assert_retired(process)

    def test_stop_failure_fails_successful_body_and_closes_terminal(self):
        failure = OSError("injected retirement failure")

        def stop(process, **kwargs):
            for fd in self.descriptors:
                os.fstat(fd)
            stop_process(process, **kwargs)
            raise failure

        with patch("terminal_process.stop_process", side_effect=stop):
            with self.assertRaises(OSError) as raised:
                with terminal_process(child(), env=os.environ) as (process, master):
                    self.start_dialogue(process, master)
        self.assertIs(raised.exception, failure)
        self.assert_retired(process)

    def job(self, source, slave, **options):
        options.setdefault("stdout", slave)
        options.setdefault("stderr", slave)
        process = spawn([sys.executable, "-I", "-c", source], stdin=slave, **options)
        self.addCleanup(stop_process, process, timeout=5)
        return process

    def reporter(self):
        read, write = os.pipe()
        high = fcntl.fcntl(write, fcntl.F_DUPFD, 37)
        os.close(write)
        self.addCleanup(close_quietly, read)
        return read, high

    def report(self, read):
        data = b""
        deadline = time.monotonic() + 5
        while True:
            remaining = deadline - time.monotonic()
            self.assertTrue(remaining > 0 and select.select([read], [], [], remaining)[0],
                            ("the job never finished its report", data))
            chunk = os.read(read, 65536)
            if not chunk:
                return json.loads(data)
            data += chunk

    def test_job_owns_the_terminal_in_the_foreground(self):
        master, slave = open_pty()
        read, write = self.reporter()
        process = self.job(OWNER.replace("REPORT", str(write)), slave, pass_fds=(write,))
        os.close(write)
        seen = self.report(read)
        self.assertEqual(seen["tty"], "opened", seen)
        self.assertTrue(seen["same_terminal"], "/dev/tty is not the PTY on stdin")
        self.assertTrue(seen["foreground"], seen)
        self.assertEqual(process.wait(timeout=5), 0)
        self.assertEqual(changed(termios.tcgetattr(slave)), (False, 7), "the PTY lost the job's termios")
        fresh = os.open(os.ttyname(slave), os.O_RDWR | os.O_NOCTTY)
        try:
            self.assertEqual(changed(termios.tcgetattr(fresh)), (False, 7))
        finally:
            os.close(fresh)
        self.assertEqual(os.read(master, 16), b"abc")
        self.assertTrue(seen["group_leader"], seen)
        self.assertFalse(seen["session_leader"], seen)
        self.assertEqual(seen["session"], process.leader.process.pid, seen)

    def hand_over(self, *modes):
        master, slave = open_pty()
        folder = self.enterContext(tempfile.TemporaryDirectory())
        fixture = subprocess.run([sys.executable, "-I", "-c", HAND_OVER, os.path.dirname(os.path.abspath(__file__)),
                                  folder, *modes], stdin=slave, stdout=subprocess.PIPE, start_new_session=True,
                                 timeout=10, check=True)
        leader, *cases = json.loads(fixture.stdout)
        for case in cases:
            self.assertTrue(case.pop("clean"), (case, "the leader kept a job, a descriptor or a blocked signal"))
            case["calls"] = [[name, "leader" if pid == leader else pid] for name, pid in case["calls"]]
        return cases

    def test_start_hands_the_terminal_over_from_the_leader_alone(self):
        handed = [["setpgid", "leader"], ["tcsetpgrp", "leader"]]
        cases = {
            "hand": ("pid", handed, 0, True),
            "hand again from the background": ("pid", handed, 0, True),
            "refuse setpgid": ({"errno": errno.EPERM, "filename": "setpgid"}, handed[:1], None, False),
            "refuse tcsetpgrp": ({"errno": errno.EPERM, "filename": "tcsetpgrp"}, handed, None, False),
            "unreachable target": ("errno", handed, None, False),
            "missing program": ({"errno": errno.ENOENT, "filename": "/nonexistent/rui-terminal-test"}, handed,
                                None, False),
        }
        for (name, (reply, calls, status, ran)), seen in zip(cases.items(), self.hand_over(*cases)):
            with self.subTest(name):
                if isinstance(reply, str):
                    self.assertIn(reply, seen["reply"], seen)
                else:
                    self.assertEqual(seen["reply"], reply, seen)
                self.assertEqual((seen["calls"], seen["status"], seen["ran"]), (calls, status, ran), seen)

    def test_shell_leaves_the_terminal_usable(self):
        master, slave = open_pty()
        shell = spawn(["bash", "-c", "sleep 0.2"], stdin=slave, stdout=slave, stderr=slave)
        self.addCleanup(stop_process, shell, timeout=5)
        self.assertEqual(shell.wait(timeout=5), 0)
        termios.tcgetattr(slave)
        os.write(master, b"ping\n")
        self.assertTrue(select.select([slave], [], [], 5)[0], "input never reached the slave")
        self.assertEqual(os.read(slave, 16), b"ping\n")
        os.write(slave, b"pong")
        echoed = b""
        while b"pong" not in echoed:
            self.assertTrue(select.select([master], [], [], 5)[0], echoed)
            echoed += os.read(master, 64)
        read, write = self.reporter()
        process = self.job(OWNER.replace("REPORT", str(write)), slave, pass_fds=(write,))
        os.close(write)
        seen = self.report(read)
        self.assertEqual((seen["tty"], seen["foreground"]), ("opened", True), seen)
        self.assertEqual(process.wait(timeout=5), 0)

    def test_status_relays_through_the_leader(self):
        master, slave = open_pty()
        self.assertEqual(self.job("import sys; sys.exit(3)", slave).wait(timeout=5), 3)
        sleeper = self.job("import time; time.sleep(30)", slave)
        self.assertIsNone(sleeper.poll())
        sleeper.kill()
        self.assertEqual(sleeper.wait(timeout=5), -signal.SIGKILL)
        interrupted = self.job("import os, time; os.write(1, b'R'); time.sleep(30)", slave,
                               default_signals=(signal.SIGINT,))
        self.assertEqual(os.read(master, 1), b"R")
        os.write(master, b"\x03")
        try:
            interrupted.wait(timeout=5)
        except subprocess.TimeoutExpired:
            seen = os_semantics.describe_processes((interrupted.pid, interrupted.leader.process.pid))
            raise AssertionError(("^C did not end the foreground job",
                                  bool(termios.tcgetattr(slave)[3] & termios.ISIG), seen)) from None
        self.assertEqual(interrupted.returncode, -signal.SIGINT)
        self.assertIsNone(interrupted.leader.process.poll(), "^C reached the leader")
        self.assertEqual(self.job("pass", slave).wait(timeout=5), 0)

    def test_descriptors_arrive_at_their_numbers(self):
        master, slave = open_pty()
        read, write = self.reporter()
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        process = self.job(DESCRIPTORS.replace("REPORT", str(write)), slave, stderr=subprocess.PIPE,
                           pass_fds=(write,), rlimits={resource.RLIMIT_NOFILE: (soft - 1, hard)})
        os.close(write)
        seen = self.report(read)
        self.assertEqual(seen["held"], [0, 1, 2, write], "the job holds descriptors it was not given")
        self.assertEqual(seen["nofile"], soft - 1)
        self.assertEqual(process.communicate(timeout=5), (None, b"err-text"))
        self.assertEqual(process.returncode, 0)
        for args, cwd in ((["/nonexistent/rui-terminal-test"], None), (["rui-terminal-test-missing"], None),
                          (["true"], "/nonexistent")):
            with self.assertRaises(FileNotFoundError):
                spawn(args, cwd=cwd, stdin=slave, stdout=slave, stderr=slave)

    def test_cached_leader_keeps_terminal_identity_until_retired(self):
        master, slave = open_pty()
        process = self.job("pass", slave)
        self.assertEqual(process.wait(timeout=5), 0)
        leader = process.leader
        device = os.fstat(slave).st_rdev
        os.kill(leader.process.pid, signal.SIGSTOP)
        self.addCleanup(lambda: os.kill(leader.process.pid, signal.SIGCONT) if leader.process.poll() is None else None)
        close_pty(master, slave)
        other_master, other_slave = open_pty()
        self.assertNotEqual(os.fstat(other_slave).st_rdev, device)
        other = self.job("pass", other_slave)
        self.assertIsNot(other.leader, leader)
        self.assertEqual(other.wait(timeout=5), 0)

    def test_closed_terminal_hangs_up_job_and_leader(self):
        master, slave = open_pty()
        process = self.job("import os, time; os.write(1, b'R'); time.sleep(30)", slave,
                           default_signals=(signal.SIGHUP,))
        self.assertEqual(os.read(master, 1), b"R")
        close_pty(master)
        self.assertEqual(process.wait(timeout=5), -signal.SIGHUP)
        self.assertEqual(process.leader.process.wait(timeout=5), 0)

    def test_fixture_crash_leaves_no_process(self):
        master, slave = open_pty()
        marker = os.path.join(self.enterContext(tempfile.TemporaryDirectory()), "hangup")
        fixture = subprocess.Popen([sys.executable, "-c", CRASHING_FIXTURE, os.path.dirname(os.path.abspath(__file__)),
                                    str(slave), marker], pass_fds=(slave,), stdout=subprocess.PIPE)
        self.addCleanup(fixture.stdout.close)
        pids = json.loads(fixture.stdout.readline())
        self.assertEqual(os.read(master, 1), b"R")
        fixture.kill()
        fixture.wait()
        wait_for(lambda: [pid for pid in pids if running(pid)], "the job and leader to end with their fixture",
                 ready=lambda survivors: not survivors)
        with open(marker) as seen:
            self.assertEqual(seen.read(), "SIGHUP")

    def converse(self, source, env=None):
        master, slave = open_pty()
        process = spawn([sys.executable, "-c", source], env=env, stdin=slave, stdout=slave,
                        stderr=subprocess.PIPE)
        self.addCleanup(stop_process, process, timeout=5)
        return process, master

    def output(self, process, master, until, capture=None):
        output = b""
        while until not in output:
            self.assertTrue(select.select([master], [], [], 5)[0], (output, process.poll()))
            chunk = os.read(master, 4096)
            if capture is not None:
                capture.feed(chunk)
            output += chunk
        return output

    def test_terminal_jobs_keep_release_checks_offline_unless_given_a_fixture(self):
        key = "RUI_TEST_UPGRADE_RELEASES_URL"
        local = "http://127.0.0.1:12345/releases"
        for env, expected in (({}, ""), ({key: local}, local)):
            with self.subTest(env=env):
                process, master = self.converse(f"import os; print(os.getenv('{key}'), end='!')", env)
                self.assertEqual(self.output(process, master, b"!"), expected.encode() + b"!")
                self.assertEqual(process.wait(timeout=5), 0)

    def test_answers_reach_the_terminal_the_command_reads(self):
        input_master, input_slave = open_pty()
        output_master, output_slave = open_pty()
        process = spawn([sys.executable, "-c",
                         "import os, sys, tty\n"
                         "tty.setraw(0)\n"
                         "os.write(1, b'\\x1b[c')\n"
                         f"answer = os.read(0, {len(DEVICE_ANSWER)})\n"
                         "os.write(1, b'answer=' + answer.hex().encode() + b'.')\n"],
                        stdin=input_slave, stdout=output_slave, stderr=subprocess.PIPE)
        self.addCleanup(stop_process, process, timeout=5)
        capture = ScreenCapture(reply=answers_to(output_master))
        self.assertIn(b"answer=" + DEVICE_ANSWER.hex().encode() + b".",
                      self.output(process, output_master, b".", capture))
        self.assertEqual(process.wait(timeout=5), 0, process.stderr.read())
        self.assertFalse(select.select([output_slave], [], [], 0)[0], "answer went to the output PTY")

    def test_observer_answers_a_split_request_once_unless_silent(self):
        process, master = self.converse(
            "import os, sys, tty\n"
            "tty.setraw(0)\n"
            "os.write(1, b'\\x1b[')\n"
            "os.read(0, 1)\n"
            "os.write(1, b'c')\n"
            f"answer = os.read(0, {len(DEVICE_ANSWER)})\n"
            "os.write(1, b'answer=' + answer.hex().encode() + b'.')\n"
            "os.read(0, 1)\n"
            "os.write(1, b'\\x1b[c')\n"
            "os.write(1, b'next=' + os.read(0, 1) + b'.')\n")
        capture = ScreenCapture(reply=answers_to(master))
        self.output(process, master, b"\x1b[", capture)
        os.write(master, b"g")
        self.assertIn(b"answer=" + DEVICE_ANSWER.hex().encode() + b".", self.output(process, master, b".", capture))
        capture = ScreenCapture()
        os.write(master, b"g")
        self.output(process, master, b"\x1b[c", capture)
        os.write(master, b"z")
        self.assertIn(b"next=z.", self.output(process, master, b"next=", capture))
        self.assertEqual(process.wait(timeout=5), 0, process.stderr.read())


OWNER = """
import errno, json, os, termios
seen = {"session": os.getsid(0), "session_leader": os.getsid(0) == os.getpid(),
        "group_leader": os.getpgrp() == os.getpid()}
try:
    tty = os.open("/dev/tty", os.O_RDWR)
except OSError as error:
    seen["tty"] = errno.errorcode[error.errno]
else:
    seen["tty"] = "opened"
    seen["foreground"] = os.tcgetpgrp(tty) == os.getpgrp()
    attributes = termios.tcgetattr(tty)
    attributes[3] &= ~termios.ECHO
    attributes[6][termios.VMIN] = 7
    termios.tcsetattr(tty, termios.TCSANOW, attributes)
    stdin = termios.tcgetattr(0)
    seen["same_terminal"] = not stdin[3] & termios.ECHO and stdin[6][termios.VMIN] in (7, b"\\x07")
os.write(REPORT, json.dumps(seen).encode())
os.write(1, b"abc")
"""

HAND_OVER = """
import errno, fcntl, json, os, resource, signal, sys, termios
sys.path.insert(0, sys.argv[1])
import terminal_leader
folder, modes = sys.argv[2], sys.argv[3:]
fcntl.ioctl(0, termios.TIOCSCTTY, 0)
calls, mode = [], None


def recorded(name, call):
    def record(*args):
        with open(os.path.join(folder, "calls"), "a") as log:
            log.write(json.dumps([name, os.getpid()]) + "\\n")
        if mode == "refuse " + name:
            raise PermissionError(errno.EPERM, "refused by the test")
        return call(*args)
    return record


def state():
    return sorted(os.listdir("/dev/fd")), sorted(signal.pthread_sigmask(signal.SIG_BLOCK, []))


def reaped():
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        return True
    return False


os.setpgid = recorded("setpgid", os.setpgid)
os.tcsetpgrp = recorded("tcsetpgrp", os.tcsetpgrp)
seen = [os.getpid()]
for number, mode in enumerate(modes):
    ran = os.path.join(folder, str(number))
    program = "/nonexistent/rui-terminal-test" if mode == "missing program" else sys.executable
    targets = [0, 1, 2] + ([resource.getrlimit(resource.RLIMIT_NOFILE)[0] + 5] if mode == "unreachable target" else [])
    request = {"args": [program, "-I", "-c", "import sys; open(sys.argv[1], 'w').close()", ran],
               "env": dict(os.environ), "cwd": None, "umask": 0o22, "limits": [], "targets": targets,
               "mask": [], "ignored": [], "default_signals": []}
    open(os.path.join(folder, "calls"), "w").close()
    before = state()
    reply = terminal_leader.start(request, [os.dup(0) for _ in targets])
    status = os.waitstatus_to_exitcode(os.waitpid(reply["pid"], 0)[1]) if "pid" in reply else None
    with open(os.path.join(folder, "calls")) as log:
        recorded_calls = [json.loads(line) for line in log]
    seen.append({"reply": reply, "status": status, "ran": os.path.exists(ran), "calls": recorded_calls,
                 "clean": reaped() and state() == before})
print(json.dumps(seen))
"""

DESCRIPTORS = """
import json, os, resource, sys
held = []
for fd in range(4096):
    try:
        os.fstat(fd)
        held.append(fd)
    except OSError:
        pass
sys.stderr.write("err-text")
os.write(REPORT, json.dumps({"held": held, "nofile": resource.getrlimit(resource.RLIMIT_NOFILE)[0]}).encode())
"""

CRASHING_FIXTURE = """
import json, sys, time
sys.path.insert(0, sys.argv[1])
import signal
from terminal_process import spawn
slave, marker = int(sys.argv[2]), sys.argv[3]
job = spawn([sys.executable, "-I", "-c",
    "import os, signal, sys, time\\n"
    "def hangup(*_):\\n"
    "    open(sys.argv[1], 'w').write('SIGHUP')\\n"
    "    os._exit(0)\\n"
    "signal.signal(signal.SIGHUP, hangup)\\n"
    "os.write(1, b'R')\\n"
    "time.sleep(30)\\n", marker], stdin=slave, stdout=slave, stderr=slave, default_signals=(signal.SIGHUP,))
print(json.dumps([job.leader.process.pid, job.pid]), flush=True)
time.sleep(60)
"""


def changed(attributes):
    minimum = attributes[6][termios.VMIN]
    return bool(attributes[3] & termios.ECHO), minimum if isinstance(minimum, int) else ord(minimum)


def running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    state = os_semantics.process_state(pid)
    return state is not None and not state.startswith("Z")


def close_quietly(fd):
    try:
        os.close(fd)
    except OSError as error:
        if error.errno != errno.EBADF:
            raise


def child():
    return [sys.executable, "-u", "-c", "import os, time; os.write(1, b'!'); time.sleep(60)"]


def prove_terminal_process():
    result = unittest.TextTestRunner(verbosity=2).run(
        unittest.defaultTestLoader.loadTestsFromTestCase(TerminalProcessTest))
    assert result.wasSuccessful(), "terminal process ownership failed"
