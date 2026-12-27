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

    def test_each_observed_scenario_needs_one_case_at_each_size(self):
        good = 'CASE 32 waiting A\nW abc 1 1\nCASE 512 waiting A\nW abc 1 1\n'
        small = 'CASE 32 mixed A\nW abc 1 1\n'
        large = 'CASE 512 mixed A\nW abc 1 1\n'
        statements = {'abc': 'SELECT x'}
        self.assertEqual([], evaluate('sqlite', good + large + small, statements, {}))
        for sections, detail in (
            (small, 'missing CASE 512 mixed A'),
            (large, 'missing CASE 32 mixed A'),
            (small + 'CASE 512 mixed B\nW abc 1 1', 'missing CASE 32 mixed B'),
            (small + large + large, 'duplicate CASE 512 mixed A'),
            (small + 'CASE 256 mixed A\nW abc 1 1', 'unexpected CASE 256 mixed A'),
            (small + large + 'CASE 256 mixed A\nW abc 1 1', 'unexpected CASE 256 mixed A'),
            ('CASE 32 mixed empty', 'missing CASE 512 mixed empty'),
            ('CASE 32 mixed', 'unexpected CASE 32 mixed'),
            ('CASE 32 other A\nCASE 512 other A', 'unexpected CASE 32 other A'),
        ):
            with self.subTest(sections=sections), self.assertRaisesRegex(ValueError, detail):
                evaluate('sqlite', good + sections, statements, {})

    def test_only_work_in_the_same_case_can_raise_the_peak(self):
        small = 'CASE 32 mixed A\nW abc 10 1\n'
        large = 'CASE 512 mixed A\nW abc 53 1\n'
        statements = {'abc': 'SELECT x'}
        self.assertEqual([], evaluate('mysql', small + 'W abc 11 1\n' + large, statements, {}))
        with self.assertRaisesRegex(ValueError, 'duplicate CASE 32 mixed A') as failure:
            evaluate('mysql', small + 'CASE 32 mixed A\nW abc 11 1\n' + large, statements, {})
        self.assertIn('mysql abc mixed in A: work/rows 10/1 at 32 -> 53/1 at 512', str(failure.exception))

    def test_bad_sections_do_not_hide_independent_growth(self):
        excess = 'CASE 32 waiting A\nW abc 1 1\nCASE 512 waiting A\nW abc 131 1\n'
        for prefix in ('CASE 32 mixed A\nW abc 1 1\n', 'W abc 1 1\n', 'CASE 256 mixed A\nW abc 1 1\n'):
            with self.subTest(prefix=prefix):
                with self.assertRaisesRegex(ValueError, 'CASE') as failure:
                    evaluate('sqlite', prefix + excess, {'abc': 'SELECT x'}, {})
                self.assertIn('sqlite abc waiting in A: work/rows 1/1 at 32 -> 131/1 at 512', str(failure.exception))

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
