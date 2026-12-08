"""Keys are read through the key table (src/keymap.zig, src/keypress.zig).

A key matched by hand (`key.matchExact('s', .{ .alt = true })`) has no row in the keys reference, so nobody can find it,
and no test sends the bytes each terminal sends for it: on a Mac, Option+S types "ß" and search's shortcut never fired.
The same hand matching gave search its own ten-key editor beside the chat box's. Production code names a key through
`keypress.named`, `keypress.classify` or a `keymap.Keymap`, and edits text through src/DraftEditor.zig. Code that still
matches keys by hand is held to the shrink-only KEY_MATCHERS ratchet below.
"""

from pathlib import Path
import re
import shutil
import tempfile
import unittest

from caller_errors import Token, production


ROOT = Path(__file__).resolve().parents[2]
SOURCES = "src"
OWNERS = {"src/keypress.zig", "src/keymap.zig", "src/DraftEditor.zig"}
RULE = ("name keys through keypress.named, keypress.classify or a keymap.Keymap (src/keymap.zig), so the keys reference "
        "lists them and every terminal's bytes reach them; edit text with src/DraftEditor.zig")

KEY_MATCHERS = {
    "src/ConnectionEditor.zig": 6,
    "src/SessionFrontend.zig": 6,
    "src/SignIn.zig": 15,
    "src/app_settings.zig": 4,
    "src/chat_info.zig": 6,
    "src/model_choice.zig": 7,
    "src/widgets/Layer.zig": 1,
    "src/widgets/Panel.zig": 11,
}

TOKEN = re.compile(
    r'//[^\n]*|\\\\[^\n]*|@"(?:\\.|[^"\\])*"|"(?:\\.|[^"\\])*"|'
    r"'(?:\\.|[^'\\])*'|@?[A-Za-z_][A-Za-z_0-9]*|=>|\+\+|[^\s]"
)
MATCHERS = {"matchExact", "matches"}


def is_test_file(name):
    return name.startswith("src/testing/") or name.endswith(("_tests.zig", "_test.zig"))


def key_reads(source):
    """Counts production calls that match a key against a literal: `.matchExact('c', ...)`, `.matches(vaxis.Key.up, ...)`."""
    tokens = []
    line = 1
    for match in TOKEN.finditer(source):
        text = match.group()
        if not text.startswith("//"):
            tokens.append(Token(text, line))
        line += text.count("\n")
    kept = production(tokens)
    count = 0
    for i in range(1, len(kept) - 2):
        if kept[i - 1].text == "." and kept[i].text in MATCHERS and kept[i + 1].text == "(":
            first = kept[i + 2].text
            if first.startswith("'") or first in ("vaxis", "Key") or first[:1].isdigit():
                count += 1
    return count


def violations(root=ROOT, matchers=None):
    matchers = KEY_MATCHERS if matchers is None else matchers
    found = {}
    for path in sorted((root / SOURCES).rglob("*.zig")):
        name = path.relative_to(root).as_posix()
        if name in OWNERS or is_test_file(name):
            continue
        count = key_reads(path.read_text())
        if count:
            found[name] = count
    messages = []
    for name in sorted(set(found) | set(matchers)):
        count, listed = found.get(name, 0), matchers.get(name, 0)
        if count > listed:
            messages.append(f"{name} matches keys by hand {count} times, {listed} allowed; {RULE}")
        elif count < listed:
            messages.append(f"{name} matches keys by hand {count} times, {listed} allowed; lower its KEY_MATCHERS entry")
    return messages


class KeyReadsTest(unittest.TestCase):
    def test_key_matchers_match_the_shrink_only_ratchet(self):
        self.assertEqual(violations(), [])

    def test_scan_counts_literal_key_matches_but_not_tests_comments_or_other_matches(self):
        for source in ("const a = key.matchExact('s', .{ .alt = true });", "const a = key.matches(vaxis.Key.up, .{});",
                       "const a = k.matchExact(Key.escape, .{});", "const a = k.matchExact(127, .{ .alt = true });"):
            self.assertEqual(key_reads(source), 1, source)
        for source in ("// key.matchExact('s', .{})", "const a = pattern.matches(text);", "const a = k.matchExact(chord.code, chord.mods);",
                       "test \"x\" {\n    _ = key.matchExact('s', .{});\n}\n"):
            self.assertEqual(key_reads(source), 0, source)

    def test_a_new_hand_matched_key_fails_naming_the_file_and_the_owner(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            shutil.copytree(ROOT / SOURCES, root / SOURCES)
            target = root / SOURCES / "overview_search.zig"
            target.write_text(target.read_text() + "\nfn opens(key: anytype) bool {\n    return key.matchExact('s', .{ .alt = true });\n}\n")
            self.assertEqual(violations(root), [f"src/overview_search.zig matches keys by hand 1 times, 0 allowed; {RULE}"])


if __name__ == "__main__":
    unittest.main()
