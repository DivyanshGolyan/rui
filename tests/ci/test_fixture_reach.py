import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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


class CoverTest(unittest.TestCase):
    REACH = {"fixtures": {"a": {"src/x.zig": ["Outer.bump", "split"]}, "b": {"src/x.zig": ["split"]},
                          "c": {"src/y.zig": ["split"]}}}

    def needs(self, before, after):
        return fixture_reach.needs(["src/x.zig"], {"src/x.zig": (SOURCE, SOURCE.replace(before, after))}, self.REACH)

    def test_each_edited_function_needs_a_fixture_that_ran_it(self):
        self.assertEqual(self.needs("self.count += 1;", "self.count += 2;"), [{"a"}])

    def test_an_edit_outside_functions_needs_any_fixture_that_ran_the_file(self):
        self.assertEqual(self.needs("count: u32 = 0,", "count: u32 = 1,"), [{"a", "b"}])

    def test_the_cover_adds_the_fewest_fixtures_and_prefers_the_most_specific(self):
        self.assertEqual(fixture_reach.cover([{"a", "b"}], set(), self.REACH), {"b"})
        self.assertEqual(fixture_reach.cover([{"a"}, {"a", "b"}], set(), self.REACH), {"a"})
        self.assertEqual(fixture_reach.cover([{"a", "b"}], {"a"}, self.REACH), set(), "a chosen fixture already runs it")
        self.assertEqual(fixture_reach.cover([set()], set(), self.REACH), set())


class LoadTest(unittest.TestCase):
    def test_a_named_map_is_read_and_a_missing_one_is_unknown(self):
        with tempfile.TemporaryDirectory() as directory:
            found = Path(directory, "map.json")
            found.write_text('{"fixtures": {"a": {}}}')
            self.assertEqual(fixture_reach.load(found), {"fixtures": {"a": {}}})
            self.assertIs(fixture_reach.load(Path(directory, "absent.json")), fixture_reach.UNKNOWN)

    def test_the_fetched_map_is_cached_and_a_failed_or_timed_out_fetch_is_unknown(self):
        def wrote(repository, out, member):
            Path(out).write_text('{"fixtures": {"a": {}}}')
            return True

        def timed_out(repository, out, member):
            raise subprocess.TimeoutExpired(["gh"], 60)

        def refused(repository, out, member):
            raise subprocess.CalledProcessError(1, ["gh"])

        for fetch, expected in ((wrote, {"fixtures": {"a": {}}}), (lambda *_: False, fixture_reach.UNKNOWN),
                                (timed_out, fixture_reach.UNKNOWN), (refused, fixture_reach.UNKNOWN)):
            with self.subTest(fetch=fetch), tempfile.TemporaryDirectory() as directory:
                self.assertEqual(fixture_reach.load(cache=Path(directory), fetch=fetch), expected)

    def test_a_fresh_cached_map_is_read_without_fetching(self):
        def unreachable(*_):
            raise AssertionError("fetched although the cached map is fresh")

        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "fixture-reach.json").write_text('{"fixtures": {}}')
            self.assertEqual(fixture_reach.load(cache=Path(directory), fetch=unreachable), {"fixtures": {}})


class RecordingsTest(unittest.TestCase):
    def test_a_failed_setup_invalidates_the_batch_even_with_covered_siblings(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(fixture_reach, "pc_table", return_value=[0x10]):
            root = Path(directory)
            source = root / "src/x.zig"
            source.parent.mkdir()
            source.write_text("fn ran() void {}\n")
            (root / "rui-1.pcs").write_bytes(b"\0")
            self.assertEqual(fixture_reach.collect(root, root, root), {})
            (root / "rui-2.pcs").write_bytes(b"\1")
            with patch.object(fixture_reach, "lines", return_value={str(source): {1}}):
                self.assertEqual(fixture_reach.collect(root, root, root), {"src/x.zig": ["ran"]})
                (root / fixture_reach.RECORDING_STATUS).touch()
                with self.assertRaises(SystemExit):
                    fixture_reach.collect(root, root, root)

    def test_a_fixture_failure_is_distinct_from_a_recording_failure_before_any_file(self):
        with tempfile.TemporaryDirectory() as directory:
            status = Path(directory) / "pcs" / fixture_reach.RECORDING_STATUS

            def execute(command, **kwargs):
                if command[-1] == "recorder-failed":
                    with status.open("r+b") as prepared:
                        prepared.truncate(0)
                return subprocess.CompletedProcess(command, int(command[-1] == "fixture-failed"), stdout="revision")

            with patch.object(subprocess, "run", side_effect=execute):
                result = fixture_reach.run(["fixture-failed", "no-edges"], directory, directory)
                self.assertEqual(result["failed"], ["fixture-failed"])
                self.assertEqual(result["fixtures"], {"fixture-failed": {}, "no-edges": {}})
                with self.assertRaises(SystemExit):
                    fixture_reach.run(["no-edges", "recorder-failed"], directory, directory)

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
