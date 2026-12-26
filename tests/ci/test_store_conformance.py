from pathlib import Path
import re
import tempfile
import unittest

from store_conformance import ROOT, TESTS, check, conformance_sources, fixture_verdict

class StoreConformanceTest(unittest.TestCase):
    def test_fixture_verdicts_agree_with_the_zig_check(self):
        source = (ROOT / "src/store/testing.zig").read_text()
        cases = source[source.index("pub const fixture_text_cases"):]
        cases = re.findall(r'\.text = "((?:\\.|[^"\\])*)", \.refused = (true|false)', cases[:cases.index("};")])
        self.assertGreater(len(cases), 10)
        for text, refused in cases:
            with self.subTest(text=text):
                self.assertEqual(fixture_verdict(text.replace('\\"', '"')), refused == "true")

    def test_repository_conformance_files_name_no_sqlite_mechanism(self):
        sources = conformance_sources()
        names = [name for name, _ in sources]
        self.assertEqual(names[:2], [TESTS, "src/store/engine_contract.zig"])
        self.assertTrue(all(name.startswith("src/store/tests/") for name in names[2:]))
        self.assertGreater(len(names), 1)
        self.assertIsNone(check(sources))

    def test_conformance_sources_read_tests_zig_and_every_domain_file(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in (TESTS, "src/store/engine_contract.zig", "src/store/tests/b.zig", "src/store/tests/nested/a.zig",
                         "src/store/sqlite_tests.zig", "src/store/sqlite_tests/c.zig", "src/store/testing.zig"):
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(name)
            self.assertEqual(conformance_sources(root), [
                (TESTS, TESTS), ("src/store/engine_contract.zig", "src/store/engine_contract.zig"),
                ("src/store/tests/b.zig", "src/store/tests/b.zig"),
                ("src/store/tests/nested/a.zig", "src/store/tests/nested/a.zig")])

    def test_check_reports_a_violation_in_a_domain_file(self):
        clean = 'const store_testing = @import("../testing.zig");\ntest "t" {\n    try std.testing.expect(true);\n}\n'
        self.assertIsNone(check([(TESTS, ""), ("src/store/tests/a.zig", clean)]))
        problem = check([(TESTS, ""), ("src/store/tests/a.zig", clean),
                         ("src/store/tests/b.zig", 'test "t" {\n    try sqlite.exec(db, s);\n}\n')])
        self.assertEqual(problem, "src/store/tests/b.zig:2 names 'sqlite.', a SQLite mechanism; "
                                  "move the test to the SQLite test files under src/store/sqlite_tests/")

    def test_check_refuses_sqlite_imports_from_a_domain_file(self):
        for module in ("../sqlite.zig", "../sqlite_tests.zig", "../sqlite_tests/x.zig", "sqlite.zig",
                       "sqlite_tests.zig", "sqlite_tests/x.zig"):
            with self.subTest(module=module):
                self.assertEqual(check([("src/store/tests/a.zig", f'const s = @import("{module}");\n')]),
                                 "src/store/tests/a.zig imports a SQLite module; SQLite-only tests belong in "
                                 "the SQLite test files under src/store/sqlite_tests/")
        for module in ("../testing.zig", "../tests.zig", "../sqlite_shim/x.zig"):
            with self.subTest(module=module):
                self.assertIsNone(check([("src/store/tests/a.zig", f'const s = @import("{module}");\n')]))

    def test_check_recognizes_imports_in_helpers_and_tests(self):
        for source in ('const s = @import( "sqlite.zig" );',
                       'test "t" { _ = @import(// helper\n "../sqlite_tests/a.zig"); }'):
            with self.subTest(source=source):
                self.assertIn("imports a SQLite module", check([(TESTS, source)]) or "")

    def test_check_ignores_import_examples(self):
        for source in ('// @import("sqlite.zig")', r'const s = "@import(\"sqlite.zig\")";',
                       'const s =\n' + r'    \\@import("sqlite.zig")' + '\n;'):
            with self.subTest(source=source):
                self.assertIsNone(check([(TESTS, source)]))

    def test_check_reports_unrecognized_imports_with_the_file(self):
        self.assertIn(TESTS, check([(TESTS, 'const s = @import(path);')]) or "")

    def test_check_refuses_each_sqlite_name_in_code(self):
        for line in ("x(storage.database);", "try sqlite.exec(db, s);", "_ = c.sqlite3_step(s);",
                     "if (r == c.SQLITE_ROW) {}", "try expect(2, a.passes);", "storage.statements.count();",
                     "_ = storage.testing_content_work.read.load(.monotonic);",
                     "storage.openWithOptions(io, d, r, .{});"):
            with self.subTest(line=line):
                self.assertIsNotNone(check([(TESTS, f"test \"t\" {{\n    {line}\n}}\n")]))
        self.assertIsNotNone(check([(TESTS, 'const sqlite = @import("sqlite.zig");\n')]))

    def test_check_reports_the_line_where_a_sqlite_open_starts(self):
        for first in ("std.testing.io", "\n        std.testing.io", " // input\n        io", "io // input\n    "):
            with self.subTest(first=first):
                source = ('test "open" {\n'
                          '    // storage.open(io, database, root);\n'
                          f'    try storage.open({first}, database, root);\n}}\n')
                self.assertIn(f"{TESTS}:3 names '.open(", check([(TESTS, source)]) or "")

    def test_check_ignores_open_examples_and_unrelated_calls(self):
        for source in ('const s = "Store.open(std.testing.io, path)";', '// Store.open(io, path)',
                       'const s =\n' + r'    \\Store.open(io, path)' + '\n;', 'try Store.open(\n    other, path);'):
            with self.subTest(source=source):
                self.assertIsNone(check([(TESTS, source)]))

    def test_check_ignores_strings_and_comments(self):
        self.assertIsNone(check([(TESTS, '// sqlite.exec(storage.database)\nconst s = @embedFile("sqlite.zig");\n'
                                         'const t = "c.sqlite3_step";\n')]))


if __name__ == "__main__":
    unittest.main()
