import unittest

from bench import climb
from bench.climb import FIND_SEED, SEEDS

A, B, C = SEEDS


def played(seed, levels, fails):
    passed = 0
    for agents in levels:
        if fails(seed, agents):
            return {'seed': seed, 'levels_planned': levels, 'outcome': 'fail', 'passed': passed, 'broke_at': agents,
                    'broke_rule': 'delay', 'files_wrong': False}
        passed = agents
    return {'seed': seed, 'levels_planned': levels, 'outcome': 'pass', 'passed': passed, 'broke_at': None,
            'broke_rule': None, 'files_wrong': False}


def climbed(fails, start=100, top=5000):
    results = []
    for _ in range(100):
        move = climb.next_run(results, start, top)
        if not move:
            return results, climb.score(results)
        results.append(played(*move, fails))
    raise AssertionError('the climb does not end')


class ClimbTest(unittest.TestCase):
    def test_find_grows_by_half_and_ends_at_the_top(self):
        self.assertEqual(climb.find_levels(), [100, 150, 225, 338, 507, 761, 1142, 1713, 2570, 3855, 5000])
        self.assertEqual(climb.find_levels(3, 9), [3, 5, 8, 9])
        self.assertEqual(climb.find_levels(7, 7), [7])
        for start, top in ((0, 5), (6, 5)):
            with self.subTest(start=start, top=top), self.assertRaises(ValueError):
                climb.find_levels(start, top)

    def test_confirm_grows_by_five_percent_to_past_the_failing_count(self):
        self.assertEqual(climb.confirm_levels(202, 225), [202, 213, 224, 236])
        self.assertEqual(climb.confirm_levels(3, 5), [3, 4, 5, 6])
        self.assertEqual(climb.confirm_levels(0, 1), [1, 2])

    def test_a_climb_is_one_find_and_one_confirm_per_seed(self):
        results, score = climbed(lambda seed, agents: agents > 300)
        self.assertEqual([result['seed'] for result in results], [FIND_SEED, *SEEDS])
        self.assertEqual((results[0]['passed'], results[0]['broke_at']), (225, 338))
        self.assertEqual(results[1]['levels_planned'][0], 202)
        self.assertGreater(results[1]['levels_planned'][-1], 338)
        self.assertEqual((score['score'], score['broke_rule']), (289, 'delay'))

    def test_the_score_is_the_lowest_pass_of_the_three_seeds(self):
        limits = {FIND_SEED: 300, A: 300, B: 250, C: 320}
        _, score = climbed(lambda seed, agents: agents > limits[seed])
        self.assertEqual(score['passed_by_seed'], {A: 289, B: 248, C: 320})
        self.assertEqual(score['score'], 248)

    def test_a_confirm_that_fails_its_first_level_reruns_a_quarter_lower(self):
        limits = {FIND_SEED: 300, A: 300, B: 100, C: 300}
        results, score = climbed(lambda seed, agents: agents > limits[seed])
        starts = [result['levels_planned'][0] for result in results if result['seed'] == B]
        self.assertEqual(starts, [202, 151, 113, 84])
        self.assertEqual(score['score'], score['passed_by_seed'][B])
        self.assertLessEqual(score['score'], 100)

    def test_every_limit_ends_with_a_score_at_or_under_it(self):
        for limit in (0, 1, 2, 7, 99, 100, 149, 1000, 10_000):
            with self.subTest(limit=limit):
                results, score = climbed(lambda seed, agents: agents > limit)
                self.assertLessEqual(score['score'], min(limit, max(r['levels_planned'][-1] for r in results)))
                if 100 <= limit < 5000:
                    self.assertGreaterEqual(score['score'], limit * 100 // 106)

    def test_wrong_files_are_not_retried_lower(self):
        results = [played(FIND_SEED, climb.find_levels(), lambda seed, agents: agents > 300)]
        wrong = {**played(A, [202, 213], lambda seed, agents: True), 'files_wrong': True}
        self.assertIsNone(climb.next_confirm([*results, wrong], A))

    def test_invalid_runs_are_repeated_three_times_then_given_up(self):
        def invalid(seed, levels):
            return {'seed': seed, 'levels_planned': levels, 'outcome': 'invalid', 'passed': 0, 'broke_at': None,
                    'broke_rule': None, 'files_wrong': False}
        results = [invalid(FIND_SEED, [100])] * 3
        self.assertEqual(climb.next_run(results)[0], FIND_SEED)
        self.assertIsNone(climb.next_run([*results, invalid(FIND_SEED, [100])]))
        self.assertIsNone(climb.score(results)['score'])
        found = played(FIND_SEED, climb.find_levels(), lambda seed, agents: agents > 300)
        results = [found, *[invalid(A, [202])] * 4]
        self.assertEqual(climb.next_run(results)[0], B)
        self.assertIn(A, climb.score(results)['reason'])

    def test_confirm_needs_a_find_run(self):
        with self.assertRaisesRegex(ValueError, 'no finished find'):
            climb.next_confirm([], A)


if __name__ == '__main__':
    unittest.main()
