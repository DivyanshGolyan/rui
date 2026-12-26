#!/usr/bin/env python3
import ast
import re
import sys
from pathlib import Path

from release_numbers import (ZIG_STRING, format_source, migration_steps, zig_string_value)

ROOT = Path(__file__).resolve().parents[2]
TABLE = re.compile(r'^ {12}\.name = "(\w+)",', re.MULTILINE)
NAME = re.compile(r'\.name = "(\w+)"')
SHARED = re.compile(r"^const (\w+_columns?)\b(.*?)(?=^(?:pub )?const |\Z)", re.MULTILINE | re.DOTALL)
ALTER = re.compile(r"ALTER TABLE (\w+) ((?:(?!ALTER TABLE).)*)", re.DOTALL)
SQL = re.compile(r"\bSELECT\b.*\bFROM\b|\bUPDATE\b.*\bSET\b|\bINSERT INTO\b|\bDELETE FROM\b", re.DOTALL | re.IGNORECASE)
NOT_READ = re.compile(r"'(?:[^']|'')*'|\bAS\s+\w+", re.IGNORECASE)
ALIAS = re.compile(r"\b(?:from|join)\s+\S+\s+(?=(?:as\s+)?(\w+))")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)(\w+)\1[^\n]*\n(.*?)^\s*\2$", re.DOTALL | re.MULTILINE)
SHELL = re.compile(r'""".*?"""|"(?:[^"\\]|\\.)*"(?:[ \t]*\n\s*"(?:[^"\\]|\\.)*")*|\'[^\']*\'', re.DOTALL)


def current_tables(catalog):
    shared = {name: NAME.findall(body) for name, body in SHARED.findall(catalog)}
    stamps = re.findall(r'"(\w+)"', re.search(r"const stamp_columns = [^{]*\{([^}]*)\}", catalog)[1])
    marks = [column + "_mark" for column in re.findall(r'\.column = "(\w+)"', catalog)]
    parts = TABLE.split(catalog.split("pub const indexes")[0])
    tables = {}
    for table, body in zip(parts[1::2], parts[2::2]):
        columns = set(NAME.findall(body) + stamps)
        for name in re.findall(r"\b\w+_columns?\b", body):
            columns.update(shared.get(name, ()))
        tables[table] = columns | set(marks if table == "store_lane" else ())
    return tables


def dropped(steps, tables):
    columns, gone, renamed = {}, {}, set()
    for number, step in sorted(steps.items()):
        for sql in map(zig_string_value, ZIG_STRING.findall(step)):
            renamed.update(re.findall(r"\bRENAME (?:TO|TABLE \w+ TO) (\w+)", sql))
            for table, clauses in ALTER.findall(sql):
                for column in re.findall(r"\bDROP COLUMN (\w+)", clauses):
                    if column not in tables.get(table, ()):
                        columns[table, column] = number
            for names in re.findall(r"\bDROP TABLE (?:IF EXISTS )?(?!temp\.)(\w+(?:\s*,\s*\w+)*)", sql):
                gone.update((name, number) for name in re.findall(r"\w+", names) if name not in tables)
    return columns, {table: number for table, number in gone.items() if table not in renamed}


def python_strings(source):
    pending = [ast.parse(source)]
    while pending:
        node = pending.pop()
        if isinstance(node, ast.JoinedStr):
            yield node.lineno, "".join(part.value if isinstance(part, ast.Constant) else "?" for part in node.values)
        elif isinstance(node, ast.Constant) and isinstance(node.value, str):
            yield node.lineno, node.value
        elif not (isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant)):
            pending.extend(ast.iter_child_nodes(node))


def shell_strings(source):
    code = re.sub(r"^\s*#.*", "", source, flags=re.MULTILINE)
    for match in HEREDOC.finditer(code):
        yield from ((code.count("\n", 0, match.start(3)) + 1, sql) for sql in match[3].split(";"))
    for match in SHELL.finditer(code):
        yield code.count("\n", 0, match.start()) + 1, re.sub(r'"\s*"', "", match[0]).strip("\"'")


def reads(sql, tables, columns, gone):
    if not SQL.search(sql):
        return
    sql = NOT_READ.sub(" ", sql).lower()
    words = set(re.findall(r"\w+", sql)) - set(ALIAS.findall(sql))
    for (table, column), number in columns.items():
        if {table, column} <= words and not any(column in tables.get(word, ()) for word in words - {table}):
            yield column, f"{table}.{column}", number
    for table, number in gone.items():
        if re.search(rf"\b(?:from|join|into|update)\s+(?:[\w?`]*\.)?[?`]*{table}\b", sql):
            yield table, table, number


def check(root):
    tables = current_tables((root / "src/store/catalog.zig").read_text())
    columns, gone = dropped(migration_steps(format_source(root)), tables)
    found = set()
    for path in [*root.glob("tests/**/*.py"), *root.glob("tests/**/*.sh")]:
        if path.match("tests/ci/test_*.py"):
            continue
        source = path.read_text()
        lines = source.split("\n")
        for start, sql in (python_strings if path.suffix == ".py" else shell_strings)(source):
            for word, name, number in reads(sql, tables, columns, gone):
                line = next((at for at in range(start, len(lines) + 1)
                             if re.search(rf"\b{word}\b", lines[at - 1], re.IGNORECASE)), start)
                found.add((path.relative_to(root).as_posix(), line, name, number))
    return [f"{path}:{line}: SQL reads {name}, which format step {number} dropped. "
            "Read what replaced it, or drop the statement." for path, line, name, number in sorted(found)]


def main():
    failures = check(ROOT)
    print("\n".join(failures), end="\n" if failures else "")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
