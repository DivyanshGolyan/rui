#!/usr/bin/env python3
import re
import sys
from pathlib import Path

from release_numbers import (ZIG_STRING, format_source, git, main_base, migration_steps, schema_version, zig_string_value)

ROOT = Path(__file__).resolve().parents[2]
SIDE_TABLE_ONLY = ("command", "tool_record", "admission")
OWNER_APPROVED = {(189, "command"): {"reply"}}
STAMP_COLUMNS = frozenset(re.findall(r'"(\w+)"', re.search(r"pub const stamp_columns = \[_\]\[\]const u8\{([^}]*)\}",
                                                           (ROOT / "src/store/catalog.zig").read_text())[1]))
ALTER = re.compile(r"ALTER TABLE (\w+) ", re.IGNORECASE)
RENAME = re.compile(r"ALTER TABLE \w+ RENAME TO ", re.IGNORECASE)
MYSQL_RENAME = re.compile(r"RENAME TABLE (\w+) TO ", re.IGNORECASE)
ADD_COLUMN = re.compile(r"\bADD\s+(?:COLUMN\b|\()", re.IGNORECASE)
ADDED_NAME = re.compile(r"\bADD\s+COLUMN\s+(\w+)", re.IGNORECASE)
CLAUSE = re.compile(r"\b(?:ADD|DROP|MODIFY|CHANGE|ALTER\s+COLUMN|RENAME)\b", re.IGNORECASE)
CREATE = re.compile(r"CREATE TABLE (\w+)\s*\(", re.IGNORECASE)
INSERT = re.compile(r"INSERT INTO (\w+)\s*\(([^)]*)\)\s*SELECT", re.IGNORECASE)
COLUMN_LINE = re.compile(r"^\s*(\w+)\s+\w+", re.MULTILINE)
NOT_COLUMNS = {"check", "foreign", "primary", "unique", "constraint", "key", "index"}
# MySQL 8.4.13: a CHECK refuses ALGORITHM=INSTANT (error 1845) and so does a foreign key (error 1846);
# a key or index is never instant, and MODIFY changes a column's definition, so each forces a table copy.
COPY_FORCING = re.compile(r"\bADD\s+(?:CHECK|FOREIGN KEY|UNIQUE|INDEX|KEY|CONSTRAINT)\b|\bCHECK\s*\(|\bREFERENCES\b"
                          r"|\bMODIFY\b|\bCHANGE\b", re.IGNORECASE)


def statements(step, dialect):
    marker = f".{dialect}=&.{{"
    if marker not in step:
        return []
    body = step[step.index(marker) + len(marker):]
    if dialect == "sqlite" and ".mysql=&.{" in body:
        body = body[:body.index(".mysql=&.{")]
    return [prepared(zig_string_value(literal)) for literal in ZIG_STRING.findall(body)]


def prepared(sql):
    text = "\n".join(re.findall(r"'((?:[^']|'')*)'", sql)) if sql.startswith("SET @") else ""
    return text[text.index("ALTER TABLE "):] if "ALTER TABLE " in text else sql


def added_to(sql):
    match = ALTER.match(sql)
    return match[1] if match and ADD_COLUMN.search(sql) else None


def adds_only(sql, allowed):
    clauses = CLAUSE.findall(sql)
    names = ADDED_NAME.findall(sql)
    return len(names) == len(clauses) and all(name.lower() in allowed for name in names)


def created_columns(sql):
    match = CREATE.match(sql)
    if match is None:
        return None
    body = sql[match.end():]
    names = [name for name in COLUMN_LINE.findall(body) if name.lower() not in NOT_COLUMNS]
    return match[1], names


def new_steps(base, head):
    return {start: text for start, text in head.items() if base.get(start) != text}


def side_table_violations(steps, base=None):
    found = []
    for start, step in sorted(steps.items()):
        old = {dialect: set(statements((base or {}).get(start, ""), dialect)) for dialect in ("sqlite", "mysql")}
        for dialect in ("sqlite", "mysql"):
            texts = [sql for sql in statements(step, dialect) if sql not in old[dialect]]
            for sql in texts:
                table = added_to(sql)
                if table in SIDE_TABLE_ONLY and not adds_only(sql, STAMP_COLUMNS | OWNER_APPROVED.get((start, table), set())):
                    found.append((start, dialect, table))
                rename = MYSQL_RENAME.match(sql)
                if dialect == "mysql" and rename and rename[1] in SIDE_TABLE_ONLY:
                    found.append((start, dialect, rename[1]))
                created = created_columns(sql)
                if dialect == "sqlite" and created and created[0] in SIDE_TABLE_ONLY:
                    listed = next((set(name.strip().lower() for name in m[2].split(",")) for later in texts
                                   if (m := INSERT.match(later)) and m[1] == created[0]), set())
                    if any(name.lower() not in listed | OWNER_APPROVED.get((start, created[0]), set()) for name in created[1]):
                        found.append((start, dialect, created[0]))
    return found


def side_table_message(start, dialect, table):
    return (f"the {dialect} step from {start} gives {table} a column, and it is one of the tables a format rebuilds most "
            f"often ({', '.join(SIDE_TABLE_ONLY)}). Fix: name the row that owns the fact and put the column there, or "
            "give a one-to-many fact its own table (CREATE TABLE) keyed by the row it describes; a column on this table "
            "is the Store owner's call (docs/contracts/store.md, Schema-change rules)")


def copy_forcing(step):
    texts = statements(step, "mysql")
    added = {table for sql in texts if (table := added_to(sql))}
    return sum(1 for table in added
               if any((m := ALTER.match(sql)) and m[1] == table and COPY_FORCING.search(sql) for sql in texts))


def rebuilds(step):
    return sum(1 for sql in statements(step, "sqlite") if RENAME.match(sql))


def scoreboard(releases):
    rows = []
    for (_, before), (tag, after) in zip(releases, releases[1:]):
        low, high = schema_version(before), schema_version(after)
        steps = {start: text for start, text in migration_steps(after).items() if low <= start < high}
        rows.append({"release": tag, "formats": high - low, "steps": len(steps),
                     "sqlite_rebuilds": sum(rebuilds(text) for text in steps.values()),
                     "mysql_statements": sum(len(statements(text, "mysql")) for text in steps.values()),
                     "mysql_copies": sum(copy_forcing(text) for text in steps.values())})
    return rows


def render(rows):
    header = ("release", "formats", "steps", "sqlite rebuilds", "mysql statements", "mysql copies")
    lines = [header] + [(r["release"], r["formats"], r["steps"], r["sqlite_rebuilds"], r["mysql_statements"],
                         r["mysql_copies"]) for r in rows]
    widths = [max(len(str(line[i])) for line in lines) for i in range(len(header))]
    return "\n".join("  ".join(str(cell).rjust(widths[i]) for i, cell in enumerate(line)) for line in lines)


def release_sources(root):
    tags = [tag for tag in git(root, "tag", "--list", "v0.*", "--sort=v:refname").split()
            if re.fullmatch(r"v0\.\d+\.\d+", tag)]
    ordered = sorted(tags, key=lambda t: tuple(map(int, t[1:].split("."))))
    return [(tag, format_source(root, tag)) for tag in ordered] + [("unreleased", format_source(root))]


def check(root):
    base = main_base(root)
    if base is None:
        return []
    head = migration_steps(format_source(root))
    reference = migration_steps(format_source(root, base))
    return [side_table_message(*found) for found in side_table_violations(new_steps(reference, head), reference)]


def main(argv):
    if argv[1:] == ["scoreboard"]:
        print(render(scoreboard(release_sources(ROOT))))
        return 0
    if argv[1:] == ["check"]:
        failures = check(ROOT)
        print("\n".join(failures))
        return 1 if failures else 0
    print("usage: schema_rules.py check | scoreboard", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
