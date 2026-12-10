import tempfile
import unittest
from pathlib import Path

from display_locality import RULES, scan, shipped, violations


class DisplayLocalityTest(unittest.TestCase):
    def test_every_display_format_has_one_owner(self):
        found = violations()
        self.assertEqual(found, [], "a display format is written outside its owner:\n" + "\n".join(found))

    def test_each_rule_catches_what_it_names(self):
        code = shipped('const a = std.fmt.bufPrint(b, "{d}.{d} KB", .{ x, y });\n'
                       'const c = "3 more lines";\n'
                       'const d = if (caps.unicode) "Loading…" else "Loading...";\n'
                       'const e = if (self.ascii) "-" else " · ";\n'
                       'const f = "Saving to Host settings...";\n'
                       'const g = "Esc returns once Ctrl-R retries";\n'
                       'const h = std.fmt.bufPrint(b, "{d}h {d}m", .{ x, y });\n'
                       'const i = "\\x1b[<0;{d};{d}m";\n')
        hits = [name for name, _, pattern in RULES for _ in pattern.finditer(code)]
        self.assertEqual(hits, [RULES[0][0], RULES[1][0], RULES[2][0], RULES[3][0], RULES[3][0], RULES[4][0], RULES[4][0], RULES[6][0], RULES[6][0], RULES[7][0]])

    def test_tests_and_test_helpers_may_spell_what_people_see(self):
        code = shipped('test "x" {\n    _ = "3 more lines";\n}\n'
                       'fn helper() !void {\n    try std.testing.expect(true);\n    _ = "Ctrl-R";\n}\n'
                       'fn real() void {\n    _ = if (unicode) "a" else "b";\n}\n')
        self.assertEqual([name for name, _, pattern in RULES if pattern.search(code)], [])
        self.assertEqual(code.count("\n"), 10)

    def test_cut_rule_sends_hand_cuts_to_the_owners(self):
        source = ('const a = glyphs.of(unicode).ellipsis;\n'
                  'try out.writeAll("…");\n'
                  'const b = first_line.ellipsis;\n'
                  'const c = std.mem.concat(arena, u8, &.{ kept, "…" });\n'
                  'const d = glyphs.text(unicode, "…");\n'
                  'const e = glyphs.text(caps.unicode, "Loading…");\n')
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "view.zig"
            path.write_text(source)
            found = [hit for hit in scan([path], Path(root)) if RULES[5][0] in hit]
        self.assertEqual([int(hit.split(":")[1]) for hit in found], [1, 2, 3, 4])

    def test_dot_rule_sends_bare_glyphs_to_glyphs(self):
        source = ('const a = " · ";\n'
                  'const b = "Searching…";\n'
                  'const c = glyphs.text(self.caps.drawsUnicode(), "Saving…");\n'
                  'const d = glyph_set.text(caps.unicode, "· drop here");\n'
                  'const e = glyphs.get(script).separator;\n')
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "view.zig"
            path.write_text(source)
            found = [hit for hit in scan([path], Path(root)) if RULES[6][0] in hit]
        self.assertEqual([int(hit.split(":")[1]) for hit in found], [1, 2])

    def test_glyph_rule_ignores_choices_without_the_dot_or_ellipsis(self):
        code = shipped('const a = if (unicode) "─" else "-";\nconst b = glyphs.text(caps.unicode, "Loading…");\n')
        self.assertIsNone(RULES[3][2].search(code))


if __name__ == "__main__":
    unittest.main()
