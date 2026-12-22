
"""The Store's tests split by engine, and the rule that keeps them split.

`check` is the placement rule for tests.zig, engine_contract.zig and every
tests/**/*.zig file: their code names nothing `SQLITE_CODE` matches and
imports no SQLite module or SQLite test helper. SQLite mechanisms belong in
the SQLite test files under src/store/sqlite_tests/.

    python3 tests/ci/store_conformance.py check
"""

import re
import sys
from pathlib import Path

from import_architecture import production_imports

ROOT = Path(__file__).resolve().parents[2]
TESTS = "src/store/tests.zig"
ENGINE_CONTRACT = "src/store/engine_contract.zig"

SQLITE_CODE = re.compile(
    r"\bsqlite\.|\bc\.(?:sqlite3|SQLITE)|\.database\b|\bStatementCache\b|\bsqlite_heap_bytes\b|"
    r"\.passes\b|\.statements\b|\btesting_content_work\.(?:read|blob|closes)\b|\.read_blob\b|"
    r"\.open\(\s*(?:std\.testing\.)?io\s*,|\bopenWithOptions\b|\bsqlite_only\b")

TOKEN = re.compile(r'//[^\n]*|\\\\[^\n]*|"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'')


def code_only(text):
    def blank(match):
        token = match.group()
        if token.startswith("//"):
            return ""
        return '""'
    return TOKEN.sub(blank, text)


def zig_strings(path, name):
    source = (ROOT / path).read_text()
    table = source[source.index(f"const {name} = "):]
    return re.findall(r'"((?:\\.|[^"\\])*)"', table[:table.index("};")])


def rsql_words():
    source = (ROOT / "src/store/rsql.zig").read_text()
    table = source[source.index("const forbidden_words"):]
    table = table[:table.index("};")]
    return re.findall(r'\.word = "(\w+)"', table)


REFUSED_WORD = re.compile(
    r"\b(?:" + "|".join(rsql_words() + zig_strings("src/store/rsql.zig", "fixture_sqlite_words")) + r")\b|"
    r"\b(?:" + "|".join(zig_strings("src/store/rsql.zig", "fixture_sqlite_prefixes")) + r")\w*|"
    r"\bAS\s+TEXT\b", re.I)


def fixture_verdict(sql):
    sql = re.sub(r"'(?:[^']|'')*'", "''", sql)
    return bool(REFUSED_WORD.search(sql) or re.search(r'\|\||--|/\*|"|\bINSERT\s+OR\b', sql, re.I))


def conformance_sources(root=ROOT):
    directory = root / Path(TESTS).with_suffix("")
    return [(TESTS, (root / TESTS).read_text()), (ENGINE_CONTRACT, (root / ENGINE_CONTRACT).read_text())] + [
        (path.relative_to(root).as_posix(), path.read_text()) for path in sorted(directory.rglob("*.zig"))]


SQLITE_MODULE = re.compile(r'(?:\.\./)*(?:sqlite(?:_tests)?\.zig|sqlite_tests/[^"\n]+\.zig)')


def check(sources):
    destination = "the SQLite test files under src/store/sqlite_tests/"
    for name, source in sources:
        try:
            imports = production_imports(source, tests=True)
        except ValueError as error:
            return f"{name}: {error}"
        if any(SQLITE_MODULE.fullmatch(path) for path in imports):
            return f"{name} imports a SQLite module; SQLite-only tests belong in {destination}"
        for number, line in enumerate(code_only(source).split("\n"), 1):
            match = SQLITE_CODE.search(line)
            if match:
                return f"{name}:{number} names {match.group()!r}, a SQLite mechanism; move the test to {destination}"
    return None


def main(argv):
    if argv[1:2] == ["check"]:
        problem = check(conformance_sources())
        if problem:
            print(problem, file=sys.stderr)
            return 1
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
