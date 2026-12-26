import unittest

from unread_schema import errors, findings, inventory, objects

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
        self.assertEqual(inventory(b'SELECT 1\0SELECT 3\0', tests), ('x STRICT', 'y ENGINE=InnoDB', ['SELECT 1'], ['SELECT 3']))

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


if __name__ == '__main__':
    unittest.main()
