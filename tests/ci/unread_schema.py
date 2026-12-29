import mmap
import re
import sqlite3
import sys
from collections import defaultdict

import elf_data

STRICT = 'backs a foreign key of the strict schema, which only tests create'
PAYLOAD = "MySQL's rendering of @payload reads it, src/store/rsql.zig"
ALLOWED = {
    'action_operation.tool_kind': STRICT,
    'index session_obligation_parent': STRICT,
    'store.epoch': 'the MySQL writer fence reads it in raw SQL, src/store/engine/mysql_open.zig and Mysql.zig',
    'store_lane.commit_seq': 'MySQL settles a lost COMMIT from it in raw SQL, src/store/engine/mysql_open.zig',
    'content.head': PAYLOAD,
    'table content_chunk': PAYLOAD,
}
STAMPS = {'created_at', 'updated_at'}
FIX = 'Drop it from src/store/catalog.zig in a new format step, or read it in a shipped statement.'

ET_EXEC, ET_DYN = 2, 3
EM_X86_64, EM_AARCH64 = 62, 183
SHF_ALLOC, SHF_EXECINSTR, SHF_STRINGS = 2, 4, 32
STATEMENT = re.compile(rb'(?:DELETE|INSERT|REPLACE|SELECT|UPDATE|WITH) [^\x00\x1c]*')
MARKER = re.compile(rb'rui-growth\x1f([^\x00\x1c]*)\x1c([^\x00\x1c]+)\x1c')


def pooled_strings(data):
    return (match[1] for match in re.finditer(rb'(?:^|\0)([^\0]+)(?=\0)', data))


def linked_strings(binary):
    identity = elf_data.identity(binary)
    if identity is None or identity.version != 1:
        raise ValueError('Expected a little-endian ELF64 executable')
    if identity.kind not in (ET_EXEC, ET_DYN) or identity.machine not in (EM_X86_64, EM_AARCH64):
        raise ValueError('Expected an x86_64 or aarch64 ELF executable')
    sections = elf_data.sections(binary)
    data_sections = set()
    for index, section in enumerate(sections):
        if section.kind != elf_data.SHT_PROGBITS or not section.flags & SHF_ALLOC or section.flags & SHF_EXECINSTR:
            continue
        data_sections.add(index)
        if section.flags & SHF_STRINGS and section.entry_size in (0, 1):
            yield from pooled_strings(binary[section.offset:section.offset + section.size])
    for table in sections:
        if table.kind != elf_data.SHT_SYMTAB:
            continue
        for start, end in elf_data.symbol_ranges(binary, sections, table, object_sections=data_sections):
            if binary[end - 1] == 0:
                yield binary[start:end - 1].removesuffix(b'\0')


def executable_strings(path):
    with open(path, 'rb') as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as binary:
        yield from linked_strings(binary)


def statements(records):
    queries, marked = set(), set()
    for text in records:
        if STATEMENT.fullmatch(text):
            queries.add(text)
        elif marker := MARKER.fullmatch(text):
            marked.add(marker.groups())
    return queries, marked


def inventory(rui, tests):
    released, _ = statements(rui)
    tested, marked = statements(tests)
    tested.update(field for pair in marked for field in pair)
    shipped = sorted({sql.decode() for text, sql in marked if text and sql in released})
    schemas = {sql.decode() for text, sql in marked if not text}
    if len(schemas) != 2:
        raise ValueError('Expected SQLite and MySQL schema markers in the Store test executable')
    mysql, sqlite = sorted(schemas, key=lambda ddl: ' STRICT' in ddl)
    return sqlite, mysql, shipped, sorted(sql.decode(errors='replace') for sql in released - tested)


def findings(ddl, shipped, elsewhere=frozenset(), untested=()):
    db = sqlite3.connect(':memory:', cached_statements=0)
    db.executescript(ddl)
    for name in ('rui_served', 'rui_admits', 'rui_catalog_provider'):
        db.create_function(name, -1, lambda *args: 1, deterministic=True)
    reads, tables_read, used = set(), set(), set()

    def authorize(action, table, column, *_):
        if action == sqlite3.SQLITE_READ:
            read.add((table, column))
        elif action == sqlite3.SQLITE_UPDATE:
            written.add((table, column))
        elif action == sqlite3.SQLITE_DELETE:
            written.add((table, None))
        return sqlite3.SQLITE_OK

    for number, sql in enumerate((*shipped, *untested)):
        if number < len(shipped) and re.search(r'\b(?:USING\s*\(|NATURAL\b)', sql, re.I):
            raise SystemExit(f'SQLite does not report what USING and NATURAL read. Join with ON instead: {sql}')
        read, written = set(), set()
        named = re.sub(r'\?(\d*)', r':p\1', sql)
        db.set_authorizer(authorize)
        try:
            plan = db.execute('EXPLAIN QUERY PLAN ' + named, defaultdict(lambda: None)).fetchall()
        except sqlite3.Error as error:
            missing = re.search(r'(?:no such table: |has no column named |no such column: )(?:\w+\.)?(\w+)', str(error))
            if number < len(shipped) and (not missing or missing[1] not in elsewhere):
                raise
            continue
        finally:
            db.set_authorizer(None)
        reads |= read - written
        tables_read |= {table for table, _ in read} - {table for table, _ in written}
        used.update(name for row in plan for name in re.findall(r'INDEX (\w+)', row[-1]))

    found = {}
    for _, table, kind, *_ in db.execute('PRAGMA main.table_list').fetchall():
        if kind not in ('table', 'virtual') or table.startswith('sqlite_'):
            continue
        keys = set()
        for _, index, unique, *_ in db.execute(f'PRAGMA index_list({table})').fetchall():
            columns = {row[2] for row in db.execute(f'PRAGMA index_info({index})')}
            if unique:
                keys |= columns
            elif index not in used and not columns <= STAMPS:
                found[f'index {index}'] = f'no shipped statement uses index {index} on {table}. {FIX}'
        if table not in tables_read:
            found[f'table {table}'] = f'no shipped statement reads table {table}. {FIX}'
        for _, column, *_, key, hidden in db.execute(f'PRAGMA table_xinfo({table})').fetchall():
            if hidden != 1 and not key and column not in STAMPS | keys and (table, column) not in reads:
                found[f'{table}.{column}'] = f'no shipped statement reads column {table}.{column}. {FIX}'
    return found


def objects(ddl):
    found = {f'index {name}' for name, columns in re.findall(r'INDEX (\w+) ON \w+\((\w+)', ddl) if columns not in STAMPS}
    for table, body in re.findall(r'CREATE TABLE (\w+)\((.*?)(?=CREATE |\Z)', ddl, re.S):
        found |= {f'table {table}'} | {f'{table}.{column}' for column in re.findall(r'(?:^|,) ([a-z]\w*) [A-Z]', body, re.M)
                                      if column not in STAMPS}
    return found


def errors(unread, unread_by_shipped, allowed):
    return ([message for name, message in unread.items()
             if name not in allowed and f"table {name.partition('.')[0]}" not in unread] +
            [f'Remove {name} from ALLOWED in tests/ci/unread_schema.py: it is read now, or gone.'
             for name in allowed if name not in unread_by_shipped])


def main(rui, tests):
    ddl, mysql_ddl, shipped, untested = inventory(executable_strings(rui), executable_strings(tests))
    if not shipped:
        return 'No marked Store statements found in the executable. Check its linked SQL objects or string pool.'
    mysql_only = objects(mysql_ddl) - objects(ddl)
    elsewhere = {re.split(r'[ .]', name)[-1] for name in mysql_only}
    unchecked = {name: f'MySQL-only {name} is outside this SQLite check; list it in ALLOWED with what reads it'
                 for name in sorted(mysql_only) if f"table {name.partition('.')[0]}" not in mysql_only - {name}}
    unread_by_shipped = findings(ddl, shipped, elsewhere) | unchecked
    unread = findings(ddl, shipped, elsewhere, untested) | unchecked
    print(f'{len(shipped)} shipped statements, {len(unread_by_shipped)} unread or unchecked schema objects', flush=True)
    return '\n'.join(errors(unread, unread_by_shipped, ALLOWED)) or None


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:]))
