"""Only the content owner names the `content` table (#2371).

A database team may delete any content row, so every read of one must answer `Available | Unavailable`. Readers that join
`content` themselves each had to learn that rule, one fix at a time; src/store/domain/content.zig owns it instead
(`Field.columns`, `Field.textColumns`, `Field.join`, `content_parts.publicAvailable`). Production SQL elsewhere that names
the table, or reads its bytes through `@payload`, is held to the shrink-only CONTENT_READERS ratchet below.
"""

from pathlib import Path
import re
import shutil
import tempfile
import unittest

from caller_errors import Token, production


ROOT = Path(__file__).resolve().parents[2]
SOURCES = "src"
OWNERS = {
    "src/store/domain/content.zig",
    "src/store/domain/content_parts.zig",
    "src/store/rsql.zig",
    "src/store/schema.zig",
    "src/store/migrations.zig",
    "src/store/catalog.zig",
    "src/store/engine/mysql_content.zig",
    "src/store/rsql_table.zig",
}
TEST_DIRECTORIES = ("src/store/tests/", "src/store/sqlite_tests/")
TEST_FILES = {"src/store/testing.zig", "src/store/mysql_testing.zig", "src/store/engine_contract.zig",
              "src/store/mysql_dialect_check.zig", "src/store/sqlite_tests.zig", "src/store/tests.zig"}
RULE = ("read content through src/store/domain/content.zig (Field.columns, Field.textColumns, Field.join, "
        "content_parts.publicAvailable), which answers a deleted row as unavailable")

CONTENT_READERS = {
    "src/server_read_image.zig": 4,
    "src/store/domain/action.zig": 11,
    "src/store/domain/action_read.zig": 2,
    "src/store/domain/action_value.zig": 1,
    "src/store/domain/agents_md.zig": 1,
    "src/store/domain/command.zig": 6,
    "src/store/domain/historical.zig": 5,
    "src/store/domain/history_floor.zig": 11,
    "src/store/domain/model_admission.zig": 8,
    "src/store/domain/model_settlement.zig": 2,
    "src/store/domain/public_parts.zig": 2,
    "src/store/domain/reads.zig": 14,
    "src/store/domain/report.zig": 2,
    "src/store/domain/session_list_read.zig": 1,
    "src/store/domain/session_report_read.zig": 2,
    "src/store/domain/tool_offer.zig": 4,
    "src/store/domain/tool_set.zig": 8,
}

TOKEN = re.compile(
    r'//[^\n]*|\\\\[^\n]*|@"(?:\\.|[^"\\])*"|"(?:\\.|[^"\\])*"|'
    r"'(?:\\.|[^'\\])*'|@?[A-Za-z_][A-Za-z_0-9]*|=>|\+\+|[^\s]"
)
NAMES = re.compile(r"\b(?:FROM|JOIN)\s+content\b(?!_)|@payload\(", re.IGNORECASE)


def is_test_file(name):
    return name in TEST_FILES or name.startswith(TEST_DIRECTORIES) or name.endswith(("_tests.zig", "_test.zig"))


def readings(source):
    """Counts the places production code's SQL names the content table or reads its bytes.

    String literals joined by `++`, and the lines of one multi-line string, read as one SQL text, so splitting
    "JOIN " ++ "content" across literals or lines still counts. Any other operand reads as a space.
    """
    tokens = []
    line = 1
    for match in TOKEN.finditer(source):
        text = match.group()
        if not text.startswith("//"):
            tokens.append(Token(text, line))
        line += text.count("\n")
    texts, run, joined = [], [], False
    for token in production(tokens):
        text = token.text
        if text.startswith('"'):
            run.append(text[1:-1])
        elif text.startswith("\\\\"):
            run.append(text[2:] + "\n")
        elif text == "++":
            joined = True
            continue
        elif joined and run:
            run.append(" ")
        else:
            if run:
                texts.append("".join(run))
            run = []
        joined = False
    if run:
        texts.append("".join(run))
    return sum(len(NAMES.findall(text)) for text in texts)


def violations(root=ROOT, readers=None):
    readers = CONTENT_READERS if readers is None else readers
    found = {}
    for path in sorted((root / SOURCES).rglob("*.zig")):
        name = path.relative_to(root).as_posix()
        if name in OWNERS or is_test_file(name):
            continue
        count = readings(path.read_text())
        if count:
            found[name] = count
    messages = []
    for name in sorted(set(found) | set(readers)):
        count, listed = found.get(name, 0), readers.get(name, 0)
        if count > listed:
            messages.append(f"{name} names the content table {count} times, {listed} allowed; {RULE}")
        elif count < listed:
            messages.append(f"{name} names the content table {count} times, {listed} allowed; lower its CONTENT_READERS entry")
    return messages


class ContentOwnerTest(unittest.TestCase):
    def test_content_readers_match_the_shrink_only_ratchet(self):
        self.assertEqual(violations(), [])

    def test_scan_reads_sql_in_strings_but_not_comments_tests_or_other_tables(self):
        for source in ('const s = "SELECT 1 FROM content WHERE content_id=?1";', 'const s = "x LEFT JOIN content c ON c.content_id=t.y";',
                       'const s = "SELECT @payload(c) AS bytes";', "const s =\n    \\\\SELECT byte_length FROM content\n;",
                       'const s = "x LEFT JOIN " ++ "content c ON c.content_id=t.y";',
                       "const s =\n    \\\\SELECT 1 FROM\n    \\\\ content c\n;", 'const s = "SELECT 1 FROM " ++\n    "content";'):
            self.assertEqual(readings(source), 1, source)
        for source in ('// FROM content', 'const s = "FROM content_chunk";', 'const s = "JOIN content_unavailable";',
                       'const content = x.from(content);', 'test "x" {\n    _ = "SELECT 1 FROM content";\n}\n'):
            self.assertEqual(readings(source), 0, source)

    def test_a_new_reader_fails_naming_the_file_and_the_owner(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            shutil.copytree(ROOT / SOURCES, root / SOURCES)
            turn = root / SOURCES / "store/domain/turn.zig"
            turn.write_text(turn.read_text() + '\nconst gone = "SELECT 1 FROM content WHERE content_id=?1";\n')
            self.assertEqual(violations(root), [f"src/store/domain/turn.zig names the content table 1 times, 0 allowed; {RULE}"])

    def test_a_reader_that_drops_fails_until_its_entry_is_lowered(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            shutil.copytree(ROOT / SOURCES, root / SOURCES)
            (root / SOURCES / "store/domain/action_value.zig").write_text("const std = @import(\"std\");\n")
            self.assertEqual(violations(root), ["src/store/domain/action_value.zig names the content table 0 times, 1 allowed; "
                                                "lower its CONTENT_READERS entry"])


if __name__ == "__main__":
    unittest.main()
