import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import unit_reach
import unit_test_runner


def u32(value):
    return struct.pack("<I", value)


def recording(binary, tests):
    data = u32(len(binary)) + binary.encode()
    for name, edges in tests:
        data += u32(len(name.encode())) + name.encode() + u32(len(edges)) + b"".join(map(u32, edges))
    return data


SOURCE = """const std = @import("std");

const limit = 3;

pub fn alpha() u32 {
    return 1;
}

const Box = struct {
    fn beta() u32 {
        return 2;
    }
};

test "alpha runs" {
    _ = alpha();
}
"""


class RecordingTest(unittest.TestCase):
    def test_reads_binary_then_each_test_in_order(self):
        data = recording("/bin/unit-store", [("store.a.test.one", [4, 0]), ("store.a.test.none", []), ("é.test.x", [7])])
        self.assertEqual(unit_reach.read_recording(data),
                         ("/bin/unit-store", [("store.a.test.one", [4, 0]), ("store.a.test.none", []), ("é.test.x", [7])]))

    def test_a_cut_record_is_refused(self):
        data = recording("/bin/unit-store", [("store.a.test.one", [4, 0])])
        for cut in (2, 10, len(data) - 1):
            with self.subTest(cut=cut), self.assertRaisesRegex(ValueError, "truncated"):
                unit_reach.read_recording(data[:cut])


class InvertTest(unittest.TestCase):
    def test_cases(self):
        a, beta, top = ("src/a.zig", "alpha"), ("src/a.zig", "Box.beta"), ("src/a.zig", "")
        cases = {
            "a function is the indexes of the tests that ran it": (
                [("/n", [("b.test.y", [0, 1]), ("a.test.x", [0])])], {"/n": {0: a, 1: beta}},
                {"tests": ["a.test.x", "b.test.y"], "functions": {"src/a.zig": {"Box.beta": [1], "alpha": [0, 1]}}}),
            "edges with no owner add nothing, and a test that ran none is still a test": (
                [("/n", [("a.test.x", [5]), ("a.test.y", [])])], {"/n": {0: a}},
                {"tests": ["a.test.x", "a.test.y"], "functions": {}}),
            "two edges of one function count the test once": (
                [("/n", [("a.test.x", [0, 1, 2])])], {"/n": {0: a, 1: a, 2: top}},
                {"tests": ["a.test.x"], "functions": {"src/a.zig": {"": [0], "alpha": [0]}}}),
            "each binary reads its own owners": (
                [("/n", [("a.test.x", [0])]), ("/s", [("store.test.y", [0])])], {"/n": {0: a}, "/s": {0: beta}},
                {"tests": ["a.test.x", "store.test.y"], "functions": {"src/a.zig": {"Box.beta": [1], "alpha": [0]}}}),
            "two shards of one binary join": (
                [("/s", [("store.test.x", [0])]), ("/s", [("store.test.y", [0, 1])])], {"/s": {0: a, 1: beta}},
                {"tests": ["store.test.x", "store.test.y"], "functions": {"src/a.zig": {"Box.beta": [1], "alpha": [0, 1]}}}),
        }
        for name, (recordings, owners, expected) in cases.items():
            with self.subTest(name):
                self.assertEqual(unit_reach.invert(recordings, owners), expected)


class FunctionsTest(unittest.TestCase):
    def test_cases(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / "src/a.zig").write_text(SOURCE)
            function_of = unit_reach.Functions(root)
            cases = {
                "a function": (root / "src/a.zig", 6, ("src/a.zig", "alpha")),
                "a method keeps its container": (root / "src/a.zig", 11, ("src/a.zig", "Box.beta")),
                "a test block": (root / "src/a.zig", 16, ("src/a.zig", "test alpha runs")),
                "top-level code is the empty name": (root / "src/a.zig", 3, ("src/a.zig", "")),
                "a file no longer in src": (root / "src/gone.zig", 1, None),
                "a path outside the repository": (Path("/usr/lib/zig/std/std.zig"), 9, None),
            }
            for name, (path, line, expected) in cases.items():
                with self.subTest(name):
                    self.assertEqual(function_of(str(path), line), expected)


A_ZIG = SOURCE + """
fn lonely() u32 {
    return 4;
}
"""
B_ZIG = """const a = @import("a.zig");

fn helper() u32 {
    return a.Box.beta();
}

test "calls beta" {
    _ = helper();
}
"""
REACH = {"legs": {
    "sqlite": {"tests": ["a.test.alpha runs", "b.test.calls beta", "store.s.test.x"],
               "functions": {"src/a.zig": {"": [0], "alpha": [0], "test alpha runs": [0], "Box.beta": [1, 2]},
                             "src/b.zig": {"helper": [1], "test calls beta": [1]},
                             "src/store/s.zig": {"test x": [2]}}},
    "mysql": {"tests": ["store.s.test.mysql only", "store.s.test.x"],
              "functions": {"src/a.zig": {"Box.beta": [0, 1]}, "src/store/s.zig": {"test mysql only": [0], "test x": [1]}}},
}}
IMPORTERS = {"src/a.zig": {"src/b.zig"}, "src/q.sql": {"src/store/s.zig"},
             "src/data.zig": {"src/b.zig"}, "src/table.zig": {"src/data.zig"}}


class SelectTest(unittest.TestCase):
    def test_cases(self):
        def edit(old, new, mapped=A_ZIG):
            return {"src/a.zig": (A_ZIG, A_ZIG.replace(old, new), mapped)}

        before_lonely = A_ZIG.split("\nfn lonely")[0] + "\n"

        cases = {
            "an edited function runs the tests that ran it": (
                edit("return 1;", "return 5;"), ["a.test.alpha runs"], [], []),
            "a function MySQL ran runs its Store tests on both engines": (
                edit("return 2;", "return 6;"),
                ["b.test.calls beta", "store.s.test.mysql only", "store.s.test.x"], ["store.s.test.mysql only", "store.s.test.x"], []),
            "an edit outside every function runs whatever ran the file": (
                edit("const limit = 3;", "const limit = 4;"),
                ["a.test.alpha runs", "b.test.calls beta", "store.s.test.mysql only", "store.s.test.x"],
                ["store.s.test.mysql only", "store.s.test.x"], []),
            "a new function runs the tests of its file and its importers": (
                edit("fn lonely", "fn gamma() void {}\n\nfn lonely"), ["a.test.alpha runs", "b.test.calls beta"], [], []),
            "new test blocks run by name, a Store one on MySQL too": (
                {"src/a.zig": (A_ZIG, A_ZIG.replace("const Box = struct {", "const Box = struct {\n    test \"z\" {\n        _ = 1;\n    }\n"), A_ZIG),
                 "src/store/s.zig": ("", 'test "y" {\n    _ = 1;\n}\n', "")},
                ["a.Box.test.z", "store.s.test.y"], ["store.s.test.y"], []),
            "an embedded file runs whatever ran its embedder": (
                {"src/q.sql": (None, None, None)}, ["store.s.test.mysql only", "store.s.test.x"],
                ["store.s.test.mysql only", "store.s.test.x"], []),
            "an edited function no test ran is named": (
                edit("return 4;", "return 7;"), [], [], [("src/a.zig", "lonely")]),
            "a comment-only edit runs nothing": (edit("pub fn alpha", "// first\npub fn alpha"), [], [], []),
            "a Zig file outside src runs nothing": ({"tests/x.zig": ("", "fn x() void {}\n", "")}, [], [], []),
            "a changed file nothing embeds runs nothing": ({"docs/x.png": (None, None, None)}, [], [], []),
            "a function newer than the map runs the tests of its file and its importers": (
                edit("return 4;", "return 7;", mapped=before_lonely), ["a.test.alpha runs", "b.test.calls beta"], [], []),
            "a test block newer than the map runs by name when edited": (
                edit("    _ = alpha();", "    _ = alpha() + 1;", mapped=A_ZIG.replace('test "alpha runs"', 'test "alpha ran"')),
                ["a.test.alpha runs"], [], []),
            "a file newer than the map counts every edited function as new": (
                edit("return 4;", "return 7;", mapped=None), ["a.test.alpha runs", "b.test.calls beta"], [], []),
            "a top-level edit to a file that recorded nothing runs whatever ran its importers": (
                {"src/data.zig": ("const steps = .{1};\n", "const steps = .{1, 2};\n", "const steps = .{1};\n")},
                ["b.test.calls beta"], [], []),
            "importers that recorded nothing pass the edit on to theirs": (
                {"src/table.zig": ("pub const rows = 1;\n", "pub const rows = 2;\n", "pub const rows = 1;\n")},
                ["b.test.calls beta"], [], []),
            "a deleted file runs the tests that ran it": (
                {"src/b.zig": (B_ZIG, None, B_ZIG)}, ["b.test.calls beta"], [], []),
        }
        for name, (changes, sqlite, mysql, untested) in cases.items():
            with self.subTest(name):
                self.assertEqual(unit_reach.select(changes, REACH, IMPORTERS),
                                 {"sqlite": sqlite, "mysql": mysql, "untested": untested})

    def test_incomplete_maps(self):
        def leg(tests, functions, unrecorded=()):
            return {"tests": tests, "functions": functions, "unrecorded": list(unrecorded)}

        lonely = {"src/a.zig": (A_ZIG, A_ZIG.replace("return 4;", "return 7;"), A_ZIG)}
        alpha = {"src/a.zig": (A_ZIG, A_ZIG.replace("return 1;", "return 5;"), A_ZIG)}
        embedded = {"src/q.sql": (None, None, None)}
        sqlite_leg = REACH["legs"]["sqlite"]
        cases = {
            "a fully recorded map names an untested function": (
                {"sqlite": sqlite_leg}, lonely, [], [], [("src/a.zig", "lonely")]),
            "tests a leg never recorded run for any Zig edit, and nothing reads as untested": (
                {"sqlite": leg(sqlite_leg["tests"], sqlite_leg["functions"], ["c.test.crashed"])}, lonely,
                ["c.test.crashed"], [], []),
            "a leg that recorded nothing runs its whole inventory": (
                {"sqlite": leg([], {}, ["a.test.alpha runs", "store.s.test.x"])}, alpha,
                ["a.test.alpha runs", "store.s.test.x"], ["store.s.test.x"], []),
            "without a mysql leg the chosen Store tests run on MySQL too": (
                {"sqlite": sqlite_leg}, {"src/a.zig": (A_ZIG, A_ZIG.replace("return 2;", "return 6;"), A_ZIG)},
                ["b.test.calls beta", "store.s.test.x"], ["store.s.test.x"], []),
            "an unrecorded test does not run for a non-Zig edit": (
                {"sqlite": leg(sqlite_leg["tests"], sqlite_leg["functions"], ["c.test.crashed"])}, embedded,
                ["store.s.test.x"], ["store.s.test.x"], []),
        }
        for name, (legs, changes, sqlite, mysql, untested) in cases.items():
            with self.subTest(name):
                self.assertEqual(unit_reach.select(changes, {"legs": legs}, IMPORTERS),
                                 {"sqlite": sqlite, "mysql": mysql, "untested": untested})

    def test_names(self):
        for path, function, expected in (("src/a.zig", "test x y", "a.test.x y"),
                                          ("src/store/tests/s.zig", "Outer.Inner.test the test", "store.tests.s.Outer.Inner.test.the test"),
                                          ("src/a.zig", 'test its \\"Chat name\\" under it', 'a.test.its "Chat name" under it'),
                                          ("src/a.zig", "Box.test a \\\\ b \\n \\t \\' end", "a.Box.test.a \\ b \n \t ' end"),
                                          ("src/a.zig", "test \\x41\\u{1F600} \\xc3\\xa9", "a.test.A\U0001F600 é")):
            with self.subTest(function):
                self.assertEqual(unit_reach.test_name(path, function), expected)


class WorkingChangesTest(unittest.TestCase):
    def test_reads_text_only_for_zig_and_the_map_commit_beside_the_base(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def git(*arguments):
                return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *arguments], cwd=root,
                                      check=True, capture_output=True, text=True).stdout.strip()

            git("init", "-q")
            (root / "src").mkdir()
            (root / "src/a.zig").write_text("fn a() void {}\n")
            git("add", ".")
            git("commit", "-qm", "map")
            mapped = git("rev-parse", "HEAD")
            (root / "src/pixel.png").write_bytes(b"\x89PNG\xff\xfe")
            (root / "src/a.zig").write_text("fn a() void {}\nfn b() void {}\n")
            git("add", ".")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD")
            (root / "src/pixel.png").write_bytes(b"\x89PNG\x00\xff")
            (root / "src/a.zig").write_text("fn a() void {}\nfn b() u8 {}\n")
            (root / "notes.md").write_text("new\n")
            git("add", "notes.md")
            self.assertEqual(unit_reach.working_changes(base, "0" * len(mapped), root)["src/a.zig"],
                             ("fn a() void {}\nfn b() void {}\n", "fn a() void {}\nfn b() u8 {}\n", None))
            self.assertEqual(unit_reach.working_changes(base, mapped, root), {
                "notes.md": (None, None, None),
                "src/a.zig": ("fn a() void {}\nfn b() void {}\n", "fn a() void {}\nfn b() u8 {}\n", "fn a() void {}\n"),
                "src/pixel.png": (None, None, None),
            })


class LegEnvironmentTest(unittest.TestCase):
    MYSQL = {"RUI_TEST_MYSQL_SOCKET": "/s", "RUI_TEST_MYSQL_ROOT_PASSWORD": "p", "RUI_TEST_MYSQL_RECORD": "/r"}

    def test_cases(self):
        cases = {
            "sqlite drops MySQL and keeps other required engines": (
                "sqlite", {**self.MYSQL, "RUI_TEST_REQUIRE_ENGINES": "sqlite,mysql", "PATH": "/bin"},
                {"RUI_TEST_REQUIRE_ENGINES": "sqlite", "PATH": "/bin"}),
            "sqlite with only MySQL required requires nothing": (
                "sqlite", {**self.MYSQL, "RUI_TEST_REQUIRE_ENGINES": "mysql"}, {}),
            "mysql requires MySQL": (
                "mysql", {**self.MYSQL, "RUI_TEST_REQUIRE_ENGINES": "sqlite"},
                {**self.MYSQL, "RUI_TEST_REQUIRE_ENGINES": "mysql,sqlite"}),
            "mysql already required stays once": (
                "mysql", {**self.MYSQL, "RUI_TEST_REQUIRE_ENGINES": "mysql"},
                {**self.MYSQL, "RUI_TEST_REQUIRE_ENGINES": "mysql"}),
        }
        for name, (leg, environ, expected) in cases.items():
            with self.subTest(name):
                self.assertEqual(unit_reach.leg_environment(leg, environ), expected)

    def test_mysql_without_a_server_stops(self):
        with self.assertRaises(SystemExit):
            unit_reach.leg_environment("mysql", {"RUI_TEST_MYSQL_SOCKET": "/s"})


class RunRootTest(unittest.TestCase):
    def test_root_selection_and_build_options(self):
        native, store = "a.test.alpha runs", "store.s.test.x"
        cases = [([], [], []),
                 ([native], ["test-native"], ["-Dunit-binary=native"]),
                 ([store], ["test-store"], ["-Dunit-binary=store"]),
                 ([store, native], ["test-native", "test-store"], [])]
        for names, targets, options in cases:
            with self.subTest(names=names):
                self.assertEqual(unit_reach.roots(names), targets)
                self.assertEqual(unit_reach.binary_options(names), options)

    def test_empty_selection_installs_nothing(self):
        with tempfile.TemporaryDirectory() as prefix:
            self.assertEqual(unit_reach.run_selected({"sqlite": [], "mysql": []}, prefix, os.environ), 0)
            self.assertEqual(list(Path(prefix).iterdir()), [])

    @unittest.skipUnless(os.environ.get("RUI_TEST_ZIG_UNIT_BINARIES") == "1",
                         "set RUI_TEST_ZIG_UNIT_BINARIES=1 to build the unit roots")
    def test_touched_installs_only_the_roots_it_runs(self):
        native = "chat_compose.test.chat actions recover one captured loan, refresh once and leave the next draft alone"
        store = "store.tests.session_list.test.a Session creation that rolls back never reaches a since listing"
        for names, expected in (([native], ["unit-native"]), ([store], ["unit-store"]),
                                ([store, native], ["unit-native", "unit-store"])):
            with self.subTest(names=names), tempfile.TemporaryDirectory() as prefix:
                self.assertEqual(unit_reach.run_selected({"sqlite": names, "mysql": []}, prefix, os.environ), 0)
                self.assertEqual(sorted(path.name for path in (Path(prefix) / "bin").iterdir()), expected)

    def test_each_root_leaves_the_deadline_to_store_shards(self):
        for target, (binary, mode) in unit_reach.ROOTS.items():
            with self.subTest(target):
                command = unit_reach.root_command(Path("/bin"), target, Path("/repo"))
                self.assertEqual(command[2:], ["/repo/tests/ci/store_shards.py", mode, f"/bin/{binary}"])


@unittest.skipUnless(shutil.which("zig") and shutil.which("addr2line") and os.environ.get("RUI_TEST_ZIG_REACH_PROBE") == "1",
                     "set RUI_TEST_ZIG_REACH_PROBE=1 to compile and record a reach build")
class CompiledReachTest(unittest.TestCase):
    def test_each_test_records_only_what_it_ran(self):
        zig = shutil.which("zig")
        environment = subprocess.check_output([zig, "env"], text=True)
        lib = json.loads(re.search(r'\.lib_dir = ("(?:[^"\\]|\\.)*")', environment)[1])
        with tempfile.TemporaryDirectory(prefix="unit reach ") as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / "reach").mkdir()
            source = root / "src/probe.zig"
            source.write_text("""const std = @import("std");

noinline fn alpha(value: u32) u32 {
    if (value > 3) return value * 2;
    return value + 1;
}

noinline fn beta(value: u32) u32 {
    if (value > 5) return value - 1;
    return value * 3;
}

test "first" {
    try std.testing.expect(alpha(std.testing.random_seed | 4) > 0);
}

test "second" {
    try std.testing.expect(beta(std.testing.random_seed | 8) > 0);
}

fn gamma(_: void, smith: *std.testing.Smith) !void {
    try std.testing.expect(alpha(smith.value(u8)) > 0);
}

test "fuzzed corpus" {
    try std.testing.fuzz({}, gamma, .{ .corpus = &.{"a"} });
}

test "line\\nbreak \\"quoted\\" \\\\ \\u{e9}" {
    try std.testing.expect(beta(1) > 0);
}
""")
            (root / "partition.zig").write_text((Path(__file__).resolve().parents[2] / "src/unit_test_partition.zig").read_text())
            (root / "options.zig").write_text(f"pub const root: usize = 0;\npub const reach_prefix = {json.dumps(str(root / 'reach/unit-'))};\n")
            runner = root / "runner.zig"
            runner.write_text(unit_test_runner.generate((Path(lib) / "compiler/test_runner.zig").read_text()))
            binary = root / "probe"
            subprocess.run([zig, "test", "--test-no-exec", "-fllvm", "-ffuzz", "-OReleaseSafe", "-lc",
                            "--test-runner", str(runner), "--dep", "unit_test_partition", "--dep", "unit_test_options",
                            f"-Mroot={source}", f"-Munit_test_partition={root / 'partition.zig'}",
                            f"-Munit_test_options={root / 'options.zig'}", f"-femit-bin={binary}"],
                           check=True, capture_output=True, timeout=600)
            subprocess.run([str(binary)], check=True, capture_output=True, timeout=60, cwd=root)
            reach = unit_reach.collect(root / "reach", root)
            escaped = next(name for _, _, name in unit_reach.functions(source.read_text()) if "break" in name)
            chosen = [unit_reach.test_name("src/probe.zig", escaped), "probe.test.first", "probe.test.absent"]
            (root / "chosen.names").write_bytes(unit_reach.names_file(chosen))
            for path in (root / "reach").iterdir():
                path.unlink()
            subprocess.run([str(binary)], check=True, capture_output=True, timeout=60, cwd=root,
                           env=dict(os.environ, RUI_UNIT_NAMES=str(root / "chosen.names")))
            self.assertEqual(unit_reach.collect(root / "reach", root)["tests"], sorted(chosen[:2]))
        self.assertEqual(reach["tests"], ["probe.test.first", "probe.test.fuzzed corpus", "probe.test.line\nbreak \"quoted\" \\ é",
                                          "probe.test.second"])
        ran = {name: {reach["tests"][index] for index in tests} for name, tests in reach["functions"]["src/probe.zig"].items()}
        self.assertEqual(ran["alpha"], {"probe.test.first", "probe.test.fuzzed corpus"})
        self.assertEqual(ran["beta"], {"probe.test.second", "probe.test.line\nbreak \"quoted\" \\ é"})


if __name__ == "__main__":
    unittest.main()
