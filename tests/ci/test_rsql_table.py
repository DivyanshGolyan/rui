import re
import unittest

from rsql_table import keys_hold, render, slot, table_error, unsound_keys



class RsqlTableTest(unittest.TestCase):
    def test_every_comptime_slot_kind_keeps_its_kind_in_the_table(self):
        self.assertEqual(slot("n"), ".now")
        self.assertEqual(slot("a3"), ".{ .argument = 3 }")
        self.assertEqual(slot("s2"), ".{ .served = 2 }")
        self.assertEqual(slot("m2"), ".{ .admits = 2 }")
        self.assertEqual(slot("p"), ".catalog_providers")
        with self.assertRaises(ValueError):
            slot("z1")
        self.assertEqual(slot("x1"), ".{ .exact = 1 }")

    def test_the_tables_keys_hold_only_for_the_builds_checker_and_schema(self):
        def table(checker="c0de1f", fixture_checker="c0de1f", schema='    pub const key = "5c";\n'):
            return ('pub const entries = struct {\n'
                    f'    pub const @"select \\x22": rsql.TableEntry = .{{ .key = .{{ .checker = "{checker}", .tables = &.{{}} }} }};\n'
                    '};\n\npub const fixtures = struct {\n'
                    f'    pub const @"fixture": rsql.FixtureEntry = .{{ .key = .{{ .checker = "{fixture_checker}", .tables = &.{{}} }} }};\n'
                    f'}};\n\npub const schema = struct {{\n{schema}}};\n')

        cases = (
            ("same keys", table(), True),
            ("an entry's checker differs", table(checker="beef1f"), False),
            ("a fixture's checker differs", table(fixture_checker="beef1f"), False),
            ("checker without a value digest", table(checker="c0de"), False),
            ("schema differs", table(schema='    pub const key = "6c";\n'), False),
            ("schema key missing", table(schema=""), False),
            ("an entry's key missing", table().replace('.key = .{ .checker = "c0de1f", ', "", 1), False),
            ("no entries", 'pub const schema = struct {\n    pub const key = "5c";\n};\n', False),
        )
        for name, text, expected in cases:
            with self.subTest(name):
                self.assertEqual(keys_hold(text, "c0de", "5c"), expected)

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
            return record(kind, text, signature, sqlite, parts, b"a0,n,", b"0", b"select_one", b"", b"1", key)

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
        reference = render(original)
        text, statement_count, fixture_count = reference
        self.assertEqual((statement_count, fixture_count), (2, 2))
        entries = text.split("pub const entries = struct {", 1)[1].split("\n};", 1)[0]
        fixtures = text.split("pub const fixtures = struct {", 1)[1].split("\n};", 1)[0]
        self.assertEqual(re.findall(r'pub const @"([^"]+)"', entries), ["shared", "z_statement"])
        self.assertEqual(re.findall(r'pub const @"([^"]+)"', fixtures), ["shared", "z_fixture"])
        self.assertIn('.key = .{ .checker = "checker", .tables = &.{ .{ .name = "turn", .digest = 7 } } }', entries)
        self.assertIn('.key = .{ .checker = "checker", .tables = &.{  } }', fixtures)
        self.assertIn('pub const key = "schema-key";', text)
        self.assertNotIn("pub const inputs", text)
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
                self.assertEqual(render(records), reference)

        variants = original + [statement_record(b"read", b"z_statement", b"other", b"other sqlite")]
        self.assertEqual(render(variants)[1], statement_count)
        self.assertEqual(render(variants + variants[-1:]), render(variants))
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
                render(records)

    def test_a_key_that_holds_over_a_changed_rendering_is_unsound_and_a_changed_key_is_stale(self):
        def line(name, sqlite, key, kind="TableEntry"):
            return f'    pub const @"{name}": rsql.{kind} = .{{ .sqlite = "{sqlite}", .key = .{{ .checker = "{key}", .tables = &.{{}} }} }};\n'

        def table(entries, fixtures="", schema_key="s", ddl="a"):
            return ('const rsql = @import("rsql.zig");\n\npub const entries = struct {\n' + entries + '};\n\n'
                    'pub const fixtures = struct {\n' + fixtures + '};\n\npub const schema = struct {\n'
                    f'    pub const key = "{schema_key}";\n    pub const sqlite_ddl = "{ddl}";\n}};\n')

        base = table(line("s1", "one", "k") + line("s2", "two", "k"), line("f1", "x", "k", "FixtureEntry"))
        cases = (
            ("identical", base, []),
            ("stale: key and rendering both changed", table(line("s1", "uno", "k2") + line("s2", "two", "k"), line("f1", "x", "k", "FixtureEntry")), []),
            ("stale: only the key changed", table(line("s1", "one", "k2") + line("s2", "two", "k"), line("f1", "x", "k", "FixtureEntry")), []),
            ("new entry", table(line("s1", "one", "k") + line("s2", "two", "k") + line("s3", "three", "k"), line("f1", "x", "k", "FixtureEntry")), []),
            ("unsound statement", table(line("s1", "uno", "k") + line("s2", "two", "k"), line("f1", "x", "k", "FixtureEntry")), ["entries \"s1\""]),
            ("unsound fixture", table(line("s1", "one", "k") + line("s2", "two", "k"), line("f1", "y", "k", "FixtureEntry")), ["fixtures \"f1\""]),
            ("unsound schema", table(line("s1", "one", "k") + line("s2", "two", "k"), line("f1", "x", "k", "FixtureEntry"), ddl="b"), ["schema "]),
            ("stale schema", table(line("s1", "one", "k") + line("s2", "two", "k"), line("f1", "x", "k", "FixtureEntry"), schema_key="t", ddl="b"), []),
        )
        for name, rendered, expected in cases:
            with self.subTest(name):
                self.assertEqual(unsound_keys(base, rendered), expected)

if __name__ == "__main__":
    unittest.main()
