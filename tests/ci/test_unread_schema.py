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

    def test_message_names_the_column_and_fix_and_a_stale_entry_fails(self):
        unread, stale = errors(findings(DDL, (*SHIPPED, 'SELECT line FROM log')), {'index turn_spare': 'x', 'turn.code': 'x'})
        self.assertIn('reads column turn.spare. Drop it from src/store/catalog.zig', unread)
        self.assertIn('Remove turn.code from ALLOWED', stale)

    def test_only_statements_the_shipped_binary_holds_count(self):
        tests = b''.join(b'rui-growth\x1f' + text + b'\x1c' + sql + b'\x1c' for text, sql in (
            (b'a', b'SELECT 1'), (b'b', b'SELECT 2'), (b'', b'x STRICT'), (b'', b'y ENGINE=InnoDB')))
        self.assertEqual(inventory(b'SELECT 1\0', tests), ('x STRICT', 'y ENGINE=InnoDB', ['SELECT 1']))

    def test_mysql_objects(self):
        found = objects(DDL + 'CREATE INDEX turn_updated_at ON turn(updated_at);')
        self.assertEqual({name for name in found if name.startswith(('index', 'log'))}, {'index turn_spare', 'log.line'})


if __name__ == '__main__':
    unittest.main()
