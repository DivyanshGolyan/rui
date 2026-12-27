from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from import_architecture import (TOKEN, production_imports, scoped_imports, server_overview_boundary,
                                 store_boundary, tests_reached, widgets_boundary)

tests_reached.__test__ = False


class ImportArchitectureTest(unittest.TestCase):
    def test_repository_store_boundary(self):
        store_boundary(Path(__file__).resolve().parents[2])

    def test_repository_tests_are_all_named_by_a_test(self):
        tests_reached(Path(__file__).resolve().parents[2])

    def test_registry_sources_count_and_removed_roots_still_fail(self):
        root = Path(__file__).resolve().parents[2]
        import build_files
        rows = build_files.unit_root_rows(root)
        tests_reached(root)
        with patch("build_files.unit_root_rows", return_value=[row for row in rows if row["source"] != "src/parser_fuzz_tests.zig"]):
            with self.assertRaisesRegex(ValueError, r"no longer builds test roots \['src/parser_fuzz_tests.zig'\]"):
                tests_reached(root)

    def test_registry_source_discovery_does_not_enrich_runner_namespaces(self):
        root = Path(__file__).resolve().parents[2]
        with patch("build_files.unit_roots", side_effect=FileNotFoundError("runner namespace is unavailable")):
            tests_reached(root)

    def test_renderer_tick_registration_belongs_to_root(self):
        src = Path(__file__).resolve().parents[2] / "src"
        owners = set()
        for path in src.rglob("*.zig"):
            tokens = [token for token in TOKEN.findall(path.read_text()) if not token.startswith(("//", "\\"))]
            calls = zip(tokens, tokens[1:], tokens[2:], tokens[3:])
            if any((dot, name, paren) == (".", "tick", "(") and argument != ")"
                   for dot, name, paren, argument in calls):
                owners.add(path.relative_to(src).as_posix())
        self.assertEqual({"Root.zig"}, owners)

    def test_repository_widgets_are_independent(self):
        widgets_boundary(Path(__file__).resolve().parents[2])

    def test_repository_server_does_not_import_overview_view(self):
        server_overview_boundary(Path(__file__).resolve().parents[2])

    def test_server_overview_boundary_rejects_server_imports_and_allows_the_view_client(self):
        clean = {"src/overview_view.zig": "const x = 1;", "src/OverviewLines.zig": 'const v = @import("overview_view.zig");',
                 "src/server.zig": 'const std = @import("std");'}
        for declaration in ('const v = @import("overview_view.zig");', 'const v = @import("./overview_view.zig");',
                            'test { _ = @import("overview_view.zig"); }'):
            with self.subTest(declaration=declaration), tempfile.TemporaryDirectory() as directory:
                root = self.store_tree(directory, clean)
                server_overview_boundary(root)
                self.store_tree(root, {"src/server_mcp_tests.zig": declaration})
                with self.assertRaisesRegex(ValueError, "must not"):
                    server_overview_boundary(root)

    def test_widgets_boundary_covers_unreached_files_and_test_imports(self):
        clean = {
            "src/widgets/One.zig": 'const std = @import("std"); const vaxis = @import("vaxis"); '
                                   'test { _ = @import("nested/Two.zig"); }',
            "src/widgets/nested/Two.zig": 'const one = @import("../One.zig");',
            "src/Root.zig": 'const value = 1;',
        }
        for imported in ("../Root.zig", "../../Root.zig", "root", "sqlite", "/tmp/Outside.zig"):
            for declaration in ('const x = @import("{}");', 'test {{ _ = @import("{}"); }}'):
                with self.subTest(imported=imported, declaration=declaration), tempfile.TemporaryDirectory() as directory:
                    root = self.store_tree(directory, clean)
                    widgets_boundary(root)
                    self.store_tree(root, {"src/widgets/Unreached.zig": declaration.format(imported)})
                    with self.assertRaisesRegex(ValueError, "widgets import only"):
                        widgets_boundary(root)

    def test_widgets_boundary_rejects_symlink_escape_and_nonliteral_import(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.store_tree(directory, {"src/Root.zig": 'const x = 1;',
                                               "src/widgets/One.zig": 'const x = @import("Alias.zig");'})
            (root / "src/widgets/Alias.zig").symlink_to(root / "src/Root.zig")
            with self.assertRaisesRegex(ValueError, "widgets import only"):
                widgets_boundary(root)
            (root / "src/widgets/Alias.zig").unlink()
            (root / "src/widgets/One.zig").write_text('const x = @import(target);')
            with self.assertRaisesRegex(ValueError, "requires literal"):
                widgets_boundary(root)

    def test_widget_paths_select_the_import_policy_before_builds(self):
        from prepush import policy_tests

        for path in ("src/widgets/One.zig", "src/widgets/nested/Two.zig"):
            with self.subTest(path=path):
                self.assertEqual(policy_tests([path])["test_import_architecture.py"], {"*"})

    def test_a_production_import_alone_does_not_reach_a_files_tests(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / "tests").mkdir()
            files = {
                "tests.zig": 'const cores = .{@import("core.zig")};\ntest { _ = @import("used.zig"); }',
                "core.zig": 'test "a test-only root names every import" {}',
                "used.zig": 'const alias = @import("aliased.zig");\nconst lazy = @import("lazy.zig");\n'
                            'test "used" { _ = alias.f; }',
                "aliased.zig": 'pub fn f() void {}\ntest "named through an alias" {}',
                "lazy.zig": 'pub fn f() void {}\ntest "never named by a test" {}',
                "plain.zig": 'pub fn f() void {}',
            }
            files["module.zig"] = ('const production = @import("production.zig");\nconst Nested = struct { pub const deep = '
                                   '@import("deep.zig"); };\npub fn f() void { _ = production; }\ntest { _ = Nested.deep; }')
            files["production.zig"] = 'test "a module root counts only what its tests name" {}'
            files["deep.zig"] = 'test "a nested alias" {}'
            for name, source in files.items():
                (root / "src" / name).write_text(source)
            (root / "build.zig").write_text('b.path("src/tests.zig"); b.path("src/module.zig");')
            roots = (("src/tests.zig",), ("src/module.zig",))
            with self.assertRaisesRegex(ValueError, r"tests may never compile[^\n]*\n  src/lazy\.zig\n  src/production\.zig$"):
                tests_reached(root, *roots)
            (root / "src/used.zig").write_text(files["used.zig"] + '\ntest { _ = lazy; _ = @import("production.zig"); }')
            tests_reached(root, *roots)
            (root / "build.zig").write_text('b.path("src/tests.zig");')
            with self.assertRaisesRegex(ValueError, r"no longer builds test roots \['src/module.zig'\]"):
                tests_reached(root, *roots)

    def test_only_a_reference_to_the_import_reaches_its_tests(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.store_tree(directory, {
                "build.zig": 'b.path("src/module.zig");',
                "src/leaf.zig": 'pub const size = 1; test "leaf" {}',
            })
            module = root / "src/module.zig"
            declarations = ('const lazy = @import("leaf.zig");\n'
                            'const S = struct { lazy: usize = 1, other: usize = 2 };\n')
            for body in ("const s = S{}; _ = s.other;", "const s = S{}; _ = s.lazy;",
                         "_ = S{ .lazy = 7 };", "_ = .lazy;", "const E = enum { lazy }; _ = E.lazy;",
                         "const T = struct { lazy: u8 = 0 }; _ = T{};", "lazy: { break :lazy; }"):
                with self.subTest(body=body):
                    source = declarations + 'test "root" { ' + body + ' }'
                    module.write_text(source)
                    self.assertEqual(production_imports(source), {"leaf.zig"})
                    with self.assertRaisesRegex(ValueError, r"\n  src/leaf\.zig$"):
                        tests_reached(root, (), ("src/module.zig",))
            for body in ("_ = lazy;", '_ = @"lazy";', "_ = @This().lazy;",
                         "const ptr: *const lazy = undefined; _ = ptr;", "const a = [_]u8{0}; _ = a[0..lazy.size];"):
                with self.subTest(body=body):
                    module.write_text('test { ' + body + ' }\n' + declarations)
                    tests_reached(root, (), ("src/module.zig",))

    def test_same_named_imports_belong_to_their_containers(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.store_tree(directory, {
                "build.zig": 'b.path("src/module.zig");',
                "src/a.zig": 'test "a" {}',
                "src/b.zig": 'test "b" {}',
            })
            module = root / "src/module.zig"
            declarations = ('const A = struct { pub const deep = @import("a.zig"); };\n'
                            'const B = union(enum) { value: u8, pub const deep = @import("b.zig"); };\n')
            for body, missing in (
                    ("_ = A.deep;", ["src/b.zig"]),
                    ("_ = B.deep;", ["src/a.zig"]),
                    ("const Alias = A; _ = Alias.deep;", ["src/b.zig"]),
                    ("_ = (A).deep;", ["src/b.zig"]),
                    ("const C = struct { pub const A = B; }; _ = C.A.deep;", ["src/a.zig"]),
                    ("{ const T = A; _ = T.deep; } { const T = B; _ = T; }", ["src/b.zig"]),
                    ("const deep = 1; _ = deep;", ["src/a.zig", "src/b.zig"]),
                    ("const n: ?u8 = 1; if (n) |deep| { _ = deep; }", ["src/a.zig", "src/b.zig"])):
                with self.subTest(body=body):
                    module.write_text(declarations + 'test { ' + body + ' }')
                    with self.assertRaises(ValueError) as error:
                        tests_reached(root, (), ("src/module.zig",))
                    self.assertEqual([line.strip() for line in str(error.exception).splitlines()[1:]], missing)
            module.write_text(declarations + 'test { _ = A.deep; _ = B.deep; }')
            tests_reached(root, (), ("src/module.zig",))

    def test_numbers_do_not_name_import_aliases(self):
        source = 'const cpu = @import("leaf.zig"); const x86 = cpu;'
        self.assertEqual(scoped_imports(source + 'test { _ = 0x86; }'), ({"leaf.zig"}, set(), True))
        self.assertEqual(scoped_imports(source + 'test { _ = x86; }'), ({"leaf.zig"}, {"leaf.zig"}, True))

    def test_bounds_before_colons_still_name_imports(self):
        source = 'const size = @import("leaf.zig").size;'
        for body, expected in (
                ('_ = [size:0]u8;', {"leaf.zig"}),
                ('const a = [_]u8{1,0}; _ = a[0..size :0];', {"leaf.zig"}),
                ('_ = *align(1:size:1) u1;', {"leaf.zig"}),
                ('_ = [size: { break :size 1; }]u8;', set()),
                ('size: while (true) { break :size; }', set()),
                ('const T = struct { size: u8 = 0 }; _ = T{};', set())):
            with self.subTest(body=body):
                self.assertEqual(scoped_imports(source + 'test { ' + body + ' }')[1], expected)

    def test_grouping_preserves_a_namespace_but_calls_change_the_receiver(self):
        source = ('const A = struct { pub const deep = @import("leaf.zig"); };'
                  'fn other(comptime _: type) type { return struct { pub const deep = 1; }; }')
        for body, expected in (
                ('try (A).deep.run();', {"leaf.zig"}),
                ('_ = 1 + (A).deep.size;', {"leaf.zig"}),
                ('_ = if (true) (A).deep.size else 0;', {"leaf.zig"}),
                ('_ = out: { break :out (A).deep.size; };', {"leaf.zig"}),
                ('var i: u8 = 0; while (i < 1) : (i += 1) (A).deep.run() catch {};', {"leaf.zig"}),
                ('var next: ?usize = 0; while (next) |_| : (next = null) (A).deep.run() catch {};', {"leaf.zig"}),
                ('_ = [@sizeOf(u8):(other)(A).deep]u8;', set()),
                ('_ = [1](A).deep.T;', {"leaf.zig"}),
                ('_ = other((A).deep).deep;', {"leaf.zig"}),
                ('_ = other(A).deep;', set()),
                ('_ = (other)((A)).deep;', set()),
                ('const f = &other; _ = f.*(A).deep;', set())):
            with self.subTest(body=body):
                self.assertEqual(scoped_imports(source + 'test { ' + body + ' }')[1], expected)

    def test_parentheses_preserve_an_import_initializer(self):
        source = 'const size = (@import("leaf.zig")).size;'
        self.assertEqual(scoped_imports(source + 'test { _ = size; }')[1], {"leaf.zig"})
        self.assertEqual(scoped_imports(source + 'test { _ = .size; }')[1], set())

    def test_only_unfinished_aliases_form_cycles(self):
        namespace = ('const A = struct { pub const Self = A; pub const Loop = A.Loop; '
                     'pub const deep = @import("leaf.zig"); };')
        for path, expected in (('A.Self.deep', {"leaf.zig"}), ('A.Self.Self.deep', {"leaf.zig"}),
                               ('A.Self', set()), ('A.Loop.deep', set())):
            with self.subTest(path=path):
                self.assertEqual(scoped_imports(namespace + 'test { _ = ' + path + '; }')[1], expected)
        cycle = 'const C = D.x; const D = C.y;'
        self.assertEqual(scoped_imports(namespace + cycle + 'test { _ = C.deep; }')[1], set())

    def test_each_member_visits_both_conditional_namespaces(self):
        source = ('const A = if (true) '
                  'struct { pub const Self = A; pub const deep = @import("a.zig"); } else '
                  'struct { pub const Self = A; pub const deep = @import("b.zig"); };')
        path = 'A' + '.Self' * 32
        self.assertEqual(scoped_imports(source + 'test { _ = ' + path + '.deep; }')[1], {"a.zig", "b.zig"})

    def test_nested_tests_resolve_names_in_their_own_namespace(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.store_tree(directory, {
                "build.zig": 'b.path("src/module.zig");',
                "src/module.zig": 'const Outer = struct {\n'
                                  '    const deep = @import("a.zig");\n'
                                  '    test { _ = deep; }\n'
                                  '};\n'
                                  'const Other = struct { pub const deep = @import("b.zig"); };\n'
                                  'test { _ = Outer; }',
                "src/a.zig": 'test "a" {}',
                "src/b.zig": 'test "b" {}',
            })
            with self.assertRaisesRegex(ValueError, r"tests may never compile[^\n]*\n  src/b\.zig$"):
                tests_reached(root, (), ("src/module.zig",))

    def test_lexical_noise_and_anonymous_tests_do_not_create_dependencies(self):
        source = r'''
// @import("comment.zig") {
const text = "@import(\"string.zig\") }";
const multiline =
    \\ @import("multiline.zig") {
;
test { _ = @import("test.zig"); }
const x = @import("real.zig");
const brace = '}';
test "nested" { const S = struct { fn f() void { _ = @import("nested.zig"); } }; }
const y = @import("after.zig");
'''
        self.assertEqual(production_imports(source), {"real.zig", "after.zig"})

    def test_store_test_adapter_is_not_a_production_dependency(self):
        root = Path(__file__).resolve().parents[2]
        self.assertNotIn("../model_adapter.zig", production_imports((root / "src/store/tests.zig").read_text()))

    def store_tree(self, directory, files):
        root = Path(directory)
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)
        return root

    def test_store_boundary_covers_every_source_file_and_its_tests(self):
        files = {
            "src/store.zig": 'pub const Store = @import("store/Store.zig").Store; // fn\ntest { _ = @import("store/tests.zig"); }',
            "src/store/Store.zig": 'const a = @import("domain/a.zig");\nconst p = @import("../protocol.zig");',
            "src/store/domain/a.zig": 'const store_core = @import("../Store.zig");',
            "src/store/tests.zig": 'test { _ = @import("../server.zig"); }',
            "src/protocol.zig": "const value = 1;",
            "src/server.zig": 'const store = @import("store.zig");',
            "src/store/wire/mysql.zig": 'const std = @import("std");',
            "src/logic_tests.zig": 'test { _ = @import("store/wire/mysql.zig"); _ = @import("store/write_batch.zig"); _ = @import("store/pass_plan.zig"); _ = @import("store/round_order.zig"); }',
        }
        for name, text, error in (
                ("src/unreached.zig", 'test { _ = @import("store/domain/a.zig"); }', "import src/store.zig instead"),
                ("src/http/deep.zig", 'const s = @import("../store/Store.zig");', "import src/store.zig instead"),
                ("src/tests.zig", 'test { _ = @import("store/tests.zig"); }', "import src/store.zig instead"),
                ("src/store/domain/a.zig", 'test { _ = @import("../../store.zig"); }', "import each other directly"),
                ("src/store/schema.zig", 'const facade = @import("../store.zig");', "import each other directly"),
                ("src/store/wire/mysql.zig", 'const s = @import("../Store.zig");', "imports only wire/"),
                ("src/store/schema.zig", 'const h = @import("../http/Engine.zig");', "does not depend on HTTP"),
                ("src/store.zig", "pub fn helper() void {}", "declares a function")):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                root = self.store_tree(directory, files)
                store_boundary(root)
                self.store_tree(directory, {name: text})
                with self.assertRaisesRegex(ValueError, error):
                    store_boundary(root)
