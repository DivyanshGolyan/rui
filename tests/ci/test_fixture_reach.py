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
