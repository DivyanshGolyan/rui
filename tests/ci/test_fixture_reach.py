import tempfile
import unittest
from pathlib import Path

import fixture_reach

SOURCE = """const std = @import("std");

pub const Outer = struct {
    count: u32 = 0,

    pub fn bump(self: *Outer) void {
        self.count += 1;
    }

    const Inner = union(enum) {
        a,

        fn name(self: Inner) []const u8 {
            return @tagName(self);
        }
    };

    fn empty(_: *Outer) void {}
};

fn split(
    first: u32,
    second: u32,
) u32 {
    const nested = struct {
        fn hidden() u32 {
            return 1;
        }
    };
    return first + second + nested.hidden();
}

test "split adds" {
    try std.testing.expectEqual(@as(u32, 4), split(1, 2));
}
"""


class FunctionsTest(unittest.TestCase):
    def test_every_line_maps_to_the_function_zig_fmt_wrote_it_in(self):
        spans = fixture_reach.functions(SOURCE)
        lines = SOURCE.splitlines()

        def at(text):
            return fixture_reach.enclosing(spans, next(i for i, line in enumerate(lines, 1) if text in line))

        self.assertEqual(at("self.count += 1"), "Outer.bump")
        self.assertEqual(at("return @tagName"), "Outer.Inner.name")
        self.assertEqual(at("fn empty"), "Outer.empty")
        self.assertEqual(at("second: u32,"), "split")
        self.assertEqual(at("return first + second"), "split")
        self.assertEqual(at("return 1;"), "split", "a function inside a body is part of its enclosing function")
        self.assertEqual(at("expectEqual"), "test split adds")
        self.assertIsNone(at("count: u32 = 0"))
        self.assertIsNone(at('const std = @import("std")'))

    def test_every_function_declared_in_rui_has_a_span(self):
        root = Path(fixture_reach.ROOT)
        for path in sorted((root / "src").rglob("*.zig")):
            source = path.read_text()
            spans = fixture_reach.functions(source)
            starts = {start for start, _, _ in spans}
            missing = [number for number, line in enumerate(source.splitlines(), 1)
                       if fixture_reach.DECLARATION.match(line) and "extern fn" not in line and not line.rstrip().endswith(";")
                       and number not in starts and not any(start < number <= end for start, end, _ in spans)]
            with self.subTest(path=path.relative_to(root).as_posix()):
                self.assertEqual(missing, [])


class ChangedFunctionsTest(unittest.TestCase):
    def edit(self, old, new):
        return fixture_reach.changed_functions(SOURCE, SOURCE.replace(old, new, 1))

    def test_a_body_edit_names_its_function(self):
        self.assertEqual(self.edit("self.count += 1;", "self.count += 2;"), {"Outer.bump"})
        self.assertEqual(self.edit("            return @tagName(self);", "            return \"a\";"), {"Outer.Inner.name"})

    def test_a_signature_edit_names_its_function(self):
        self.assertEqual(self.edit("    second: u32,\n", "    second: u64,\n"), {"split"})

    def test_an_edit_outside_every_function_reaches_the_whole_file(self):
        self.assertEqual(self.edit("count: u32 = 0,", "count: u32 = 1,"), {fixture_reach.OUTSIDE})

    def test_comments_blank_lines_and_new_functions_change_nothing(self):
        self.assertEqual(self.edit("fn split(", "// adds two\nfn split("), set())
        self.assertEqual(self.edit("fn split(", "fn added() void {\n    _ = 0;\n}\n\nfn split("), set())

    def test_a_deleted_function_names_itself(self):
        self.assertEqual(self.edit("    fn empty(_: *Outer) void {}\n", ""), {"Outer.empty"})


class ReachedByTest(unittest.TestCase):
    REACH = {"fixtures": {"a": {"src/x.zig": ["Outer.bump"]}, "b": {"src/x.zig": ["split"]}, "c": {"src/y.zig": ["split"]}}}

    def test_only_fixtures_that_ran_the_edited_function_are_selected(self):
        after = SOURCE.replace("self.count += 1;", "self.count += 2;")
        self.assertEqual(fixture_reach.reached_by(["src/x.zig"], {"src/x.zig": (SOURCE, after)}, self.REACH), {"a"})

    def test_an_edit_outside_functions_selects_every_fixture_that_ran_the_file(self):
        after = SOURCE.replace("count: u32 = 0,", "count: u32 = 1,")
        self.assertEqual(fixture_reach.reached_by(["src/x.zig"], {"src/x.zig": (SOURCE, after)}, self.REACH), {"a", "b"})


class RecordingsTest(unittest.TestCase):
    def test_recordings_group_by_the_binary_that_wrote_them(self):
        with tempfile.TemporaryDirectory() as directory:
            for name in ("rui-reach-check-11.pcs", "rui-reach-check-12.pcs", "rui-reach-pause-check-13.pcs", "note.txt"):
                Path(directory, name).write_bytes(bytes([0, 1, 0]))
            found = fixture_reach.recordings(directory)
            self.assertEqual(sorted(found), ["rui-reach-check", "rui-reach-pause-check"])
            self.assertEqual(len(found["rui-reach-check"]), 2)
            self.assertEqual(fixture_reach.addresses(found["rui-reach-check"], [0x10, 0x20, 0x30]), [0x20])


if __name__ == "__main__":
    unittest.main()
