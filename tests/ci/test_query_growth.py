import unittest
from query_growth import evaluate, limits


class QueryGrowthTest(unittest.TestCase):
    def check(self, work, engine='sqlite', allowed=None, rows=1):
        samples = (f'1/1 growth...CASE 32 mixed Store test\nW abc 5 1\n'
                   f'CASE 512 mixed Store test\nW abc {work} {rows}\nW abc 1 1')
        return evaluate(engine, samples, {'abc': 'SELECT x'}, allowed or {})

    def test_per_row_limit_and_misses(self):
        self.assertEqual([], self.check(276, rows=2))
        self.assertIn('Store test', self.check(277, rows=2)[0])
        self.assertEqual([], self.check(42, 'mysql', rows=0))
        self.assertIn('SELECT x', self.check(43, 'mysql', rows=0)[0])

    def test_fixed_and_worse_debt(self):
        pins = {'sqlite abc mixed': 150}
        self.assertEqual([], self.check(150, allowed=pins))
        self.assertIn('Remove', self.check(138, allowed=pins)[0])
        self.assertIn('151/1', self.check(151, allowed=pins)[0])
        self.assertEqual([], self.check(1, allowed={'mysql abc mixed': 150}))
        self.assertIn('Remove mysql def', self.check(1, allowed={'mysql def mixed': 150})[0])

    def test_only_statements_measured_at_both_sizes_count(self):
        log = 'CASE 32 waiting A\nW abc 1 1\nW def 2 1\nCASE 512 waiting A\nW abc 1 1\nW ghi 900 1'
        self.assertEqual([], evaluate('sqlite', log, {'abc': 'SELECT x', 'def': 'SELECT y', 'ghi': 'SELECT z'}, {}))
        with self.assertRaises(ValueError):
            evaluate('sqlite', 'CASE 32 waiting A\nW abc 1 1', {'abc': 'SELECT x'}, {})

    def test_a_measured_statement_missing_from_the_binary_fails(self):
        with self.assertRaisesRegex(ValueError, 'A ran statement def'):
            evaluate('sqlite', 'CASE 32 waiting A\nW abc 1 1\nW def 20 1\nCASE 512 waiting A\nW abc 1 1\nW def 5000 1',
                     {'abc': 'UPDATE x'}, {})

    def test_the_list_only_shrinks_and_follows_edited_sql(self):
        old = 'sqlite abc mixed 200 #555'
        self.assertEqual({'sqlite def mixed': 200}, limits(['sqlite def mixed 200 #555'], old))
        self.assertEqual({}, limits([], old))
        self.assertEqual({'sqlite abc mixed': 199}, limits(['sqlite abc mixed 199 #555'], old))
        for entries in ([old, 'sqlite def mixed 200 #555'], [old, old], ['sqlite abc mixed 201 #555'], ['sqlite abc mixed 99'], [old.replace('#555', '#0')]):
            with self.assertRaises(ValueError):
                limits(entries, old)
