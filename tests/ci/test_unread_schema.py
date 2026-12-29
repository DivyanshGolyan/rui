import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from unread_schema import errors, findings, inventory, linked_strings, main, objects, pooled_strings

DDL = '''CREATE TABLE turn(
 turn_id INTEGER PRIMARY KEY,
 code TEXT,
 spare INTEGER,
 updated_at INTEGER
) STRICT;
CREATE TABLE log(
 line TEXT
, created_at INTEGER, updated_at INTEGER) STRICT;
CREATE INDEX turn_spare ON turn(spare);
'''
SHIPPED = ('SELECT code FROM turn WHERE turn_id=?1', 'UPDATE turn SET spare=CASE WHEN ?1 THEN ?2 ELSE spare END,updated_at=?1',
           'INSERT INTO log(line) VALUES(?1)', 'DELETE FROM log WHERE line=?1')


def linked(*objects, strings=(), overrun=0):
    source = ['.section .records,"a",%progbits']
    for i, data in enumerate(objects):
        source += [f'.type record{i},%object', f'record{i}: .byte {",".join(map(str, data))}',
                   f'.size record{i},.-record{i}+{overrun}']
    if strings:
        source += ['.section .pool,"aMS",%progbits,1', *(f'.asciz "{text}"' for text in strings)]
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / 'fixture'
        flags = ['-s'] if strings else []
        subprocess.run(['cc', '-nostdlib', '-Wl,-e,0', *flags, '-x', 'assembler', '-o', path, '-'],
                       input='\n'.join(source) + '\n', text=True, check=True)
        return path.read_bytes()


class UnreadSchemaTest(unittest.TestCase):
    def test_writes_and_self_updates_are_not_reads(self):
        self.assertEqual(set(findings(DDL, SHIPPED)), {'table log', 'turn.spare', 'index turn_spare'})
        self.assertEqual(set(findings(DDL, (*SHIPPED, 'SELECT spare FROM turn WHERE spare=?1',
                                            'SELECT line FROM log'))), set())

    def test_how_a_column_is_read(self):
        ddl = 'CREATE TABLE t(id INTEGER PRIMARY KEY,k,n);CREATE TABLE u(id INTEGER PRIMARY KEY,n);CREATE INDEX by_k ON t(k,n);'
        reads = 'SELECT id FROM t WHERE k=?1', 'SELECT id FROM u'
        for sql, unread in (
            ('UPDATE t SET n=n+1', {'t.n', 'u.n'}),
            ('UPDATE t SET n = n + 1 , k = 2', {'t.n', 'u.n'}),
            ('UPDATE t SET n=t.n+1', {'t.n', 'u.n'}),
            ('UPDATE t SET n=u.n+1 FROM u WHERE u.id=t.id', {'t.n'}),
            ('UPDATE t SET k=n', {'u.n'}),
            ('UPDATE t AS x SET n=x.n+1', {'t.n', 'u.n'}),
            ('UPDATE t SET n=n+(SELECT 1)', {'t.n', 'u.n'}),
            ('UPDATE t SET n=(SELECT max(n) FROM t)', {'t.n', 'u.n'}),
            ('WITH v(k) AS (SELECT 1) UPDATE t SET n=t.n+1 WHERE id=(SELECT k FROM v)', {'t.n', 'u.n'}),
            ('WITH v(k) AS (SELECT 1) UPDATE t SET n=n+1 WHERE id=(SELECT k FROM v)', {'t.n', 'u.n'}),
            ('WITH v(k) AS (SELECT n FROM u) UPDATE t AS x SET n=x.n+1 WHERE id=(SELECT k FROM v)', {'t.n'}),
            ('UPDATE t SET n=n+(SELECT 1 FROM u WHERE u.n=2),k=k+1 WHERE id=1', {'t.n'}),
            ('INSERT INTO t AS x(id,n) VALUES(1,1) ON CONFLICT(id) DO UPDATE SET n=x.n+excluded.n', {'t.n', 'u.n'}),
            ('UPDATE t SET k=1 WHERE n=2', {'u.n'}),
            ('UPDATE  t SET n=t.n+1 WHERE n=2', {'t.n', 'u.n'}),
            ('SELECT t.id FROM t JOIN u ON t.n=u.n', set()),
            ('SELECT id FROM t WHERE k=?1 ORDER BY n', {'u.n'}),
        ):
            with self.subTest(sql):
                self.assertEqual(set(findings(ddl, (*reads, sql))), unread)

    def test_using_is_refused_because_sqlite_does_not_report_its_reads(self):
        for join in ('JOIN log USING(updated_at)', 'JOIN log using (updated_at)', 'NATURAL JOIN log'):
            with self.subTest(join), self.assertRaisesRegex(SystemExit, 'Join with ON'):
                findings(DDL, (f'SELECT 1 FROM turn {join}',))
        self.assertEqual(findings(DDL, SHIPPED, untested=('SELECT 1 FROM turn JOIN log USING(updated_at)',)), findings(DDL, SHIPPED))

    def test_message_names_the_column_and_fix_and_a_stale_entry_fails(self):
        found = findings(DDL, (*SHIPPED, 'SELECT line FROM log'))
        unread, stale = errors(found, found, {'index turn_spare': 'x', 'turn.code': 'x'})
        self.assertIn('reads column turn.spare. Drop it from src/store/catalog.zig', unread)
        self.assertIn('Remove turn.code from ALLOWED', stale)

    def test_only_statements_the_shipped_binary_holds_count(self):
        tests = b''.join(b'rui-growth\x1f' + text + b'\x1c' + sql + b'\x1c\0' for text, sql in (
            (b'a', b'SELECT 1'), (b'b', b'SELECT 2'), (b'', b'x STRICT'), (b'', b'y ENGINE=InnoDB')))
        self.assertEqual(inventory(pooled_strings(b'SELECT 1\0SELECT 3\0'), pooled_strings(tests)),
                         ('x STRICT', 'y ENGINE=InnoDB', ['SELECT 1'], ['SELECT 3']))
        original = b'SELECT code FROM turn'
        tests += b'rui-growth\x1f' + original + b'\x1cSELECT 1\x1c\0'
        self.assertEqual(inventory([original, b'SELECT 1'], pooled_strings(tests))[2:], (['SELECT 1'], []))
        nested = b'SELECT 0 UNION SELECT 1'
        self.assertEqual(inventory([nested], pooled_strings(tests))[2:], ([], [nested.decode()]))

    def test_unsupported_elf_cannot_supply_fixture_reads(self):
        for prefix in (b'broken', b'\x7fELF\x01\x01', b'\x7fELF\x02\x02', b'\x7fELF\x02\x01'):
            with self.subTest(prefix), self.assertRaises(ValueError):
                list(linked_strings(prefix + bytes(58) + b'SELECT 1\0'))

    def test_a_statement_only_the_release_holds_counts_when_sqlite_can_read_it(self):
        untested = 'SELECT spare FROM turn WHERE spare=?1', 'SELECT line,missing FROM log'
        self.assertEqual(set(findings(DDL, SHIPPED, untested=untested)), {'table log'})

    def test_raw_sql_excuses_an_unread_object_but_never_makes_its_entry_stale(self):
        shipped = findings(DDL, SHIPPED)
        for following, reads in (('', False), ('1', True)):
            unread = findings(DDL, SHIPPED, untested=('SELECT line FROM log WHERE line=' + following,))
            with self.subTest(following):
                self.assertEqual('table log' not in unread, reads)
                self.assertEqual(errors(unread, shipped, dict.fromkeys(shipped, 'x')), [])
                self.assertEqual(errors(unread, shipped, dict.fromkeys(set(shipped) - {'table log'}, 'x')), [] if reads else [shipped['table log']])

    def test_an_entry_for_a_column_only_raw_sql_reads_around_goes_stale_when_the_column_is_read_or_gone(self):
        ddl, raw = 'CREATE TABLE log(line,extra);', ('SELECT line FROM log',)
        allowed = {'log.extra': 'x'}
        for ddl, shipped, stale in ((ddl, (), False), ('CREATE TABLE log(line);', (), True), (ddl, ('UPDATE log SET line=extra',), True)):
            with self.subTest(ddl, shipped=shipped):
                found = errors(findings(ddl, shipped, untested=raw), findings(ddl, shipped), allowed)
                self.assertEqual([message.split(' from ')[0] for message in found], ['Remove log.extra'] if stale else [])

    def test_an_unread_table_is_reported_once_without_its_columns(self):
        unread = findings('CREATE TABLE log(line,extra);', ())
        self.assertEqual(errors(unread, unread, {}), [unread['table log']])
        self.assertEqual(errors(unread, unread, {'table log': 'x'}), [])

    def test_mysql_objects(self):
        found = objects(DDL + 'CREATE INDEX turn_updated_at ON turn(updated_at);')
        self.assertEqual({name for name in found if name.startswith(('index', 'log'))}, {'index turn_spare', 'log.line'})


@unittest.skipUnless(sys.platform == 'linux', 'requires a Linux ELF linker')
class LinkedInventoryTest(unittest.TestCase):
    def test_only_whole_linked_statements_supply_or_subtract_a_read(self):
        query = 'SELECT spare FROM turn WHERE spare=?1'
        raw = query.encode() + b'\0'
        shared = b'SELECT line FROM log\0'
        marked = [sql.encode() + b'\0\0' for sql in SHIPPED]
        tests = linked(b'rui-growth\x1f\x1c' + DDL.encode() + b'\x1c\0', b'rui-growth\x1f\x1cy ENGINE=InnoDB\x1c\0',
                       *(b'rui-growth\x1ft\x1c' + sql.encode() + b'\x1c\0' for sql in SHIPPED), shared,
                       b'const source = ' + raw)
        for label, rui, unit, expected in (
            ('adjacent data', linked(*marked, shared, b'INSERT INTO log VALUES(', raw), tests, [query]),
            ('test gap', linked(*marked, shared, raw), tests + b'\0' + raw, [query]),
            ('source and gap only', linked(*marked, shared, b'const source = ' + raw) + b'\0' + raw, tests, []),
        ):
            with self.subTest(label):
                ddl, _, shipped, untested = inventory(linked_strings(rui), linked_strings(unit))
                self.assertEqual(shipped, sorted(SHIPPED))
                self.assertEqual(untested, expected)
                unread = findings(ddl, shipped, untested=untested)
                self.assertEqual(set(unread), {'table log'} if expected else {'table log', 'turn.spare', 'index turn_spare'})

    def test_stripped_string_pool_preserves_statement_boundaries(self):
        tests = linked(b'rui-growth\x1fa\x1cSELECT 1\x1c\0', b'rui-growth\x1f\x1cx STRICT\x1c\0', b'rui-growth\x1f\x1cy\x1c\0')
        rui = linked(strings=('SELECT 1', 'SELECT 2', 'source SELECT 3')) + b'\0SELECT 4\0'
        self.assertEqual(inventory(linked_strings(rui), linked_strings(tests)), ('x STRICT', 'y', ['SELECT 1'], ['SELECT 2']))
        with tempfile.TemporaryDirectory() as directory:
            actor, unit = Path(directory) / 'rui', Path(directory) / 'store'
            actor.write_bytes(linked(b'SELECT 1\0', strings=('SELECT 2',)))
            unit.write_bytes(tests)
            self.assertIn('No marked Store statements', main(actor, unit))

    def test_bad_object_metadata_stops_the_scan(self):
        rui = linked(b'SELECT 1\0', overrun=1)
        with self.assertRaisesRegex(ValueError, 'Invalid ELF section table'):
            list(linked_strings(rui[:64]))
        with self.assertRaisesRegex(ValueError, 'ELF object outside data section'):
            list(linked_strings(rui))

        image = linked(b'SELECT 1\0')
        table = int.from_bytes(image[40:48], 'little')
        count = int.from_bytes(image[60:62], 'little')
        symtab = next(at for at in range(table, table + 64 * count, 64) if image[at + 4:at + 8] == b'\x02\0\0\0')
        for field, offset in (('offset', 24), ('length', 32), ('entry size', 56)):
            broken = bytearray(image)
            broken[symtab + offset:symtab + offset + 8] = bytes(8)
            with self.subTest(field), self.assertRaisesRegex(ValueError, 'Invalid ELF symbol table'):
                list(linked_strings(broken))


if __name__ == '__main__':
    unittest.main()
