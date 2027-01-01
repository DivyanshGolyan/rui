import hashlib
import json
import tempfile
import unittest
from collections import Counter
from itertools import islice
from pathlib import Path

from mixed_workload import (DRAIN_S, NS, REPLY_LINE, SECONDS, TIMED, TURN_TIMEOUT_S, WARMUP, Call, action_kind,
                            agent_rows, outcomes, plan, reduce, schedule, trace_view, user_text, write_plan)


def rows_of(agents, profile):
    header, rows = plan(agents, profile)
    return header, list(rows)


def agents_of(profile):
    return 1 if profile == 'isolated-trace' else 3


def ms(value):
    return round(value * NS)


def row(agent, turn, call, response_id, kind, sent, received=None, *, due=None, sleep=0):
    return {'agent': agent, 'turn': turn, 'call': call, 'response_id': response_id, 'kind': kind,
            'sleep_ns': ms(sleep), 'received_ns': ms(received if received is not None else sent),
            'due_ns': ms(due if due is not None else sent), 'sent_ns': ms(sent)}


class PlanTest(unittest.TestCase):
    def test_header_names_the_contract_fields_for_a_mixed_run(self):
        header, _ = rows_of(3, 'mixed')
        self.assertEqual(header, {'version': 1, 'profile': 'mixed', 'agents': 3, 'mode': 'timed',
                                  'warmup_ns': WARMUP * NS, 'window_ns': SECONDS * NS,
                                  'turn_timeout_ns': TURN_TIMEOUT_S * NS, 'drain_ns': DRAIN_S * NS,
                                  'cutoff_reply_bytes': 128,
                                  'reply_line': REPLY_LINE})
        self.assertTrue(header['reply_line'].endswith(' '))

    def test_header_constants_hold_for_every_timed_profile(self):
        for profile in TIMED:
            header, _ = rows_of(agents_of(profile), profile)
            self.assertEqual(header['reply_line'], REPLY_LINE, profile)
            self.assertEqual(header['drain_ns'], DRAIN_S * NS, profile)
            self.assertEqual(header['turn_timeout_ns'], TURN_TIMEOUT_S * NS, profile)

    def test_rows_are_grouped_by_agent_with_contiguous_turns_and_calls(self):
        _, rows = rows_of(3, 'mixed')
        self.assertEqual([r['agent'] for r in rows], sorted(r['agent'] for r in rows))
        for agent in range(3):
            mine = [r for r in rows if r['agent'] == agent]
            self.assertTrue(mine)
            turns = sorted({r['turn'] for r in mine})
            self.assertEqual(turns, list(range(len(turns))))
            for turn_no in turns:
                calls = [r['call'] for r in mine if r['turn'] == turn_no]
                self.assertEqual(calls, list(range(len(calls))))

    def test_prompt_is_on_call_zero_only_and_is_the_user_text_of_its_turn(self):
        for profile in TIMED:
            _, rows = rows_of(agents_of(profile), profile)
            turns_seen = set()
            for r in rows:
                if r['call'] == 0:
                    self.assertEqual(r['prompt'], user_text(r['agent'], r['turn']), profile)
                    turns_seen.add(r['turn'])
                else:
                    self.assertNotIn('prompt', r)
            self.assertGreater(len(turns_seen), 1, profile)

    def test_offset_is_on_each_agents_first_row_only(self):
        _, rows = rows_of(3, 'mixed')
        for agent in range(3):
            mine = [r for r in rows if r['agent'] == agent]
            self.assertIn('offset_ns', mine[0])
            self.assertTrue(all('offset_ns' not in r for r in mine[1:]))

    def test_action_is_null_on_the_last_row_of_each_turn_only(self):
        _, rows = rows_of(2, 'mixed')
        for index, r in enumerate(rows):
            nxt = rows[index + 1] if index + 1 < len(rows) else None
            ends_turn = nxt is None or (nxt['agent'], nxt['turn']) != (r['agent'], r['turn'])
            self.assertEqual(r['action'] is None, ends_turn, r)
            if r['action'] is not None:
                self.assertIn(r['action']['kind'], ('shell', 'list_models', 'read_transcript'))

    def test_seeded_mix_preserves_bash_and_transcript_slots(self):
        _, rows = rows_of(10, 'mixed')
        counts = Counter(row['action']['kind'] for row in rows if row['action'])
        self.assertEqual(counts, {'shell': 162, 'read_transcript': 16, 'list_models': 21})

    def test_only_turns_that_can_start_before_the_horizon_are_planned(self):
        offset = 2
        tool = Call(1, 7, 4, 'bash', 1, 1024)
        answer = Call(1, 5, 4, None, 0, 0)
        source = (offset, tool, answer, tool, answer)
        arguments_s, completed_s = 5, 4
        horizon = (offset + arguments_s + tool.delay + completed_s) * NS
        at = list(agent_rows(0, iter(source), horizon))
        after = list(agent_rows(0, iter(source), horizon + 1))
        self.assertEqual([r['turn'] for r in at], [0, 0])
        self.assertEqual(after[:len(at)], at)
        self.assertEqual([r['turn'] for r in after], [0, 0, 1, 1])

    def test_agent_zero_rows_are_the_schedule_calls(self):
        _, rows = rows_of(2, 'mixed')
        mine = [r for r in rows if r['agent'] == 0]
        source = schedule(0)
        next(source)
        calls = list(islice(source, len(mine)))
        self.assertEqual(len(calls), len(mine))
        for r, call in zip(mine, calls):
            self.assertEqual((r['first_ns'], r['finish_ns'], r['reply_bytes']),
                             (ms(call.first_s), ms(call.duration_s), call.reply_bytes))
            self.assertEqual(r['action'] and r['action']['kind'], action_kind(call.tool) if call.tool else None)

    def test_double_speed_halves_times_and_keeps_the_same_calls(self):
        _, slow = rows_of(1, 'mixed')
        _, fast = rows_of(1, 'mixed-2x')
        pairs = list(zip(slow, fast))
        self.assertGreater(len(pairs), 10)
        for one, two in pairs:
            self.assertEqual((one['turn'], one['call'], one['reply_bytes']), (two['turn'], two['call'], two['reply_bytes']))
            for key in ('offset_ns', 'first_ns', 'finish_ns'):
                if key in one:
                    self.assertLessEqual(abs(2 * two[key] - one[key]), 1, key)
            if one['action'] is None:
                self.assertIsNone(two['action'])
                continue
            self.assertEqual((one['action']['kind'], one['action']['output_bytes']),
                             (two['action']['kind'], two['action']['output_bytes']))
            self.assertLessEqual(abs(2 * two['action']['sleep_ns'] - one['action']['sleep_ns']), 1)

    def test_mixed_trace_rows_equal_mixed_rows(self):
        self.assertEqual(rows_of(3, 'mixed-trace')[1], rows_of(3, 'mixed')[1])

    def test_isolated_trace_alternates_a_shell_call_and_an_answer(self):
        _, rows = rows_of(1, 'isolated-trace')
        self.assertEqual(rows[0]['offset_ns'], 0)
        self.assertEqual([r['action'] and r['action']['kind'] for r in rows[:4]], ['shell', None, 'shell', None])
        self.assertEqual((rows[0]['first_ns'], rows[0]['finish_ns']), (50000000, 250000000))
        self.assertEqual(rows[0]['action']['sleep_ns'], 0)

    def test_isolated_trace_rejects_more_than_one_agent(self):
        with self.assertRaisesRegex(ValueError, 'one Session'):
            plan(2, 'isolated-trace')

    def test_unknown_profile_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'unknown timed profile'):
            plan(1, 'nope')


class WritePlanTest(unittest.TestCase):
    def write(self, directory, agents=2):
        header, rows = plan(agents, 'mixed')
        return write_plan(directory, header, rows)

    def test_digest_is_sha256_of_plan_then_steps_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            digest = self.write(directory)
            plan_bytes = Path(directory, 'plan.json').read_bytes()
            steps_bytes = Path(directory, 'steps.ndjson').read_bytes()
        self.assertEqual(digest, hashlib.sha256(plan_bytes + steps_bytes).hexdigest())

    def test_files_read_back_as_the_planned_header_and_rows(self):
        header, rows = rows_of(2, 'mixed')
        with tempfile.TemporaryDirectory() as directory:
            write_plan(directory, header, rows)
            with open(f'{directory}/plan.json', 'rb') as handle:
                text = handle.read()
            self.assertTrue(text.endswith(b'\n'))
            self.assertEqual(json.loads(text), header)
            with open(f'{directory}/steps.ndjson', 'rb') as handle:
                lines = handle.read().splitlines()
        self.assertEqual([json.loads(line) for line in lines], rows)

    def test_two_writes_of_the_same_plan_have_the_same_digest(self):
        with tempfile.TemporaryDirectory() as one, tempfile.TemporaryDirectory() as two:
            self.assertEqual(self.write(one), self.write(two))


def window_row(agent, turn, call, response_id, kind, sent, received=None, *, due=None, sleep=0):
    return row(agent, turn, call, response_id, kind, sent, received, due=due, sleep=sleep)


class ReduceTest(unittest.TestCase):
    def span(self, begin=10, end=100):
        return {'begin_ns': ms(begin), 'end_ns': ms(end)}

    def test_full_report_for_one_agent_chain(self):
        calls = [
            window_row(0, 0, 0, 'r1', 'bash', 20),
            window_row(0, 0, 1, 'r2', 'list_models', 20.5),
            window_row(0, 0, 2, 'r3', 'shell', 21.5, sleep=5),
            window_row(0, 0, 3, 'r4', None, 28),
        ]
        self.assertEqual(reduce(self.span(), calls), {
            'flush_overlaps': {}, 'seconds': 90, 'agents': 1, 'calls': 4, 'calls_per_s': 4 / 90,
            'responses': {'bash': 1, 'list_models': 1, 'bash_wait': 1, 'answer': 1},
            'provider_late_ms': {'n': 4, 'p50': 0, 'p95': 0, 'p99': 0},
            'turnaround_ms': {'bash': {'n': 1, 'p50': 500, 'p95': 500, 'p99': 500},
                              'list_models': {'n': 1, 'p50': 1000, 'p95': 1000, 'p99': 1000},
                              'bash_wait': {'n': 1, 'p50': 6500, 'p95': 6500, 'p99': 6500}},
            'bash_overhead_ms': {'n': 2, 'p50': 1000, 'p95': 1500, 'p99': 1500},
        })

    def test_negative_gap_counts_as_a_flush_overlap_and_leaves_percentiles_empty(self):
        calls = [window_row(0, 0, 0, 'r1', 'bash', 20, 20.5), window_row(0, 0, 1, 'r2', None, 20.1, 19.5)]
        report = reduce(self.span(), calls)
        self.assertEqual(report['flush_overlaps'], {'bash': 1})
        self.assertEqual(report['turnaround_ms'], {})
        self.assertIsNone(report['bash_overhead_ms'])

    def test_follow_up_sent_after_the_window_counts_for_turnaround_but_not_calls(self):
        calls = [window_row(0, 0, 0, 'r1', 'bash', 95), window_row(0, 0, 1, 'r2', None, 100, 98)]
        report = reduce(self.span(), calls)
        self.assertEqual(report['calls'], 1)
        self.assertEqual(report['responses'], {'bash': 1})
        self.assertEqual(report['turnaround_ms']['bash']['p50'], 3000)

    def test_missing_follow_ups_are_listed_in_request_order(self):
        calls = [window_row(0, 0, 0, 'r10', 'bash', 20, 20.5), window_row(1, 0, 0, 'r2', 'list_models', 30, 31)]
        with self.assertRaises(ValueError) as caught:
            reduce(self.span(), calls)
        self.assertIn("{'follow_ups': ['r2', 'r10']}", str(caught.exception))

    def test_window_without_sent_rows_is_empty(self):
        with self.assertRaisesRegex(ValueError, 'empty window'):
            reduce(self.span(), [window_row(0, 0, 0, 'r1', None, 5)])

    def test_outcomes_map_each_response_to_its_proposal_or_answer(self):
        calls = [window_row(0, 0, 0, 'r1', 'bash', 1, 1.5), window_row(0, 0, 1, 'r2', 'list_models', 1.5, 2),
                 window_row(0, 0, 2, 'r3', None, 2)]
        self.assertEqual(outcomes(calls), {'r1': 'tool_proposals\tsucceeded', 'r2': 'tool_proposals\tsucceeded',
                                           'r3': 'answer\t-'})


class TraceViewTest(unittest.TestCase):
    def span(self, begin=10, end=100):
        return {'begin_ns': ms(begin), 'end_ns': ms(end)}

    def test_flushes_inside_the_window_and_follow_ups_by_position(self):
        calls = [window_row(0, 0, 0, 'r1', 'shell', 20), window_row(0, 0, 1, 'r2', 'shell', 21.5, sleep=5),
                 window_row(0, 0, 2, 'r3', None, 28)]
        view = trace_view(self.span(), calls)
        self.assertEqual((view.begin, view.end), (10, 100))
        self.assertEqual(view.all_bash, {'r1', 'r2'})
        self.assertEqual(view.flushed, {'r1': ('bash', 20, 0), 'r2': ('bash_wait', 21.5, 5)})
        self.assertEqual(view.followups, {'r1': ('r2', 21.5), 'r2': ('r3', 28)})

    def test_sends_outside_the_window_are_not_flushed_but_follow_ups_still_count(self):
        calls = [window_row(0, 0, 0, 'r1', 'shell', 5), window_row(0, 0, 1, 'r2', 'shell', 100),
                 window_row(0, 0, 2, 'r3', None, 101, 100.5)]
        view = trace_view(self.span(), calls)
        self.assertEqual(view.all_bash, {'r1', 'r2'})
        self.assertEqual(view.flushed, {})
        self.assertEqual(view.followups, {'r1': ('r2', 100), 'r2': ('r3', 100.5)})

    def test_other_tools_are_flushed_but_are_not_bash(self):
        calls = [window_row(0, 0, 0, 'r1', 'list_models', 20), window_row(0, 0, 1, 'r2', None, 21)]
        view = trace_view(self.span(), calls)
        self.assertEqual(view.all_bash, set())
        self.assertEqual(view.flushed, {'r1': ('list_models', 20, 0)})

    def test_follow_up_is_the_next_call_of_the_same_turn_only(self):
        calls = [window_row(0, 0, 0, 'r1', 'shell', 20), window_row(0, 1, 0, 'r2', None, 21),
                 window_row(1, 0, 0, 'r3', 'shell', 22)]
        view = trace_view(self.span(), calls)
        self.assertEqual(view.followups, {})


if __name__ == '__main__':
    unittest.main()
