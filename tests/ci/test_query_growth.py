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
        self.assertIn('Store test', self.check(1, allowed={'sqlite abc uncovered': 0})[0])
        self.assertEqual([], self.check(1, allowed={'mysql abc mixed': 150}))
        self.assertIn('Remove mysql def', self.check(1, allowed={'mysql def mixed': 150})[0])

    def test_new_or_unpaired_statement_needs_a_scenario(self):
        log = 'CASE 32 waiting A\nW abc 1 1\nW def 2 1\nCASE 512 waiting A\nW abc 1 1'
        issues = evaluate('sqlite', log, {'abc': 'SELECT x', 'def': 'SELECT y'}, {})
        self.assertIn('neighbours.zig', issues[0])
        self.assertIn('SELECT y', issues[0])

    def test_allowances_require_tracking_and_can_only_disappear(self):
        old = 'sqlite abc mixed 200 #555'
        self.assertEqual({'sqlite abc mixed': 200}, limits([old], old))
        self.assertEqual({}, limits([], old))
        for entry in ('sqlite def uncovered', 'sqlite abc mixed 201 #555', 'sqlite abc mixed 99', old.replace('#555', '#0')):
            with self.assertRaises(ValueError):
                limits([entry], old)
