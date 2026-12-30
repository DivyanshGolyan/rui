import random
import statistics
import unittest

from bench import climb
from bench.climb import FIND_SEED, SEEDS

A, B, C = SEEDS
LIMITS = (0, 1, 2, 7, 99, 100, 149, 1000, 2281, 4999, 10_000)


def result(seed, levels, outcome, passed=0, broke_at=None, rule=None, hold=True, wrong=False):
    return {'seed': seed, 'levels_planned': levels, 'hold': hold, 'outcome': outcome, 'passed': passed,
            'broke_at': broke_at, 'broke_rule': rule, 'files_wrong': wrong}


def played(seed, levels, hold, limit):
    passed = 0
    for agents in levels:
        if agents > limit:
            return result(seed, levels, 'fail', passed, agents, 'delay', hold)
        passed = agents
    return result(seed, levels, 'pass', passed, hold=hold)


def climbed(limits, find=None, start=100, top=5000, previous=None):
    results = []
    find = limits[A] if find is None else find
    for _ in range(1000):
        move = climb.next_run(results, start, top, previous)
        if not move:
            return results, climb.score(results, top)
        seed, levels, hold = move
        results.append(played(seed, levels, hold, limits[seed] if hold else find))
    raise AssertionError('the climb does not end')


def found(passed, broke_at):
    return result(FIND_SEED, [100], 'fail', passed, broke_at, 'delay', False)


def holds(results):
    return [(one['seed'], one['levels_planned'][0]) for one in results if one['hold']]


class ClimbTest(unittest.TestCase):
    def test_find_grows_by_half_and_ends_at_the_top(self):
        self.assertEqual(climb.find_levels(), [100, 150, 225, 338, 507, 761, 1142, 1713, 2570, 3855, 5000])
        self.assertEqual(climb.find_levels(3, 9), [3, 5, 8, 9])
        self.assertEqual(climb.find_levels(7, 7), [7])
        for start, top in ((0, 5), (6, 5)):
            with self.subTest(start=start, top=top), self.assertRaises(ValueError):
                climb.find_levels(start, top)

    def test_previous_bounds_one_short_search_even_at_the_edges(self):
        self.assertEqual(climb.find_levels(previous=(100, 110)), [91, 100, 110, 150, 165])
        self.assertEqual(climb.find_levels(top=5, previous=(1, 2)), [1, 2, 3, 4])
        self.assertEqual(climb.find_levels(top=4, previous=(3, 4)), [2, 3, 4])
        for pair in ((0, 1), (3, 3), (3, 2), (100, 111), (110, 111), (1,), (1, 2.5)):
            with self.subTest(pair=pair), self.assertRaises(ValueError):
                climb.find_levels(top=110, previous=pair)

    def test_split_holds_resume_from_fresh_levels_in_either_direction(self):
        levels = climb.next_find([], previous=(100, 110))
        for quick, limit, first, second in ((105, 105, 100, 110), (115, 105, 110, 100), (155, 155, 150, 165)):
            with self.subTest(quick=quick, limit=limit):
                done = [played(FIND_SEED, levels, False, quick)]
                low, high = sorted((first, second))
                for move in ((A, first), (A, second), (B, low), (B, high)):
                    self.assertIsNone(climb.score(done)['score'])
                    self.assertEqual(climb.next_hold(done[::-1]), move)
                    seed, count = move
                    done.append(played(seed, [count], True, limit))
                self.assertIsNone(climb.next_hold(done))
                score = climb.score(done[::-1])
                self.assertEqual((score['score'], score['broke_at']), (low, high))

    def test_stale_previous_can_miss_every_level_and_seeds_can_disagree(self):
        for median in (0, 1, 30, 105, 900, 5000):
            with self.subTest(median=median):
                results, score = climbed({A: 0, B: 5000, C: median}, find=median, previous=(100, 110))
                self.assertEqual(len(holds(results)), len(set(holds(results))))
                self.assertIn((C, score['score'] or 1), holds(results))
                if median == 5000:
                    self.assertEqual((score['score'], score['broke_at']), (5000, None))
                else:
                    self.assertLessEqual(score['score'], median)
                    self.assertGreater(score['broke_at'], median)
                    self.assertLessEqual(score['broke_at'], max(score['score'] + 1, score['score'] * 11 // 10))

    def test_holds_start_where_find_passed_close_in_and_settle_both_ends_with_the_second_seed(self):
        results, score = climbed({A: 300, B: 300, C: 300})
        self.assertEqual(holds(results), [(A, 225), (A, 270), (A, 324), (A, 295), (B, 295), (B, 324)])
        self.assertEqual(score, {'score': 295, 'broke_at': 324, 'broke_rule': 'delay',
                                 'held_by_seed': {A: 295, B: 295}, 'reason': None})

    def test_the_third_seed_decides_where_the_first_two_disagree(self):
        results, score = climbed({A: 300, B: 250, C: 400})
        self.assertIn((C, 295), holds(results))
        self.assertTrue(272 <= score['score'] <= 300, score)

    def test_the_start_is_three_quarters_of_a_first_level_that_failed(self):
        for passed, broke_at, expected in ((0, 100, 75), (0, 1, 1), (225, 338, 225)):
            with self.subTest(passed=passed, broke_at=broke_at):
                self.assertEqual(climb.next_hold([found(passed, broke_at)]), (A, expected))

    def test_the_score_is_close_under_the_median_of_the_seeds(self):
        rng = random.Random(1)
        drawn = [tuple(rng.choice(LIMITS) for _ in SEEDS) for _ in range(300)]
        near = [tuple(round(base * rng.uniform(0.7, 1.4)) for _ in SEEDS)
                for base in (rng.randint(1, 3000) for _ in range(700))]
        for limits in drawn + near:
            median = min(statistics.median(limits), 5000)
            for find in (limits[0], limits[0] * 3, limits[0] // 2):
                with self.subTest(limits=limits, find=find):
                    results, score = climbed(dict(zip(SEEDS, limits)), find)
                    self.assertLessEqual(score['score'], median)
                    if score['broke_at'] is None:
                        self.assertEqual(score['score'], 5000)
                    else:
                        self.assertGreater(score['broke_at'], median)
                        self.assertLessEqual(score['broke_at'],
                                             max(score['score'] + 1, score['score'] * 11 // 10))
                    ran = holds(results)
                    self.assertEqual(len(ran), len(set(ran)))
                    outcome = {(one['seed'], one['levels_planned'][0]): one['outcome'] for one in results}
                    for seed, agents in ran:
                        if seed == C:
                            self.assertNotEqual(outcome[A, agents], outcome[B, agents])

    def test_a_climb_resumes_from_results_in_any_order(self):
        rng = random.Random(2)
        for _ in range(200):
            limits = {seed: rng.randint(0, 800) for seed in SEEDS}
            results, score = climbed(limits)
            with self.subTest(limits=limits):
                for done in range(1, len(results) + 1):
                    before = results[:done]
                    shuffled = rng.sample(before, done)
                    self.assertEqual(climb.next_run(shuffled), climb.next_run(before))
                self.assertEqual(climb.score(rng.sample(results, len(results))), score)

    def test_an_invalid_hold_runs_the_same_seed_and_count_again(self):
        results, score = climbed({A: 300, B: 250, C: 400})
        again = [results[0]]
        for one in results[1:]:
            move = (one['seed'], one['levels_planned'][0])
            self.assertEqual(climb.next_hold(again), move)
            again.append(result(one['seed'], one['levels_planned'], 'invalid'))
            self.assertEqual(climb.next_hold(again), move)
            again.append(one)
        self.assertEqual(climb.score(again), score)

    def test_settled_counts_beat_single_ones_and_the_highest_settled_pass_wins(self):
        def held(seed, agents, outcome):
            return result(seed, [agents], outcome, rule='delay' if outcome == 'fail' else None)

        fail_200 = [held(A, 200, 'fail'), held(B, 200, 'fail')]
        cases = (
            ('a single failure under a settled pass', [held(A, 100, 'fail'), held(B, 190, 'pass'),
                                                       held(C, 190, 'pass'), *fail_200], 190, 200),
            ('a single pass over a settled failure', [held(A, 190, 'pass'), held(B, 190, 'pass'),
                                                      held(A, 300, 'pass'), *fail_200], 190, 200),
            ('a settled pass over a settled failure', [held(A, 190, 'pass'), held(B, 190, 'pass'),
                                                       held(A, 300, 'pass'), held(B, 300, 'pass'), *fail_200], 300, None),
            ('a settled pass above --max', [held(A, 190, 'pass'), held(B, 190, 'pass'),
                                            held(A, 400, 'pass'), held(B, 400, 'pass'), *fail_200], 190, 200),
        )
        for name, holds_done, expected, broke_at in cases:
            with self.subTest(name):
                score = climb.score([found(225, 338), *holds_done], 300)
                self.assertEqual((score['score'], score['broke_at']), (expected, broke_at), score)

    def test_a_find_within_half_of_the_limit_needs_at_most_seven_holds(self):
        for limit in (7, 99, 100, 149, 1000, 2281):
            for find in (limit * 2 // 3 + 1, limit, limit * 3 // 2):
                with self.subTest(limit=limit, find=find):
                    results = [found(find, find + 1)]
                    while move := climb.next_hold(results):
                        results.append(played(move[0], [move[1]], True, limit))
                    self.assertLessEqual(len(holds(results)), 8)

    def test_a_short_find_far_from_the_hold_limit_is_corrected(self):
        for find, limit in ((3000, 300), (300, 600)):
            with self.subTest(find=find, limit=limit):
                results = [found(find, find * 3 // 2)]
                while move := climb.next_hold(results):
                    results.append(played(move[0], [move[1]], True, limit))
                score = climb.score(results)['score']
                self.assertTrue(limit * 10 // 11 <= score <= limit, score)

    def test_the_top_is_held_by_both_seeds(self):
        results, score = climbed({A: 100, B: 100, C: 100}, start=5, top=12)
        self.assertEqual(holds(results), [(A, 12), (B, 12)])
        self.assertEqual((score['score'], score['broke_at'], score['broke_rule']), (12, None, None))

    def test_wrong_files_score_zero(self):
        wrong = result(A, [225], 'fail', 0, 225, 'correct', wrong=True)
        results = [found(225, 338), wrong]
        self.assertIsNone(climb.next_hold(results))
        self.assertEqual((climb.score(results)['score'], climb.score(results)['broke_rule']), (0, 'correct'))
        results = [result(FIND_SEED, [100], 'fail', 0, 100, 'correct', False, wrong=True)]
        self.assertIsNone(climb.next_run(results))
        self.assertEqual((climb.score(results)['score'], climb.score(results)['broke_rule']), (0, 'correct'))

    def test_only_single_level_holds_decide_the_score(self):
        results = [found(225, 338), result(A, [500], 'pass', 500, hold=False), result(A, [100, 500], 'pass', 500)]
        self.assertEqual(climb.next_hold(results), (A, 225))

    def test_invalid_runs_are_repeated_three_times_then_given_up(self):
        invalid = result(FIND_SEED, [100], 'invalid', hold=False)
        self.assertEqual(climb.next_run([invalid] * 3)[0], FIND_SEED)
        self.assertIsNone(climb.next_run([invalid] * 4))
        self.assertIsNone(climb.score([invalid])['score'])
        results = [found(225, 338), *[result(A, [225], 'invalid')] * 3]
        self.assertEqual(climb.next_hold(results), (A, 225))
        results.append(result(A, [225], 'invalid'))
        self.assertIsNone(climb.next_hold(results))
        self.assertIn('invalid', climb.score(results)['reason'])
        self.assertIsNone(climb.score(results)['score'])

    def test_holds_need_a_find_run(self):
        with self.assertRaisesRegex(ValueError, 'no finished find'):
            climb.next_hold([])


if __name__ == '__main__':
    unittest.main()
