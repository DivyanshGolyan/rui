"""Generate or check the Store statement table, src/store/rsql_table.zig.

    python3 tests/ci/rsql_table.py generate   rewrite the table from a collect build
    python3 tests/ci/rsql_table.py check      compare statements exactly and matching fixtures with a collect build:
                                              exit 3 when the table is stale, 2 when an entry whose key still
                                              holds renders differently (the key misses an input); 1 is a crash
    python3 tests/ci/rsql_table.py keys       compare only the table's keys with the build's, compiling no product
                                              code: exit 3 when either differs; 1 is a crash
    (each takes --zig PATH, the compiler to build with; default zig on PATH)

A collect build (-Drsql-collect=true) compiles the product and the unit roots on rsql's comptime path, and every
statement, Store test fixture text and schema value exports what that path produced. This script reads the records back from the binaries
and writes them as the table rsql.Read and rsql.Write look statements up in. Linux only: it reads ELF symbols.
Per-binary record digests are diagnostic observations, not acceptance or provenance receipts. Compare them only after
binding a successful run/attempt, source and changes, compiler and dependencies, target, flags and per-binary backend.
A PATH candidate may not execute; a wrapper's digest names the wrapper, not its delegate.
"""
import hashlib
import os
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from select_tests import STATEMENT_TABLE_TARGETS

SHT_SYMTAB = 2
SHT_NOBITS = 8
SHT_DYNSYM = 11

ROOT = Path(__file__).resolve().parents[2]
TABLE = ROOT / "src/store/rsql_table.zig"
TARGETS = ",".join(STATEMENT_TABLE_TARGETS)
PREFIX = b"rsqlstmt_"
REGENERATE = "python3 tests/ci/rsql_table.py generate"


def elf_records(data):
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return []
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
    found = []
    for _, kind, _, _, offset, size, link, _, _, entsize in sections:
        if kind not in (SHT_SYMTAB, SHT_DYNSYM):
            continue
        strings = sections[link]
        for at in range(offset, offset + size, entsize):
            name_at, _, _, index, value, length = struct.unpack_from("<IBBHQQ", data, at)
            name_start = strings[4] + name_at
            if not data.startswith(PREFIX, name_start) or index == 0 or index >= len(sections):
                continue
            _, home_kind, _, address, home_offset, _, _, _, _, _ = sections[index]
            if home_kind == SHT_NOBITS:
                continue
            start = home_offset + value - address
            found.append(data[start:start + length])
    return found


def literal(raw):
    return '"' + "".join(chr(c) if 0x20 <= c < 0x7F and c not in (0x22, 0x5C) else "\\x%02x" % c for c in raw) + '"'


def slot(text):
    if text == "n":
        return ".now"
    if text == "p":
        return ".catalog_providers"
    kind = {"a": "argument", "x": "exact", "s": "served", "m": "admits"}.get(text[0])
    if kind is None:
        raise ValueError(f"unknown rsql slot {text!r}")
    return ".{ .%s = %d }" % (kind, int(text[1:]))


def mysql_template(parts, slots):
    return ".{ .parts = &.{ %s }, .slots = &.{ %s } }" % (
        ", ".join(literal(p) for p in parts.split(b"\x1e")), ", ".join(slot(s) for s in slots.decode().split(",") if s))


def bound_literal(text):
    if not text:
        return "&.{}"
    parts = []
    for item in text.decode().split(","):
        arg, table, column = item.split(":")
        parts.append(f'.{{ .arg = {arg}, .table = "{table}", .column = "{column}" }}')
    return "&.{ " + ", ".join(parts) + " }"


def key_literal(key):
    checker, tables = key.split(b"\x1e")
    items = []
    for item in tables.decode().split(","):
        if item:
            name, digest = item.split(":")
            items.append(f'.{{ .name = "{name}", .digest = {int(digest)} }}')
    return checker, f".{{ .checker = {literal(checker)}, .tables = &.{{ {', '.join(items)} }} }}"


def statement(record, statements):
    _, sql, signature, sqlite, parts, slots, uses_now, shape, bound, simple, key = record
    entry = statements.setdefault(sql, dict(parts=parts, slots=slots, uses_now=uses_now, shape=shape, bound=bound, simple=simple, key=key, variants={}))
    if (entry["parts"], entry["slots"], entry["uses_now"], entry["shape"], entry["bound"], entry["simple"], entry["key"]) != (parts, slots, uses_now, shape, bound, simple, key):
        raise ValueError(f"one statement text rendered two ways: {sql[:120]!r}")
    if entry["variants"].setdefault(signature, sqlite) != sqlite:
        raise ValueError(f"one statement and signature rendered two SQLite texts: {sql[:120]!r}")
    return b"checker", key_literal(key)[0]


def fixture(record, fixtures):
    _, text, parts, slots, key = record
    if fixtures.setdefault(text, (parts, slots, key)) != (parts, slots, key):
        raise ValueError(f"one fixture text rendered two ways: {text[:120]!r}")
    return b"checker", key_literal(key)[0]


def schema_value(record, schema):
    _, name, payload, key = record
    name = name.decode()
    if schema.setdefault(name, payload) != payload:
        raise ValueError(f"the schema value {name} rendered two ways")
    return b"schema", key


HANDLERS = {
    b"read": ("statements", statement), b"write": ("statements", statement),
    b"fixture": ("fixtures", fixture), b"schema": ("schema", schema_value),
}


def block(name, lines):
    return [f"pub const {name} = struct {{"] + lines + ["};"] if lines else [f"pub const {name} = struct {{}};"]


def render(records):
    found = {name: {} for name, _ in HANDLERS.values()}
    keys = {b"checker": set(), b"schema": set()}
    for raw in records:
        if not raw.endswith(b"\x1c"):
            raise ValueError(f"unterminated record {raw[:80]!r}")
        record = raw[:-1].split(b"\x1f")
        if record[0] not in HANDLERS:
            raise ValueError(f"record of unknown kind {record[0][:40]!r}")
        name, handler = HANDLERS[record[0]]
        kind, key = handler(record, found[name])
        keys[kind].add(key)
    for kind, seen in keys.items():
        if len(seen) > 1:
            raise ValueError(f"the binaries were built from different {kind.decode()} keys: {sorted(seen)}")
    schema_key = keys[b"schema"].pop() if keys[b"schema"] else b""
    statements, fixtures = found["statements"], found["fixtures"]
    entries = []
    for sql in sorted(statements):
        entry = statements[sql]
        variants = ", ".join(".{ .signature = %s, .sqlite = %s }" % (literal(s), literal(t)) for s, t in sorted(entry["variants"].items()))
        shape = entry["shape"].decode()
        entries.append(
            f"    pub const @{literal(sql)}: rsql.TableEntry = .{{ .variants = &.{{ {variants} }}, "
            f".mysql = {mysql_template(entry['parts'], entry['slots'])}, "
            f".facts = .{{ .uses_now = {'true' if entry['uses_now'] == b'1' else 'false'}, .shape = .{shape}, "
            f".single_row = {'true' if shape == 'select_one' else 'false'}, .bound = {bound_literal(entry['bound'])}, "
            f".simple = {'true' if entry['simple'] == b'1' else 'false'} }}, "
            f".key = {key_literal(entry['key'])[1]} }};")
    fixture_lines = [f"    pub const @{literal(text)}: rsql.FixtureEntry = .{{ .template = {mysql_template(*fixtures[text][:2])}, "
                     f".key = {key_literal(fixtures[text][2])[1]} }};" for text in sorted(fixtures)]
    lines = [
        "//! Generated by tests/ci/rsql_table.py from a collect build; do not edit. Only statement-table.yml",
        "//! regenerates it, after a merge to main. Each line holds one statement or fixture text: rsql.zig serves it",
        "//! only while its signature and key match, so a stale line costs compile time, never a different render.",
        'const rsql = @import("rsql.zig");',
        "",
    ] + block("entries", entries) + [""] + block("fixtures", fixture_lines)
    schema = found["schema"]
    normalize_migrations(schema)
    lines += schema_lines(schema, schema_key)
    return "\n".join(lines) + "\n", len(statements), len(fixtures)


def normalize_migrations(schema):
    prefix = "mysql_migrations_"
    migrations = {}
    for name in list(schema):
        if not name.startswith(prefix):
            continue
        suffix = name.removeprefix(prefix)
        if not suffix.isascii() or not suffix.isdigit() or str(int(suffix)) != suffix:
            raise ValueError(f"invalid MySQL migration text index {suffix!r}")
        migrations[int(suffix)] = schema.pop(name)
    if migrations:
        if set(migrations) != set(range(len(migrations))):
            raise ValueError("the collect build omitted a MySQL migration text")
        joined = b"\x1d".join(migrations[index] for index in range(len(migrations)))
        if schema.setdefault("mysql_migrations", joined) != joined:
            raise ValueError("MySQL migration texts rendered two ways")
    if "mysql_migrations" not in schema:
        return
    texts = schema.pop("mysql_migrations").split(b"\x1d")
    script = texts[0]
    if texts[-1] != b"" or any(not text or not script.endswith(text) for text in texts[:-1]):
        raise ValueError("the collect build exported a MySQL migration that is not a suffix")
    starts = b",".join(str(len(script) - len(text)).encode() for text in texts)
    if (schema.setdefault("mysql_migration", script) != script
            or schema.setdefault("mysql_migration_starts", starts) != starts):
        raise ValueError("MySQL migrations rendered two ways")


def table_error(checked_in: str, rendered: str) -> tuple[str | None, int, int]:
    error = f"src/store/rsql_table.zig differs from what the comptime path renders; run `{REGENERATE}` and commit it"
    block_pattern = re.compile(r"^pub const fixtures = struct (?:\{\};|\{\n(?:    .*\n)*\};)$", re.M)
    line_pattern = re.compile(r'^    pub const @("(?:[^"\\]|\\.)*"): rsql\.FixtureEntry = .*;$')

    def split(text):
        matches = list(block_pattern.finditer(text))
        if len(matches) != 1:
            return None
        match = matches[0]
        lines = match.group().splitlines()[1:-1]
        fixtures = {}
        for line in lines:
            declaration = line_pattern.fullmatch(line)
            if declaration is None or declaration[1] in fixtures:
                return None
            fixtures[declaration[1]] = line
        return text[:match.start()] + text[match.end():], fixtures

    checked = split(checked_in)
    fresh = split(rendered)
    if checked is None or fresh is None:
        return error, 0, 0
    checked_rest, checked_fixtures = checked
    fresh_rest, fresh_fixtures = fresh
    missing = len(fresh_fixtures.keys() - checked_fixtures.keys())
    unused = len(checked_fixtures.keys() - fresh_fixtures.keys())
    if checked_rest != fresh_rest or any(checked_fixtures[name] != fresh_fixtures[name]
                                         for name in checked_fixtures.keys() & fresh_fixtures.keys()):
        return error, missing, unused
    return None, missing, unused



SCHEMA_VALUES = (
    "sqlite_objects", "mysql_objects", "sqlite_ddl", "mysql_ddl",
    "sqlite_plain_objects", "mysql_plain_objects", "sqlite_plain_ddl", "mysql_plain_ddl",
    "mysql_migration", "mysql_migration_starts", "digest",
)


def unsound_keys(checked_in: str, rendered: str) -> list[str]:
    entry = re.compile(r'^    pub const @("(?:[^"\\]|\\.)*"): rsql\.(?:TableEntry|FixtureEntry) = (.*)$', re.M)
    key = re.compile(r'\.key = (\.\{ \.checker = .*\})')

    def entries(text):
        found = {}
        for match in entry.finditer(text):
            block = text[:match.start()].rsplit("\npub const ", 1)[-1].split(" ", 1)[0]
            found[(block, match[1])] = match[2]
        schema = re.search(r"^pub const schema = struct \{\n(.*?)^\};$", text, re.M | re.S)
        if schema:
            found[("schema", "")] = schema[1]
        return found

    def key_of(name, value):
        if name == ("schema", ""):
            found = re.search(r'pub const key = ("[^"]*");', value)
        else:
            found = key.search(value)
        return found[1] if found else None

    old, new = entries(checked_in), entries(rendered)
    return sorted(f"{block} {name}" for (block, name) in old.keys() & new.keys()
                  if old[(block, name)] != new[(block, name)] and key_of((block, name), old[(block, name)]) is not None
                  and key_of((block, name), old[(block, name)]) == key_of((block, name), new[(block, name)]))


def keys_hold(table: str, checker: str, schema: str) -> bool:
    schema_block = re.search(r"^pub const schema = struct \{\n(.*?)^\};$", table, re.M | re.S)
    if not schema_block or re.findall(r'^    pub const key = "([^"]*)";$', schema_block[1], re.M) != [schema]:
        return False
    entries = re.findall(r'^    pub const @"(?:[^"\\]|\\.)*": rsql\.(?:TableEntry|FixtureEntry) = (.*)$', table, re.M)
    checker_then_value_digest = re.compile(r'\.key = \.\{ \.checker = "%s[0-9a-f]{1,16}",' % re.escape(checker))
    return bool(entries) and all(checker_then_value_digest.search(entry) for entry in entries)


def build_keys(zig, root=ROOT):
    printed = subprocess.run([zig, "build", "rsql-keys"], cwd=root, stdout=subprocess.PIPE, text=True, check=True).stdout
    keys = dict(line.split(" ", 1) for line in printed.splitlines())
    return keys["checker"], keys["schema"]


def schema_lines(schema, key):
    if set(schema) != set(SCHEMA_VALUES):
        raise ValueError(f"the collect build exported schema values {sorted(schema)}, not {sorted(SCHEMA_VALUES)}")

    def objects(payload):
        items = []
        for item in payload.split(b"\x1d") if payload else []:
            kind, name, sql = item.split(b"\x1e")
            items.append(".{ .kind = .%s, .name = %s, .sql = %s }" % (kind.decode(), literal(name), literal(sql)))
        return "&.{ " + ", ".join(items) + " }"

    script = schema["mysql_migration"]
    raw_starts = schema["mysql_migration_starts"]
    if not re.fullmatch(rb"(?:0|[1-9][0-9]*)(?:,(?:0|[1-9][0-9]*))*", raw_starts):
        raise ValueError("the collect build exported invalid MySQL migration starts")
    starts = [int(offset) for offset in raw_starts.split(b",")]
    if starts[0] != 0 or starts[-1] != len(script) or starts != sorted(starts):
        raise ValueError("the MySQL migration starts do not partition the script")
    return [
        "",
        "pub const schema = struct {",
        '    const Object = @import("schema.zig").Object;',
        f"    pub const key = {literal(key)};",
        f"    pub const sqlite_objects: []const Object = {objects(schema['sqlite_objects'])};",
        f"    pub const mysql_objects: []const Object = {objects(schema['mysql_objects'])};",
        f"    pub const sqlite_ddl = {literal(schema['sqlite_ddl'])};",
        f"    pub const mysql_ddl = {literal(schema['mysql_ddl'])};",
        f"    pub const sqlite_plain_objects: []const Object = {objects(schema['sqlite_plain_objects'])};",
        f"    pub const mysql_plain_objects: []const Object = {objects(schema['mysql_plain_objects'])};",
        f"    pub const sqlite_plain_ddl = {literal(schema['sqlite_plain_ddl'])};",
        f"    pub const mysql_plain_ddl = {literal(schema['mysql_plain_ddl'])};",
        f"    pub const mysql_migration = {literal(script)};",
        f"    pub const mysql_migration_starts = [_]usize{{ {', '.join(map(str, starts))} }};",
        f"    pub const digest: u64 = {int(schema['digest'])};",
        "};",
    ]


def record_set_digest(records):
    digest = hashlib.sha256()
    for record in sorted(set(records)):
        digest.update(len(record).to_bytes(8, "big"))
        digest.update(record)
    return digest.hexdigest()


def tool_digest(zig, root=ROOT):
    if os.path.dirname(zig):
        executable = zig if os.path.isabs(zig) else str(root / zig)
    else:
        executable = zig
    search_path = os.pathsep.join(path if os.path.isabs(path) else str(root / path)
                                  for path in os.get_exec_path())
    executable_path = shutil.which(executable, path=search_path)
    if executable_path is None:
        return None
    try:
        with open(executable_path, "rb") as executable:
            return hashlib.file_digest(executable, "sha256").hexdigest()
    except OSError:
        return None


def collect(zig, root=ROOT, targets=TARGETS):
    with tempfile.TemporaryDirectory(prefix="rsql-table-") as prefix:
        command = [zig, "build", "ci-build", "-Dpr-ci=true", "-Drsql-collect=true", f"-Dci-targets={targets}",
                   "-Dci-part=all", "--prefix", prefix, "--summary", "all"]
        if jobs := os.environ.get("RSQL_ZIG_JOBS"):
            command.append(f"-j{jobs}")
        kind = "explicit-path" if os.path.dirname(zig) else "path-candidate"
        started = time.monotonic()
        observed_tool = tool_digest(zig, root) or "unavailable"
        print(f"RSQL collector {kind} sha256={observed_tool} elapsed_ms={(time.monotonic() - started) * 1000:.3f}",
              file=sys.stderr, flush=True)
        print(f"RSQL collector command: {shlex.join(command)}", file=sys.stderr, flush=True)
        subprocess.run(command, cwd=root, check=True)
        records = set()
        binaries = 0
        for binary in sorted((Path(prefix) / "bin").iterdir()):
            data = binary.read_bytes()
            if data[:4] != b"\x7fELF":
                print(f"RSQL collector skipped non-ELF artifact={binary.name}", file=sys.stderr, flush=True)
                continue
            found = set(elf_records(data))
            started = time.monotonic()
            fingerprint = record_set_digest(found)
            print(f"RSQL collector records binary={binary.name} count={len(found)} sha256={fingerprint} "
                  f"elapsed_ms={(time.monotonic() - started) * 1000:.3f}", file=sys.stderr, flush=True)
            records.update(found)
            binaries += 1
    if not records:
        raise SystemExit("the collect build exported no statements")
    print(f"RSQL collector extraction complete binaries={binaries} unique_records={len(records)}; "
          "not a check verdict", file=sys.stderr, flush=True)
    return records


def formatted(zig, records):
    text, count, fixtures = render(records)
    return subprocess.run([zig, "fmt", "--stdin"], input=text, capture_output=True, text=True, check=True).stdout, count, fixtures


STALE = 3


def staged(zig):
    records = set()
    for target in STATEMENT_TABLE_TARGETS:
        records |= collect(zig, targets=target)
    return records


def main(argv):
    zig = "zig"
    if len(argv) == 3 and argv[1] == "--zig":
        argv, zig = argv[:1], argv[2]
    if argv not in (["generate"], ["check"], ["keys"]):
        raise SystemExit(__doc__)
    if argv == ["keys"]:
        checker, schema = build_keys(zig)
        hold = keys_hold(TABLE.read_text(), checker, schema)
        print(f"{TABLE.relative_to(ROOT)}: keys {'hold' if hold else 'are stale'} (checker {checker}, schema {schema})")
        return 0 if hold else STALE
    text, count, fixtures = formatted(zig, staged(zig))
    if argv == ["generate"]:
        TABLE.write_text(text)
        print(f"{TABLE.relative_to(ROOT)}: {count} statements, {fixtures} fixture texts")
        return 0
    checked_in = TABLE.read_text()
    if unsound := unsound_keys(checked_in, text):
        print("these entries' keys hold but their rendering changed, so a key misses an input; "
              "fix the key (rsql.zig keyOf, build/product.zig rsqlKeys) before regenerating:\n  " + "\n  ".join(unsound), file=sys.stderr)
        return 2
    error, missing, unused = table_error(checked_in, text)
    if error:
        print(error, file=sys.stderr)
        return STALE
    print(f"{TABLE.relative_to(ROOT)}: {count} statements, {fixtures} fixture texts "
          f"({missing} missing, {unused} unused)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
