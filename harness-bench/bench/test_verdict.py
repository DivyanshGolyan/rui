import unittest

from bench import box
from bench.ledger import NS
from bench.report import shown_share
from bench.verdict import RULES, judge, tool_delays

BEGIN, END = 100, 140


def ns(seconds):
    return round(seconds * NS)


def measured(**changes):
    return {'level': 0, 'agents': 2, 'begin_ns': ns(BEGIN), 'end_ns': ns(END), 'calls': 100, 'ideal_calls': 100,
            'health': {'verdict': 'valid', 'reasons': []}, **changes}


def call(sent, arrived=None, kind='shell', sleep=0, agent=0):
    row = {'agent': agent, 'kind': kind, 'sleep_ns': ns(sleep), 'sent_ns': ns(sent)}
    if arrived is not None:
        row['next_received_ns'] = ns(arrived)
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
            ('below 99 percent', measured(calls=98), good, memory(), (), ['throughput']),
            ('at 99 percent', measured(calls=99), good, memory(), (), []),
            ('slow', measured(), slow, memory(), (), ['delay']),
            ('file cache at the limit without a kill', measured(), good, memory(limit + 8192), (), []),
            ('own memory at the limit', measured(), good, memory(own=limit), (), []),
            ('own memory over the limit', measured(), good, memory(own=limit + 1), (), ['memory']),
            ('oom killed', measured(), good, memory(kills=1), (), ['memory']),
            ('everything', measured(calls=10), slow, memory(own=limit + 1), ('x',), list(RULES)),
        )
        for name, made, rows, held, correct, failed in cases:
            with self.subTest(name):
                verdict = judge(made, rows, held, correct)
                self.assertEqual((verdict['outcome'], verdict['failed']), ('fail' if failed else 'pass', failed))
                self.assertEqual(len(verdict['reasons']), len(failed))

    def test_a_share_just_below_the_rule_never_reads_as_meeting_it(self):
        for calls_made, ideal, outcome, shown in ((2078, 2099, 'fail', '98.9%'), (99, 100, 'pass', '99.0%'),
                                                  (2079, 2100, 'pass', '99.0%'), (100, 100, 'pass', '100.0%')):
            with self.subTest(calls=calls_made, ideal=ideal):
                verdict = judge(measured(calls=calls_made, ideal_calls=ideal), calls([.1] * 50), memory())
                self.assertEqual((verdict['outcome'], shown_share(calls_made, ideal)), (outcome, shown))
        verdict = judge(measured(calls=2078, ideal_calls=2099), calls([.1] * 50), memory())
        self.assertEqual(verdict['reasons'], ['2078 of 2099 calls, below 99%'])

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
            ('an answer owes nothing', call(110, kind=None), []),
            ('arrived before the flush returned', call(110, 109.5), [0]),
        )
        for name, row, delays in cases:
            with self.subTest(name):
                self.assertEqual(tool_delays([row], ns(BEGIN), ns(END))[0], delays)

    def test_sensitivity_moves_one_threshold_at_a_time(self):
        verdict = judge(measured(calls=98), calls([.7] * 48), memory())
        self.assertEqual(verdict['sensitivity'], {'throughput': {.95: True, .97: True, .99: False},
                                                  'delay_s': {.5: False, 1.0: False, 2.0: False}})

    def test_calls_per_agent_counts_the_agents_that_made_none(self):
        rows = [call(110), call(111), call(112, agent=1), call(99, agent=1)]
        verdict = judge(measured(agents=3), rows, memory())
        self.assertEqual((verdict['calls_per_agent']['min'], verdict['calls_per_agent']['max']), (0, 2))


if __name__ == '__main__':
    unittest.main()
