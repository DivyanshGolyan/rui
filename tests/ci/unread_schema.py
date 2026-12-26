import re
import sqlite3
import sys
from collections import defaultdict
from pathlib import Path

REPLACED = 'superseded by the JSON report beside it, to be dropped a release later'
COPIED = 'superseded by the copy on the head session_revision, to be dropped a release later'
STRICT = 'backs a foreign key of the strict schema, which only tests create'
PAYLOAD = "MySQL's rendering of @payload reads it, src/store/rsql.zig"
ALLOWED = {
    'turn.outcome_report_code': REPLACED,
    'turn.outcome_report_message': REPLACED,
    'turn.outcome_report_code_cut': REPLACED,
    'turn.outcome_report_message_cut': REPLACED,
    'model_call.refusal_report_code': REPLACED,
    'model_call.refusal_report_message': REPLACED,
    'model_call.refusal_report_code_cut': REPLACED,
    'model_call.refusal_report_message_cut': REPLACED,
    'session.model': COPIED,
    'session.instructions_content_id': COPIED,
    'session.tool_set_id': COPIED,
    'session.loaded_tool_set_id': COPIED,
    'session.permission_mode': COPIED,
    'session.output_schema_content_id': COPIED,
    'session.compaction_trigger': COPIED,
    'session.output_reservation': COPIED,
    'session.reasoning_effort': COPIED,
    'session.app_tool_set_id': COPIED,
    'action_operation.tool_kind': STRICT,
    'index content_part_by_part': STRICT,
    'index session_obligation_parent': STRICT,
    'index session_revision_refused_operation': STRICT,
    'store.epoch': 'the MySQL writer fence reads it in raw SQL, src/store/engine/mysql_open.zig and Mysql.zig',
    'store_lane.commit_seq': 'MySQL settles a lost COMMIT from it in raw SQL, src/store/engine/mysql_open.zig',
    'content.head': PAYLOAD,
    'table content_chunk': PAYLOAD,
}
STAMPS = {'created_at', 'updated_at'}
FIX = 'Drop it from src/store/catalog.zig in a new format step, or read it in a shipped statement.'
TOKEN = re.compile(r"'(?:[^']|'')*'|\w+|\s+|.", re.S)
CLAUSES = {'WHERE', 'FROM', 'RETURNING', 'ON'}


def without_self_reads(sql, names):
    tokens = TOKEN.findall(sql)
    words = [index for index, token in enumerate(tokens) if not token.isspace()]
    depth, subqueries, setting, column = 0, [], False, None
    for at, index in enumerate(words):
        token, before = tokens[index], [tokens[word] for word in words[max(at - 2, 0):at]]
        after = tokens[words[at + 1]] if at + 1 < len(words) else ''
        if token == '(':
            depth += 1
            if after in ('SELECT', 'WITH'):
                subqueries.append(depth)
        elif token == ')':
            if subqueries and subqueries[-1] == depth:
                subqueries.pop()
            depth -= 1
        elif depth == 0 and token in CLAUSES | {'SET'}:
            setting, column = token == 'SET', None
        elif setting and depth == 0 and before[-1] in ('SET', ','):
            column = token
        elif setting and not subqueries and token == column:
            if before[-1] != '.':
                tokens[index] = 'NULL'
            elif before[0] in names:
                tokens[words[at - 2]] = tokens[words[at - 1]] = ''
                tokens[index] = 'NULL'
    return ''.join(tokens)


def inventory(rui, tests):
    marked = re.findall(rb'rui-growth\x1f([^\x00\x1c]*)\x1c([^\x00\x1c]+)\x1c', tests)
    released, tested = (set(re.findall(rb'(?:DELETE|INSERT|REPLACE|SELECT|UPDATE|WITH) [^\x00\x1c]*', binary)) for binary in (rui, tests))
    held = b'\0'.join(released) + b'\0'
    shipped = sorted({sql.decode() for text, sql in marked if text and sql + b'\0' in held})
    mysql, sqlite = sorted({sql.decode() for text, sql in marked if not text}, key=lambda ddl: ' STRICT' in ddl)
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
        return sqlite3.SQLITE_OK

    for number, sql in enumerate((*shipped, *untested)):
        if number < len(shipped) and re.search(r'\bUSING\s*\(', sql):
            raise SystemExit(f'SQLite does not report what USING reads. Join with ON instead: {sql}')
        written = re.search(r'\b(DELETE FROM|(?:INSERT|REPLACE)(?: OR \w+)? INTO|UPDATE(?: OR \w+)?) (\w+)(?: AS (\w+))?', sql)
        own = written and not written[1].endswith('INTO') and written[2]
        sql = without_self_reads(sql, set(written.groups()[1:]) if written else set())
        read = set()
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
        reads |= read
        tables_read |= {table for table, _ in read if table != own}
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
            continue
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


def errors(found, allowed):
    return ([message for name, message in found.items() if name not in allowed] +
            [f'Remove {name} from ALLOWED in tests/ci/unread_schema.py: it is read now, or gone.'
             for name in allowed if name not in found])


def main(rui, tests):
    rui, tests = Path(rui).read_bytes(), Path(tests).read_bytes()
    ddl, mysql_ddl, shipped, untested = inventory(rui, tests)
    mysql_only = objects(mysql_ddl) - objects(ddl)
    found = findings(ddl, shipped, {re.split(r'[ .]', name)[-1] for name in mysql_only}, untested)
    for name in sorted(mysql_only):
        if f"table {name.partition('.')[0]}" not in mysql_only - {name}:
            found[name] = f'MySQL-only {name} is outside this SQLite check; list it in ALLOWED with what reads it'
    print(f'{len(shipped)} shipped statements, {len(found)} unread or unchecked schema objects', flush=True)
    return '\n'.join(errors(found, ALLOWED)) or None


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:]))
