import re
import sqlite3
import sys
from collections import defaultdict
from pathlib import Path

REPLACED = 'superseded by the JSON value beside it, to be dropped a release later'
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
    'command.missing_settings': REPLACED,
    'command.decision': REPLACED,
    'command.pinned': REPLACED,
    'command.selection': REPLACED,
    'command.selection_position': REPLACED,
    'action_operation.task_server': REPLACED,
    'action_operation.task_id': REPLACED,
    'action_operation.task_ttl_ms': REPLACED,
    'action_operation.task_poll_interval_ms': REPLACED,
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
    'turn.imported': 'its own update marks an unmarked turn once, src/store/domain/history_import.zig',
    'content.head': PAYLOAD,
    'table content_chunk': PAYLOAD,
}
STAMPS = {'created_at', 'updated_at'}
FIX = 'Drop it from src/store/catalog.zig in a new format step, or read it in a shipped statement.'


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
    rui, tests = Path(rui).read_bytes(), Path(tests).read_bytes()
    ddl, mysql_ddl, shipped, untested = inventory(rui, tests)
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
