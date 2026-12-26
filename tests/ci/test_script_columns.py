from pathlib import Path
import tempfile
import unittest

from script_columns import check

ROOT = Path(__file__).resolve().parents[2]
CATALOG = """const stamp_columns = [_][]const u8{ "created_at" };
const written_tables = .{
        .{
            .name = "gadget",
            .columns = &.{ .{ .name = "size" }, .{ .name = "back" } },
        },
        .{
            .name = "widget",
            .columns = &.{ .{ .name = "colour" } },
        },
};
"""
STEPS = r"""pub const baseline: u32 = 7;
pub const steps = [_]Step{
    .{.sqlite=&.{"ALTER TABLE gadget DROP COLUMN colour","ALTER TABLE gadget DROP COLUMN back","DROP TABLE doohickey",
        "DROP TABLE temp.guard","ALTER TABLE widget RENAME TO widget_old","DROP TABLE widget_old"},
    .mysql=&.{"SET @d=CONCAT('ALTER TABLE gadget DROP COLUMN weight',x)"},},
};
"""


class ScriptColumnsTest(unittest.TestCase):
    def test_only_sql_that_reads_what_a_step_dropped_is_found(self):
        cases = (
            ("direct.py", 'q = "SELECT colour FROM gadget"', ["gadget.colour"]),
            ("mysql.py", 'q = "UPDATE gadget SET weight=1"', ["gadget.weight"]),
            ("prefix.py", 'q = (f"SELECT g.colour "\n     f"FROM {prefix}gadget g")', ["gadget.colour"]),
            ("heredoc.sh", "python3 - <<'E'\nrows(\"SELECT colour \"\n     \"FROM gadget\")\nE\n", ["gadget.colour"]),
            ("lower.py", 'q = "select Colour from gadget"', ["gadget.colour"]),
            ("plain.sh", 'sqlite3 "$db" <<SQL\nSELECT size FROM gadget;\nSELECT colour FROM gadget;\nSQL\n', ["gadget.colour"]),
            ("quoted.sh", "sqlite3 db <<'SQL'\nDELETE FROM doohickey;\nSQL\n", ["doohickey"]),
            ("single.sh", "sqlite3 db 'SELECT colour FROM gadget'\n", ["gadget.colour"]),
            ("double.sh", 'sqlite3 "$db" "SELECT colour FROM gadget"\n', ["gadget.colour"]),
            ("literal.py", """q = "SELECT 'colour',size AS colour FROM gadget\"""", []),
            ("alias.py", 'q = "SELECT colour.size FROM widget_old JOIN gadget colour ON 1"', []),
            ("temporary.py", 'q = "SELECT * FROM temp.current_rows"', []),
            ("docstring.py", '"""select the colour from the gadget"""', []),
            ("elsewhere.py", 'q = "SELECT w.colour FROM gadget g JOIN widget w"', []),
            ("readded.py", 'q = "SELECT back FROM gadget"', []),
            ("table.py", 'q = f"DELETE FROM {db}.doohickey"', ["doohickey"]),
            ("rebuilt.py", 'q = "SELECT * FROM widget_old"', []),
            ("prose.py", 'q = "the gadget colour and the doohickey"', []),
        )
        for name, source, expected in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                for path, text in (("src/store/catalog.zig", CATALOG), ("src/store/migrations.zig", STEPS),
                                   (f"tests/{name}", source)):
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_text(text)
                self.assertEqual([line.split("SQL reads ")[1].split(",")[0] for line in check(root)], expected)

    def test_the_repository_is_clean(self):
        self.assertEqual(check(ROOT), [])


if __name__ == "__main__":
    unittest.main()
