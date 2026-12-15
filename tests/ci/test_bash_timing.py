import json
import unittest

from bash_timing import checked, summarize
from mixed_workload import Call, Window


def event(op, phase, ms, **fields):
    return dict(operation=str(op), rui_test_phase=phase, at_ns=str(ms * 1_000_000), **fields)


def phases(op, start):
    return [event(op, phase, start + offset) for phase, offset in (
        ('model_settlement_committed', 1), ('bash_prepare_start', 3), ('bash_prepared', 6),
        ('bash_durable', 10), ('bash_handoff_committed', 15), ('bash_exit_observed', 21),
        ('bash_retired', 28), ('bash_result_returned', 36))]


class BashTiming(unittest.TestCase):
    def setUp(self):
        self.window = Window(0)
        self.window.begin, self.window.end = 1, 2
        self.ids = {}

    def flush(self, rid, kind, at):
        tool = 'bash' if kind == 'bash_wait' else kind
        call = Call(0, 0, 0, tool, 25 if kind == 'bash_wait' else 0, 0, rid)
        self.window.sent(0, call, at, at)

    def call(self, op, start, kind='bash', duration=45):
        rid = f'private-{op}'
        self.ids[rid] = op
        self.flush(rid, kind, start / 1000)
        self.window.followups[rid] = f'private-{op+1}', (start + duration) / 1000
        return phases(op, start)

    def test_response_cohorts(self):
        lines = self.call(1, 1100) + self.call(2, 1200, 'bash_wait', 1045)
        lines.insert(11, event(2, 'bash_parked', 1207))
        lines.append(event(2, 'bash_ticket_ready', 1209))
        lines.append(event(1, 'provider_completion_removed', 1100, queued_after=2))
        self.call(3, 1300, 'skill')
        result = summarize(iter(lines), self.window, self.ids)
        self.assertNotIn('private', json.dumps(result, allow_nan=False))
        fast, slow = result['bash'], result['bash_wait']
        self.assertEqual(fast['expected'], 1)
        self.assertEqual(fast['valid'], 1)
        self.assertEqual(fast['parked'], 0)
        self.assertEqual({name: stats['p50'] for name, stats in fast['ms'].items() if stats['n']}, {
            'flush_to_settlement': 1, 'settlement_to_prepare_start': 2, 'preparation': 3,
            'prepared_to_durable': 4, 'durable_to_handoff': 5, 'handoff_to_exit_observed': 6,
            'exit_observed_to_retirement': 7, 'retirement_to_result': 8, 'result_to_next_request': 9, 'slot': 12, 'flush_to_removal': 0, 'removal_to_settlement': 1})
        self.assertEqual(slow['parked'], 1)
        self.assertEqual(slow['ms']['parked_to_ready']['mean'], 2)
        self.assertEqual(slow['ms']['ready_to_observed']['mean'], 1)
        self.assertEqual(slow['ms']['parked']['p95'], 3)
        self.assertEqual(slow['ms']['result_to_next_request']['p50'], 1009)

    def test_partial_capture_preserves_only_valid_samples(self):
        lines = [event(1, 'unrelated', 1099, trace_lost=True)]
        lines += self.call(1, 1100)[:-1]
        lines += self.call(2, 1200) + [event(2, 'bash_parked', 1211)]
        lines += self.call(3, 1300, duration=35)
        lines += self.call(4, 1400) + [event(4, 'bash_prepared', 1406)]
        lines += self.call(5, 1500)
        self.flush('private-5', 'bash', 1.502)
        lines += self.call(6, 1600)
        self.call(7, 1700)
        result = summarize(lines, self.window, self.ids)
        self.assertTrue(result['trace_lost'])
        fast = result['bash']
        self.assertEqual(fast['expected'], 7)
        self.assertEqual(fast['valid'], 1)
        self.assertEqual(fast['missing'], 2)
        self.assertEqual(fast['out_of_order'], 2)
        self.assertEqual(fast['duplicates'], 1)
        self.assertEqual(fast['flush_overlaps'], 1)
        self.assertEqual(fast['ms']['preparation']['n'], 1)
        self.assertEqual(result['slot']['incomplete'], 1)
        self.assertIsNone(result['slot']['fraction'])

    def test_slot_and_queue_use_window_boundaries_and_lanes_overlap(self):
        self.ids = {'warmup': 1, 'drain': 2, 'answer': 3}
        self.window.all_bash.update(('warmup', 'drain'))
        lines = [event(1, 'bash_prepare_start', 900), event(1, 'bash_handoff_committed', 1200),
                 event(2, 'bash_prepare_start', 1700), event(2, 'bash_handoff_committed', 2100)]
        lines += [event(op, 'provider_completion_removed', ms, queued_after=str(op))
                  for op, ms in [(1, 1000), (2, 2000), (3, 1999), (4, 1500)]]
        result = summarize(lines, self.window, self.ids)
        self.assertEqual(result['slot']['fraction'], .5)
        self.assertEqual(result['slot']['intervals'], 2)
        self.assertEqual(result['queue_expected_all'], 3)
        self.assertEqual(result['queue_valid_all'], 3)
        self.assertEqual(result['queued_after'], dict(n=2, p50=2, p95=3, p99=3, mean=2))
        self.assertEqual(result['bash']['expected'], 0)
        self.window.all_bash.add('answer')
        self.assertIsNone(summarize(lines, self.window, self.ids)['slot']['fraction'])
        lines += [event(3, 'bash_prepare_start', 1100), event(3, 'bash_handoff_committed', 1800)]
        slot = summarize(lines, self.window, self.ids)['slot']
        self.assertEqual(slot['overlaps'], 2)
        self.assertEqual(slot['fraction'], 1)
        self.assertEqual(slot['mean_busy'], 1.2)

    def test_admission_uses_the_next_operation_and_excludes_partial_or_reversed_spans(self):
        lines = self.call(1, 1100) + self.call(2, 1200)
        marks = dict(requested_ns=1137000000, acquired_ns=1139000000, released_ns=1142000000)
        admitted = event(2, 'model_admitted', 1143, **marks)
        result = summarize(lines + [admitted], self.window, self.ids)['bash']['ms']
        for key, expected in [('result_to_store_request', 1), ('store_queue', 2), ('store_held', 3),
                              ('store_return_to_admission', 1), ('admission_to_request', 2), ('result_to_admission', 7)]:
            self.assertEqual(result[key]['n'], 1)
            self.assertEqual(result[key]['mean'], expected)
        for invalid in [[admitted, admitted], [event(2, 'model_admitted', 1141, **marks)],
                        [event(2, 'model_admitted', 1143)], [event(1, 'model_admitted', 1143, **marks)]]:
            result = summarize(lines + invalid, self.window, self.ids)['bash']['ms']
            self.assertEqual(result['store_held']['n'], 0)
            self.assertEqual(result['result_to_next_request']['n'], 2)

    def test_pending_time_counts_each_waiter_and_clips_warmup_and_drain(self):
        self.ids = {'warm': 1, 'fast': 2, 'slow': 3}
        self.window.all_bash.update(self.ids)
        def launch(op, reason, settled, start):
            return [event(op, reason, settled), event(op, 'model_settlement_committed', settled),
                    *phases(op, start - 3)[1:]]
        lines = (launch(1, 'bash_direct', 998, 998) + [event(1, 'bash_parked', 1002)]
                 + launch(2, 'bash_preparation_busy', 999, 1020)
                 + launch(3, 'bash_no_credit', 1000, 2010))
        for extra in ([], [event(1, 'bash_ticket_ready', 1000)], [event(1, 'bash_ticket_ready', 1006)],
                      [event(1, 'bash_ticket_ready', 1003)] * 2, [event(1, 'bash_ticket_ready', 1003), event(2, 'bash_ticket_ready', 1024)]):
            self.assertIsNone(summarize(lines + extra, self.window, self.ids)['selection'])
        early = summarize(lines + [event(1, 'bash_ticket_ready', 1001)], self.window, self.ids)['selection']
        self.assertEqual(early['parked_seconds'], dict(before_ready=0, after_ready=.006))
        lines.append(event(1, 'bash_ticket_ready', 1003))
        result = summarize(lines, self.window, self.ids)['selection']
        self.assertEqual(result['parked_seconds'], dict(before_ready=.002, after_ready=.004))
        self.assertEqual(result['peak_pending'], 2)
        self.assertEqual(result['mean_pending'], 1.02)
        self.assertEqual(result['settled_wait_ms'], {'bash_no_credit': dict(n=1, p50=1010, p95=1010, p99=1010, mean=1010)})
        self.assertEqual(result['pending_seconds'], dict(parked=.006, other_busy=.026, unoccupied=.988))
        for bad in (lines[1:], lines + [lines[0]], lines + [event(1, 'bash_no_credit', 998)],
                    lines + [event(2, 'bash_parked', 900)]):
            self.assertIsNone(summarize(bad, self.window, self.ids)['selection'])

    def test_pending_time_splits_by_the_share_of_busy_lanes_parked(self):
        self.ids = {'parked': 1, 'direct': 2, 'waiting': 3}
        self.window.all_bash.update(self.ids)
        def launch(op, reason, *marks):
            names = ('model_settlement_committed', 'bash_prepare_start', 'bash_prepared',
                     'bash_durable', 'bash_handoff_committed')
            return [event(op, reason, marks[0])] + [event(op, name, at) for name, at in zip(names, marks)]
        lines = (launch(1, 'bash_direct', 998, 1000, 1001, 1006, 1010)
                 + [event(1, 'bash_parked', 1002), event(1, 'bash_ticket_ready', 1004)]
                 + launch(2, 'bash_direct', 999, 1001, 1002, 1003, 1008)
                 + launch(3, 'bash_no_credit', 1000, 1012, 1013, 1014, 1015))
        result = summarize(lines, self.window, self.ids)['selection']
        self.assertEqual(result['parked_seconds'], dict(before_ready=.001, after_ready=.001))
        self.assertEqual(result['pending_seconds'], dict(parked=.002, other_busy=.009, unoccupied=.002))
        self.assertEqual(result['peak_pending'], 2)

    def test_group_wait_weights_only_parked_time_and_preserves_full_intervals(self):
        self.ids = {'warm': 1, 'fast': 2, 'slow': 3}
        self.window.all_bash.update(self.ids)
        lines = [event(1, 'bash_direct', 990), event(1, 'model_settlement_committed', 990),
                 event(1, 'bash_prepare_start', 991), event(1, 'bash_prepared', 992),
                 event(1, 'bash_durable', 1010), event(1, 'bash_handoff_committed', 1011)]
        for op, start in [(2, 1020), (3, 1040)]:
            lines += [event(op, 'bash_no_credit', 999), event(op, 'model_settlement_committed', 999),
                      *phases(op, start - 3)[1:]]
        fields = dict(group_open_ns='980000000', ticket_asked_ns='990000000',
                      commit_requested_ns='1001000000', commit_sent_ns='1002000000',
                      commit_reply_ns='1005000000', commit_ack_ns='1007000000',
                      other_query_ns='4000000', other_queries='3')
        def selection(park, marks):
            extra = [event(1, 'bash_parked', park), event(1, 'bash_ticket_ready', 1008, **marks)]
            return summarize(lines + extra, self.window, self.ids)['selection']
        for park, expected in [(995, [.002, .002, .006, .004, .002]), (1004, [0, 0, .002, .004, .002]),
                               (1009, [0] * 5)]:
            result = selection(park, fields)
            group = result['group']
            self.assertEqual((group['expected'], group['valid']), (1, 1))
            self.assertEqual(group['other_queries']['mean'], 3)
            self.assertEqual({k: v['mean'] for k, v in group['ms'].items()}, dict(
                open_to_ask=10, ask_to_request=11, request_to_send=1, send_to_reply=3,
                reply_to_ack=2, ack_to_ready=1, other_query=4))
            self.assertEqual(list(group['pending_seconds'].values()), expected)
            self.assertAlmostEqual(sum(expected), result['parked_seconds']['before_ready'])
        for key in fields:
            self.assertIsNone(selection(995, {k: v for k, v in fields.items() if k != key}))
        for invalid in [dict(group_open_ns='0'), dict(ticket_asked_ns='996000000'),
                        dict(commit_reply_ns='1001000000'), dict(commit_ack_ns='1009000000'),
                        dict(other_queries='-1'), dict(other_query_ns='12000000'), dict(group_open_ns=None)]:
            self.assertIsNone(selection(995, fields | invalid))

    def test_group_coverage_is_optional_for_sqlite(self):
        self.ids = {'launch': 1}
        self.window.all_bash.add('launch')
        lines = [event(1, 'model_admitted', 1000, requested_ns=1, acquired_ns=2, released_ns=3)]
        lines += [event(1, phase, at) for phase, at in (
            ('preparation_started', 1001), ('preparation_advance_started', 1002),
            ('preparation_advance_completed', 1003), ('preparation_completed', 1004),
            ('model_preparation_released', 1005),
            ('bash_direct', 1100), ('bash_parked', 1107), ('bash_ticket_ready', 1109))]
        lines += phases(1, 1100)
        lines.append(event(1, 'provider_completion_removed', 1099, queued_after=0))
        group = checked(lines, self.window, self.ids)['selection']['group']
        self.assertEqual((group['expected'], group['valid']), (1, 0))
        with self.assertRaisesRegex(ValueError, 'group'):
            checked(lines, self.window, self.ids, require_group=True)

    def test_empty_stderr(self):
        self.call(1, 1100)
        result = summarize([], self.window, self.ids)
        self.assertEqual(result['bash']['missing'], 1)
        self.assertEqual(result['bash']['ms']['preparation'], {'n': 0})
        self.assertEqual(result['queue_valid_all'], 0)
        self.assertEqual(result['queued_after'], {'n': 0})
        self.assertIsNone(result['slot']['fraction'])

    def test_model_advances_partition_the_slot_and_exclude_parked_launch(self):
        self.ids['answer'] = 1
        lines = [event(1, 'model_admitted', 1000, requested_ns=1, acquired_ns=2, released_ns=3)]
        lines.extend(event(1, phase, at) for phase, at in (
            ('preparation_started', 1001), ('preparation_advance_started', 1003),
            ('model_page_start', 1004), ('model_page_end', 1007), ('preparation_advance_completed', 1009),
            ('preparation_advance_started', 1015), ('preparation_advance_completed', 1017),
            ('preparation_completed', 1018), ('model_auth_start', 1019), ('model_preparation_released', 1021),
            ('model_parked', 1022), ('model_durable', 1030)))
        complete = lines + [event(1, 'provider_completion_removed', 1040, queued_after=0)]
        model = checked(complete, self.window, self.ids)['model']
        for broken in (lines, complete[1:], complete + [complete[-1]], complete + [dict(lines[0], trace_lost=True)]):
            with self.assertRaises(ValueError):
                checked(broken, self.window, self.ids)
        self.assertEqual(model['slot']['fraction'], .021)
        self.assertEqual(model['valid'], 1)
        self.assertEqual({k: v['mean'] for k, v in model['ms'].items()}, {
            'occupied': 21, 'setup': 1, 'between_advances': 9, 'advance_outside_page': 5,
            'page_read': 3, 'prepared_to_release': 3, 'auth_to_release': 2, 'provider_parked': 8})
        for invalid in (lines[:4] + lines[5:], lines[:5] + lines[6:],
                        lines + [event(1, 'model_page_start', 1010), event(1, 'model_page_end', 1011)]):
            broken = summarize(invalid, self.window, self.ids)['model']
            self.assertEqual((broken['expected'], broken['valid']), (1, 0))
            self.assertEqual(broken['slot']['fraction'], .021)
