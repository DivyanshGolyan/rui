import re
import tempfile
import unittest
from pathlib import Path

from rsql_table import fingerprint_error, render, slot, table_error

PRODUCT = 'pub const rsql_table_inputs = [_][]const u8{ "a.zig", "b.zig" };\n'
CURRENT = "d1311121114a1397a0efc2efd738bfd9"


class RsqlTableTest(unittest.TestCase):
    def test_every_comptime_slot_kind_keeps_its_kind_in_the_table(self):
        # rsql.zig writes these letters in templateRecord; a slot written as another kind binds the wrong value.
        self.assertEqual(slot("n"), ".now")
        self.assertEqual(slot("a3"), ".{ .argument = 3 }")
        self.assertEqual(slot("s2"), ".{ .served = 2 }")
        self.assertEqual(slot("m2"), ".{ .admits = 2 }")
        with self.assertRaises(ValueError):
            slot("x1")

    def test_ci_84_statement_table_comparison(self):
        def table(inputs, statements, fixtures):
            return (f'pub const inputs = "{inputs}";\n'
                    'pub const entries = struct {\n' + statements + '};\n'
                    + ('pub const fixtures = struct {\n' + fixtures + '};\n' if fixtures
                       else 'pub const fixtures = struct {};\n'))

        statement = '    pub const @"select": rsql.TableEntry = .{};\n'
        extra_statement = '    pub const @"insert": rsql.TableEntry = .{};\n'
        fixture = '    pub const @"fixture": rsql.FixtureEntry = .{ .parts = &.{ "a" } };\n'
        changed_fixture = '    pub const @"fixture": rsql.FixtureEntry = .{ .parts = &.{ "b" } };\n'
        other_fixture = '    pub const @"other": rsql.FixtureEntry = .{};\n'
        base = table("abc", statement, fixture)
        error = ("src/store/rsql_table.zig differs from what the comptime path renders; "
                 "run `python3 tests/ci/rsql_table.py generate` and commit it")
        cases = (
            ("identical", base, base, (None, 0, 0)),
            ("missing fixture", table("abc", statement, ""), base, (None, 1, 0)),
            ("unused fixture", table("abc", statement, fixture + other_fixture), base, (None, 0, 1)),
            ("different fixture", table("abc", statement, changed_fixture), base, (error, 0, 0)),
            ("missing statement", table("abc", "", fixture), base, (error, 0, 0)),
            ("extra statement", table("abc", statement + extra_statement, fixture), base, (error, 0, 0)),
            ("different inputs", table("def", statement, fixture), base, (error, 0, 0)),
            ("different schema", base + "schema value one\n", base + "schema value two\n", (error, 0, 0)),
            ("escaped fixture name", table("abc", statement, '    pub const @"x\\"y": rsql.FixtureEntry = .{};\n'),
             table("abc", statement, '    pub const @"x\\"y": rsql.FixtureEntry = .{};\n'), (None, 0, 0)),
        )
        for name, checked_in, rendered, expected in cases:
            with self.subTest(name):
                self.assertEqual(table_error(checked_in, rendered), expected)

        def record(*fields):
            return b"\x1f".join(fields) + b"\x1c"

        def schema(name, value, key=b"schema-key"):
            return record(b"schema", name, value, key)

        def statement_record(kind, text, signature=b"sig", sqlite=b"sqlite", parts=b"mysql", key=b"checker\x1eturn:7,"):
            return record(kind, text, signature, sqlite, parts, b"a0,n,", b"0", b"select_one", b"", key)

        def fixture_record(text, parts=b"mysql", key=b"checker\x1e"):
            return record(b"fixture", text, parts, b"a0,n,", key)

        values = {
            b"sqlite_objects": b"table\x1esqlite_object\x1eCREATE TABLE s",
            b"mysql_objects": b"table\x1emysql_object\x1eCREATE TABLE m",
            b"sqlite_ddl": b"sqlite ddl", b"mysql_ddl": b"mysql ddl",
            b"sqlite_plain_objects": b"table\x1esqlite_plain\x1eCREATE TABLE sp",
            b"mysql_plain_objects": b"table\x1emysql_plain\x1eCREATE TABLE mp",
            b"sqlite_plain_ddl": b"sqlite plain ddl", b"mysql_plain_ddl": b"mysql plain ddl",
            b"mysql_migrations": b"firstsecond\x1dsecond\x1d", b"digest": b"42",
        }
        schema_records = [schema(name, value) for name, value in values.items()]
        read = statement_record(b"read", b"z_statement")
        write = statement_record(b"write", b"shared")
        fixture_a = fixture_record(b"shared")
        fixture_z = fixture_record(b"z_fixture", b'a\x1e\\b')
        original = [read, write, fixture_a, fixture_z, *schema_records]
        reference = render(original, "inputs")
        text, statement_count, fixture_count = reference
        self.assertEqual((statement_count, fixture_count), (2, 2))
        entries = text.split("pub const entries = struct {", 1)[1].split("\n};", 1)[0]
        fixtures = text.split("pub const fixtures = struct {", 1)[1].split("\n};", 1)[0]
        self.assertEqual(re.findall(r'pub const @"([^"]+)"', entries), ["shared", "z_statement"])
        self.assertEqual(re.findall(r'pub const @"([^"]+)"', fixtures), ["shared", "z_fixture"])
        self.assertIn('.key = .{ .checker = "checker", .tables = &.{ .{ .name = "turn", .digest = 7 } } }', entries)
        self.assertIn('.key = .{ .checker = "checker", .tables = &.{  } }', fixtures)
        self.assertIn('pub const key = "schema-key";', text)
        self.assertIn('pub const inputs = "inputs";', text)
        self.assertIn("sqlite ddl", text.split("pub const schema = struct {", 1)[1])
        self.assertIn("mysql ddl", text.split("pub const schema = struct {", 1)[1])

        split = [schema(b"mysql_migrations_2", b""), schema(b"mysql_migrations_0", b"firstsecond"),
                 schema(b"mysql_migrations_1", b"second")]
        packed = [schema(b"mysql_migration", b"firstsecond"), schema(b"mysql_migration_starts", b"0,5,11")]
        without_migrations = [item for item in original if item != schema(b"mysql_migrations", values[b"mysql_migrations"])]
        accepted = (
            ("records in reverse order", list(reversed(original))),
            ("duplicate records of every kind", original + [read, write, fixture_a, *schema_records]),
            ("migration fragments in arbitrary order", without_migrations + split),
            ("combined and fragmented migrations agree", original + split),
            ("packed migrations", without_migrations + packed),
            ("legacy and packed migrations agree", original + packed),
        )
        for name, records in accepted:
            with self.subTest(name):
                self.assertEqual(render(records, "inputs"), reference)

        variants = original + [statement_record(b"read", b"z_statement", b"other", b"other sqlite")]
        self.assertEqual(render(variants, "inputs")[1], statement_count)
        self.assertEqual(render(variants + variants[-1:], "inputs"), render(variants, "inputs"))
        rejected = [
            ("unknown schema value", original + [schema(b"unexpected", b"value")]),
            ("conflicting statement rendering", original + [statement_record(b"read", b"z_statement", parts=b"different")]),
            ("conflicting SQLite variant", original + [statement_record(b"read", b"z_statement", sqlite=b"different")]),
            ("conflicting fixture rendering", original + [fixture_record(b"shared", b"different")]),
            ("conflicting migration fragment", without_migrations + split + [schema(b"mysql_migrations_0", b"different")]),
            ("conflicting combined and fragmented migrations", original + [schema(b"mysql_migrations_0", b"different"),
                                                                            schema(b"mysql_migrations_1", b"")]),
            ("noncanonical migration index", without_migrations + split + [schema(b"mysql_migrations_00", b"first")]),
            ("different legacy suffix", without_migrations + [split[0], split[1], schema(b"mysql_migrations_1", b"differ")]),
            ("out of order starts", without_migrations + [packed[0], schema(b"mysql_migration_starts", b"0,9,5,11")]),
            ("missing terminal start", without_migrations + [packed[0], schema(b"mysql_migration_starts", b"0,5")]),
            ("conflicting legacy and packed migrations", original + [packed[0], schema(b"mysql_migration_starts", b"0,6,11")]),
            ("unknown record kind", original + [record(b"unknown", b"inputs")]),
            ("unterminated record", original + [read[:-1]]),
        ]
        rejected.extend((f"missing schema value {name!r}", [item for item in original if item != schema(name, value)])
                        for name, value in values.items())
        rejected.extend((f"conflicting schema value {name!r}", original + [schema(name, b"different")])
                        for name in values)
        rejected.extend((f"missing migration fragment {index}", without_migrations + [item for i, item in enumerate(split) if i != index])
                        for index in range(len(split)))
        rejected.append(("missing multiple final migration fragments", without_migrations + [split[1]]))
        rejected.extend((f"different key for {kind}", original + [record_with_other_key]) for kind, record_with_other_key in (
            ("read", statement_record(b"read", b"z_statement", key=b"checker\x1eturn:8,")),
            ("write", statement_record(b"write", b"shared", key=b"other\x1eturn:7,")),
            ("fixture", fixture_record(b"shared", key=b"checker\x1eturn:7,")),
            ("schema", schema(b"digest", b"42", key=b"other")),
            ("checker of a new statement", statement_record(b"read", b"new", key=b"other\x1e")),
        ))
        for name, records in rejected:
            with self.subTest(name), self.assertRaises(ValueError):
                render(records, "inputs")

    def tree(self, table_inputs, a="one", b="two", unlisted="x"):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        (root / "build").mkdir()
        (root / "src/store").mkdir(parents=True)
        (root / "build/product.zig").write_text(PRODUCT)
        (root / "a.zig").write_text(a)
        (root / "b.zig").write_text(b)
        (root / "c.zig").write_text(unlisted)
        line = "" if table_inputs is None else f'pub const inputs = "{table_inputs}";\n'
        (root / "src/store/rsql_table.zig").write_text('const rsql = @import("rsql.zig");\n\n' + line + "pub const entries = struct {};\n")
        return root

    def test_fingerprint_names_every_input_and_policy_fails_a_stale_table(self):
        cases = (
            ("table generated from these inputs", dict(table_inputs=CURRENT), False),
            ("a file outside the list changed", dict(table_inputs=CURRENT, unlisted="y"), False),
            ("the first listed file changed", dict(table_inputs=CURRENT, a="one!"), True),
            ("the last listed file changed", dict(table_inputs=CURRENT, b="two!"), True),
            ("the empty table of a fresh tree", dict(table_inputs=""), True),
            ("a table with no inputs line", dict(table_inputs=None), True),
        )
        for name, tree, stale in cases:
            with self.subTest(name):
                error = fingerprint_error(self.tree(**tree))
                if stale:
                    self.assertIn("python3 tests/ci/rsql_table.py generate", error)
                else:
                    self.assertIsNone(error)


if __name__ == "__main__":
    unittest.main()
