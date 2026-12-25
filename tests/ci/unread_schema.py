import re
import sqlite3
import sys
from pathlib import Path

NEXT = 'to be dropped in the next format step'
REPLACED = 'superseded by the JSON report beside it, to be dropped a release later'
STRICT = 'backs a foreign key of the strict schema, which only tests create'
PAYLOAD = "MySQL's rendering of @payload reads it, src/store/rsql.zig"
ALLOWED = {
    'session_state.open_action_count': NEXT,
    'model_call.response_id': NEXT,
    'context_capture.recorded_at': NEXT,
    'model_output_item.replay_omits_reasoning_text': NEXT,
    'model_output_item.part_count': NEXT,
    'turn.outcome_report_code': REPLACED,
    'turn.outcome_report_message': REPLACED,
    'turn.outcome_report_code_cut': REPLACED,
    'turn.outcome_report_message_cut': REPLACED,
    'model_call.refusal_report_code': REPLACED,
    'model_call.refusal_report_message': REPLACED,
    'model_call.refusal_report_code_cut': REPLACED,
    'model_call.refusal_report_message_cut': REPLACED,
    'action_operation.tool_kind': STRICT,
    'index turn_outcome_unpositioned': NEXT,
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
ASSIGNMENT = re.compile(r'(?<![\w.])(\w+)\s*=\s*((?:(?!,\s*\w+\s*=).)*)', re.S)


def unread_itself(assigned, own):
    column, value = assigned[1], assigned[2]
    if '(SELECT' not in value:
        value = re.sub(rf'(?<![\w.])(?:{own}\.)?{column}\b', 'NULL', value)
    return f'{column}={value}'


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
    tables = [row[1] for row in db.execute('PRAGMA main.table_list')]

    def authorize(action, table, column, *_):
        if action == sqlite3.SQLITE_READ:
            reads.add((table, column))
            if table != own:
                tables_read.add(table)
        return sqlite3.SQLITE_OK

    for number, sql in enumerate((*shipped, *untested)):
        written = re.match(r'(?:DELETE FROM|UPDATE(?: OR \w+)?) (\w+)', sql)
        own = written and written[1]
        sql = re.sub(r'\bSET\b.*?(?=\bWHERE\b|\bFROM\b|\bRETURNING\b|$)',
                     lambda clause: ASSIGNMENT.sub(lambda assigned: unread_itself(assigned, own), clause[0]), sql, flags=re.S)
        numbered = [int(digits) for digits in re.findall(r'\?(\d+)', sql)]
        db.set_authorizer(authorize)
        try:
            plan = db.execute('EXPLAIN QUERY PLAN ' + sql, [None] * max(numbered, default=sql.count('?'))).fetchall()
        except sqlite3.Error as error:
            missing = re.search(r'(?:no such table: |has no column named |no such column: )(?:\w+\.)?(\w+)', str(error))
            if number < len(shipped) and (not missing or missing[1] not in elsewhere):
                raise
            continue
        finally:
            db.set_authorizer(None)
        reads |= {(table, column.strip()) for names in re.findall(r'USING\s*\(([\w, ]+)\)', sql) for column in names.split(',')
                  for table in tables if re.search(rf'\b{table}\b', sql)}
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
