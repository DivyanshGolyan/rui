import unittest

from bench import box
from bench.ledger import NS
from bench.report import shown_share
from bench.verdict import RULES, judge, step_delays

BEGIN, END = 100, 140


def ns(seconds):
    return round(seconds * NS)


def measured(**changes):
    return {'level': 0, 'agents': 2, 'begin_ns': ns(BEGIN), 'end_ns': ns(END), 'calls': 100, 'ideal_calls': 100,
            'health': {'verdict': 'valid', 'reasons': []}, **changes}


def call(sent, arrived=None, kind='shell', sleep=0, agent=0):
    row = {'agent': agent, 'kind': kind, 'sleep_ns': ns(sleep), 'sent_ns': ns(sent)}
    if arrived is not None:
        row['next_ns'] = ns(arrived)
    return row


def calls(delays, sleep=0):
    return [call(110 + i * .01, 110 + i * .01 + sleep + delay, sleep=sleep) for i, delay in enumerate(delays)]


def memory(peak=2 ** 30, kills=0, own=2 ** 20):
    return {'peak_bytes': peak, 'own_bytes': own, 'oom_kills': kills}


class JudgeTest(unittest.TestCase):
    def test_each_rule_fails_on_its_own_and_they_are_listed_in_rule_order(self):
        limit = box.DEFAULT_SIZE.memory_bytes
        good, slow = calls([.1] * 50), calls([1.5] * 50)
        cases = (
            ('all hold', measured(), good, memory(), (), []),
            ('a failure', measured(), good, memory(), ('boom',), ['correct']),
            ('few of the ideal calls', measured(calls=10), good, memory(), (), []),
            ('slow', measured(), slow, memory(), (), ['delay']),
            ('file cache at the limit without a kill', measured(), good, memory(limit + 8192), (), []),
            ('own memory at the limit', measured(), good, memory(own=limit), (), []),
            ('own memory over the limit', measured(), good, memory(own=limit + 1), (), ['memory']),
            ('oom killed', measured(), good, memory(kills=1), (), ['memory']),
            ('everything', measured(), slow, memory(own=limit + 1), ('x',), list(RULES)),
        )
        for name, made, rows, held, correct, failed in cases:
            with self.subTest(name):
                verdict = judge(made, rows, held, correct)
                self.assertEqual((verdict['outcome'], verdict['failed']), ('fail' if failed else 'pass', failed))
                self.assertEqual(len(verdict['reasons']), len(failed))

    def test_the_shown_share_of_ideal_calls_never_rounds_up(self):
        for calls_made, ideal, shown in ((2078, 2099, '98.9%'), (99, 100, '99.0%'), (100, 100, '100.0%')):
            with self.subTest(calls=calls_made, ideal=ideal):
                verdict = judge(measured(calls=calls_made, ideal_calls=ideal), calls([.1] * 50), memory())
                self.assertEqual((verdict['share'], shown_share(calls_made, ideal)), (calls_made / ideal, shown))

    def test_own_memory_is_judged_against_the_selected_size(self):
        for gib, failed in ((8, ['memory']), (10, []), (32, [])):
            with self.subTest(gib=gib):
                verdict = judge(measured(), [], memory(own=10 << 30), size=box.Size(gib))
                self.assertEqual(verdict['failed'], failed)

    def test_an_unhealthy_generator_makes_the_level_invalid_unless_memory_was_killed(self):
        late = {'verdict': 'invalid', 'reasons': ['frame_late_p99 late']}
        for name, made in (('late', measured(health=late, calls=1)), ('no health', measured(health=None)),
                           ('nothing to do', measured(ideal_calls=0))):
            with self.subTest(name):
                verdict = judge(made, calls([5]), memory())
                self.assertEqual((verdict['outcome'], verdict['failed'], verdict['sensitivity']), ('invalid', [], {}))
                self.assertTrue(verdict['reasons'])
                killed = judge(made, calls([5]), memory(kills=1))
                self.assertEqual((killed['outcome'], killed['failed']), ('fail', ['memory']))

    def test_delay_is_the_99th_of_100_tool_calls_less_the_planned_sleep(self):
        cases = (
            ('one slow in a hundred', [.1] * 99 + [9], 0, .1, True),
            ('two slow in a hundred', [.1] * 98 + [9] * 2, 0, 9, False),
            ('just under a second', [.999] * 100, 0, .999, True),
            ('a full second is not less than one', [1] * 100, 0, 1, False),
            ('sleep is not delay', [.2] * 100, 25, .2, True),
        )
        for name, delays, sleep, p99, passes in cases:
            with self.subTest(name):
                verdict = judge(measured(), calls(delays, sleep), memory())
                self.assertAlmostEqual(verdict['delay_s']['p99'], p99)
                self.assertEqual(verdict['outcome'] == 'pass', passes)

    def test_a_window_closed_on_more_late_steps_than_a_hundredth_of_its_bound_fails_on_delay(self):
        bound, late = 1000, 11
        for steps in (late, 500, bound):
            with self.subTest(steps=steps):
                rows = [call(101)] * late + calls([0.1] * (steps - late))
                verdict = judge(measured(end_ns=ns(112)), rows, memory())
                self.assertEqual((verdict['outcome'], verdict['failed']), ('fail', ['delay']))

    def test_a_call_still_waiting_counts_with_the_delay_it_has_so_far(self):
        cases = (
            ('waiting since the window', call(137), [3]),
            ('waiting since before it', call(90), [50]),
            ('sleeping past the end', call(137, sleep=5), [0]),
            ('sleep already over', call(137, sleep=1), [2]),
            ('arrived in the settle before', call(90, 95), []),
            ('arrived early in the window', call(99, 101), [2]),
            ('reply not sent', {'agent': 0, 'kind': 'shell', 'sleep_ns': 0}, []),
            ('reply after the window', call(141, 142), []),
            ('arrived before the flush returned', call(110, 109.5), [0]),
        )
        for name, row, delays in cases:
            with self.subTest(name):
                self.assertEqual(step_delays([row], ns(BEGIN), ns(END))[0],
                                 {'tool_calls': delays, 'messages': [], 'finishes': []})

    def test_a_finished_turn_is_a_step_from_its_last_reply_until_it_is_reported(self):
        def answer(sent, settled=None, **changes):
            return {**call(sent, settled, kind=None), **changes}
        cases = (
            ('settled in the window', answer(110, 112), [2]),
            ('settled early in the window', answer(99, 101), [2]),
            ('settled before the window', answer(90, 95), []),
            ('waiting at the end', answer(137), [3]),
            ('settled after the window', answer(137, 150), [3]),
            ('history', answer(110, 112, history=True), []),
            ('reply not sent', {'agent': 0, 'kind': None, 'sleep_ns': 0}, []),
        )
        for name, row, delays in cases:
            with self.subTest(name):
                self.assertEqual(step_delays([row], ns(BEGIN), ns(END))[0],
                                 {'tool_calls': [], 'messages': [], 'finishes': delays})

    def test_every_kind_of_step_is_judged_together_and_reported_apart(self):
        def steps(kind, delays):
            return [call(110, 110 + delay, kind=kind) for delay in delays]
        cases = (
            ('all quick', calls([.1] * 50), steps('message', [.2] * 25), steps(None, [.3] * 25), True),
            ('one slow message in a hundred steps', calls([.1] * 99), steps('message', [9]), [], True),
            ('two slow messages in a hundred steps', calls([.1] * 98), steps('message', [9] * 2), [], False),
            ('two slow finishes in a hundred steps', calls([.1] * 98), [], steps(None, [9] * 2), False),
            ('a message still waiting', calls([.1] * 50), [call(137, kind='message')], [], False),
        )
        for name, tools, asked, finished, passes in cases:
            with self.subTest(name):
                verdict = judge(measured(), tools + asked + finished, memory())
                self.assertEqual((verdict['outcome'] == 'pass', verdict['steps']),
                                 (passes, len(tools + asked + finished)))
                for kind, rows in (('tool_calls', tools), ('messages', asked), ('finishes', finished)):
                    alone = judge(measured(), rows, memory())['delay_s']
                    self.assertEqual(verdict['delay_s_by_kind'][kind], alone)

    def test_sensitivity_moves_the_delay_threshold(self):
        verdict = judge(measured(), calls([.7] * 48), memory())
        self.assertEqual(verdict['sensitivity'], {'delay_s': {.5: False, 1.0: True, 2.0: True}})

    def test_only_a_window_stopped_early_says_nothing_about_a_longer_limit(self):
        for name, changes, limits in (
                ('stopped before the minimum window', {'end_ns': ns(112), 'stopped_early': True}, [.5, 1.0]),
                ('stopped after the minimum window', {'end_ns': ns(149), 'stopped_early': True}, [.5, 1.0]),
                ('completed', {}, [.5, 1.0, 2.0])):
            with self.subTest(name):
                verdict = judge(measured(**changes), calls([1.5] * 48), memory())
                self.assertEqual(verdict['sensitivity'], {'delay_s': {limit: limit == 2.0 for limit in limits}})

    def test_calls_per_agent_counts_the_agents_that_made_none(self):
        rows = [call(110), call(111), call(112, agent=1), call(99, agent=1), call(113, kind='message', agent=2)]
        verdict = judge(measured(agents=3), rows, memory())
        self.assertEqual((verdict['calls_per_agent']['min'], verdict['calls_per_agent']['max']), (0, 2))


if __name__ == '__main__':
    unittest.main()
