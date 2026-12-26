import sqlite3
import struct
import tempfile
import unittest
from pathlib import Path

import mysql_cost


class MysqlCostTest(unittest.TestCase):
    database = 'rui_loop_cost_test'

    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.db.create_function('CONNECTION_ID', 0, lambda: 99)
        self.db.executescript("""
            ATTACH ':memory:' AS performance_schema;
            CREATE TABLE performance_schema.threads (thread_id, type, processlist_db, processlist_id);
            INSERT INTO threads VALUES
                (1, 'FOREGROUND', 'rui_loop_cost_test', 10),
                (2, 'FOREGROUND', 'rui_loop_cost_test', 11),
                (3, 'FOREGROUND', 'rui_loop_cost_test', 99),
                (4, 'FOREGROUND', 'another', 12),
                (5, 'BACKGROUND', 'rui_loop_cost_test', 13);
            CREATE TABLE performance_schema.status_by_thread (thread_id, variable_name, variable_value);
            INSERT INTO status_by_thread SELECT thread_id, 'Bytes_received', 100 FROM threads;
            INSERT INTO status_by_thread SELECT thread_id, 'Bytes_sent', 60 FROM threads;
            INSERT INTO status_by_thread SELECT thread_id, 'Questions', 25 FROM threads;
            CREATE TABLE performance_schema.events_stages_summary_by_thread_by_event_name
                (thread_id, event_name, sum_timer_wait);
            INSERT INTO events_stages_summary_by_thread_by_event_name
                SELECT thread_id, 'stage/sql/executing', 90000000000000000 FROM threads;
            INSERT INTO events_stages_summary_by_thread_by_event_name VALUES
                (1, 'stage/sql/starting', 0), (1, 'stage/sql/optimizing', 0),
                (2, 'stage/sql/waiting for handler commit', 0), (2, 'stage/sql/unknown', 0);
        """)

    def sql(self, query):
        return '\n'.join('\t'.join(map(str, row)) for row in self.db.execute(query))

    def test_aggregate_only_host_traffic_and_count_each_stage_once(self):
        before = mysql_cost.snapshot(self)
        self.db.executescript("""
            UPDATE status_by_thread SET variable_value = variable_value +
                CASE variable_name WHEN 'Bytes_received' THEN 45 ELSE 8 END;
            UPDATE events_stages_summary_by_thread_by_event_name SET sum_timer_wait = sum_timer_wait +
                CASE event_name WHEN 'stage/sql/executing' THEN 125000000
                                WHEN 'stage/sql/waiting for handler commit' THEN 4000000000
                                WHEN 'stage/sql/unknown' THEN 123 ELSE 500000000 END;
        """)
        self.assertEqual(mysql_cost.delta(before, mysql_cost.snapshot(self)), {
            'stage_parse_optimize_ms': 1, 'stage_execute_ms': 0.25, 'stage_commit_wait_ms': 4,
            'stage_other_ms': 0.000000123, 'protocol_bytes_received': 90, 'protocol_bytes_sent': 16,
        })

    def test_reject_incomplete_sample(self):
        self.db.execute('DELETE FROM status_by_thread WHERE thread_id=1')
        with self.assertRaisesRegex(RuntimeError, 'Missing'):
            mysql_cost.snapshot(self)
        self.db.execute('DELETE FROM threads')
        with self.assertRaisesRegex(RuntimeError, 'No live'):
            mysql_cost.snapshot(self)

    def test_reject_reset_even_when_another_thread_masks_it(self):
        before = mysql_cost.snapshot(self)
        self.db.execute('UPDATE status_by_thread SET variable_value = CASE thread_id WHEN 1 THEN 0 ELSE 300 END')
        with self.assertRaisesRegex(RuntimeError, 'reset'):
            mysql_cost.delta(before, mysql_cost.snapshot(self))

    def test_reject_disconnected_host(self):
        before = mysql_cost.snapshot(self)
        self.db.execute('DELETE FROM threads WHERE thread_id=1')
        with self.assertRaisesRegex(RuntimeError, 'connections changed'):
            mysql_cost.delta(before, mysql_cost.snapshot(self))

    def test_invalid_row_does_not_leak_values(self):
        self.db.execute("UPDATE status_by_thread SET variable_value='private' WHERE thread_id=1")
        with self.assertRaisesRegex(RuntimeError, '^Invalid MySQL counter row$'):
            mysql_cost.snapshot(self)


def slot(name, runs, trips, cohorts=(), wait_ms=0):
    words = list(struct.unpack('=7Q', name.encode().ljust(56, b'\0')))
    return words + [runs, trips, *cohorts, *[0] * (18 - len(cohorts)), wait_ms * 1_000_000]


def record(index=0, lanes=1, groups=(), causes=None, inline=0, rounds=0, query_ms=0, wait_ms=0, holds=None,
           slots=(), rollbacks=0, homes=()):
    groups = [*groups, *[0] * (66 - len(groups))]
    commits = sum(groups)
    calls = sum(size * count for size, count in enumerate(groups))
    hold_counts = [0] * 32
    for bucket, count in (holds or {}).items():
        hold_counts[bucket] = count
    words = [rounds, 10 * rounds, commits, inline, calls, query_ms * 1_000_000, *groups]
    words += causes or [commits] + [0] * (len(mysql_cost._CAUSES) - 1)
    words += [rollbacks] + [n for counted in slots for n in counted] + [0] * (28 * (64 - len(slots)))
    words += list(homes) or [0] * 7
    words += [index, lanes, wait_ms * 1_000_000, *hold_counts]
    return struct.pack(f'=Q{len(words)}Q', 12, *words)


def write_lanes(root, lanes, pid=77):
    for index, data in enumerate(lanes):
        (root / f'{pid}.{index}.mysql').write_bytes(data)


def measure(before, after, calls, commits):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        write_lanes(root, before)
        first = mysql_cost.read_wire(root, 77)
        write_lanes(root, after)
        return mysql_cost.wire_delta(first, mysql_cost.read_wire(root, 77), calls, commits)


class WireCostTest(unittest.TestCase):
    def test_counter_snapshot_excludes_setup_and_keeps_zero_call_groups(self):
        setup = dict(rounds=2, query_ms=1, groups=[2])
        cost = measure([record(**setup)], [record(rounds=43, query_ms=3, groups=[8, 3, 1])], 5, 10)
        self.assertEqual(cost['query_ms'], 2)
        row = mysql_cost.per_call(cost, 5)
        self.assertEqual(row['round_trips_per_call'], 8.2)
        self.assertEqual(row['sql_bytes_per_call'], 82)
        self.assertEqual(row['calls_per_commit_p50'], 0)
        self.assertEqual(row['calls_per_commit_p95'], 2)

    def test_rejects_counter_reset_overflow_and_unreconciled_totals(self):
        good = dict(rounds=41, query_ms=2, groups=[6, 3, 1], inline=6)
        measure([record()], [record(**good)], 5, 10)
        for reason, before, after in (
                ('reset', record(rounds=42), record(**good)),
                ('reconcile', record(), record(**good, causes=[9] + [0] * (len(mysql_cost._CAUSES) - 1))),
                ('exceed confirmed', record(), record(**good | {'inline': 11})),
                ('64 calls', record(), record(**good | {'groups': [9] + [0] * 64 + [1]})),
                ('Missing', record(), record(**good | {'rounds': 0}))):
            with self.subTest(reason), self.assertRaisesRegex(ValueError, reason):
                measure([before], [after], 5, 10)

    def test_causes_match_the_host_writer(self):
        source = (Path(__file__).parents[2] / 'src/store/write_batch.zig').read_text()
        body = source.split('pub const CommitCause = enum(u8) {')[1].split('}')[0]
        self.assertEqual(mysql_cost._CAUSES, tuple(body.replace(',', ' ').split()))

    def test_one_reason_per_confirmed_commit_including_zero_call_groups(self):
        causes = [0] * len(mysql_cost._CAUSES)
        causes[mysql_cost._CAUSES.index('observed_write')], causes[mysql_cost._CAUSES.index('group_idle')] = 6, 4
        cost = measure([record()], [record(rounds=1, query_ms=1, groups=[6, 3, 1], causes=causes)], 5, 10)
        row = mysql_cost.per_call(cost, 5)
        self.assertEqual((row['commit_observed_write_per_call'], row['commit_group_idle_per_call']), (1.2, 0.8))

    def test_report_trips_per_transition_and_group_rollbacks(self):
        first = record(slots=[slot('Admit', 1, 1)])
        cost = measure([first], [record(rounds=41, query_ms=1, groups=[6, 3, 1], rollbacks=1,
                                        slots=[slot('Admit', 6, 11), slot('SettleAttempt', 4, 8)])], 5, 10)
        self.assertEqual(cost['transitions']['Admit'], {'runs': 5, 'trips': 10, 'wait_ms': 0, 'members_per_cohort': [0] * 18})
        row = mysql_cost.per_call(cost, 5)
        self.assertEqual(row['group_rollbacks_per_call'], 0.2)
        self.assertEqual(row['trips_SettleAttempt_per_call'], 1.6)
        self.assertEqual(row['trips_outside_transitions_per_call'], 4.6)
        with self.assertRaisesRegex(ValueError, 'slots changed'):
            measure([first], [record(rounds=41, slots=[slot('Other', 6, 11)])], 5, 10)

    def test_homes_counters_split_each_commit_by_the_lane_homes_its_sessions_span(self):
        def after(homes):
            return [record(rounds=41, query_ms=1, groups=[6, 3, 1], homes=homes)]

        cost = measure([record()], after([5, 0, 1, 1, 2, 1, 2]), 5, 10)
        self.assertEqual(cost['homes'], dict(changed=5, everything=0, no_session=1, one_session=1,
                                             many_one_home2=2, span_home2=1, span_home4=2))
        row = mysql_cost.per_call(cost, 5)
        self.assertEqual((row['homes_changed_per_call'], row['homes_span_home4_per_call']), (1.0, 0.4))
        for bad in ([6, 0, 1, 1, 2, 1, 2], [6, 0, 1, 1, 2, 2, 1], [5, 0, 1, 1, 2, 1, 4]):
            with self.subTest(homes=bad), self.assertRaisesRegex(ValueError, 'lane homes do not reconcile'):
                measure([record()], after(bad), 5, 10)

    def test_cohort_counters_report_chats_per_cohort_with_partial_cohorts_at_their_size(self):
        cohorts = [0, 2, 0, 1] + [0] * 12 + [3]
        cost = measure([record()], [record(rounds=41, query_ms=1, groups=[6, 3, 1],
                                           slots=[slot('AdmitNextBash', 2 + 3 + 48, 12, cohorts)])], 5, 10)
        self.assertEqual(cost['transitions']['AdmitNextBash']['members_per_cohort'], cohorts + [0])
        row = mysql_cost.per_call(cost, 5)
        self.assertEqual(row['cohorts_AdmitNextBash_per_call'], 1.2)
        self.assertEqual(row['cohort_AdmitNextBash_mean'], 8.83)
        self.assertEqual((row['cohort_AdmitNextBash_p50'], row['cohort_AdmitNextBash_p95']), (3, 16))


class WindowIntervalsTest(unittest.TestCase):
    @staticmethod
    def sample(at, rounds, query_ns, wait_ms, parse_ps):
        stages = {1: {'stage/sql/optimizing': parse_ps, 'bytes_received': 0, 'bytes_sent': 0}}
        return {'at': at, 'wire': [(rounds, 0, 0, 0, 0, query_ns)], 'stages': stages, 'wait_ms': wait_ms}

    def test_three_intervals_add_up_to_the_windows_wall_time(self):
        first = self.sample(100.0, 1000, 5_000_000_000, 2_000, 0)
        second = self.sample(101.0, 1300, 5_800_000_000, 2_500, 200_000_000_000)
        row = mysql_cost.window_intervals(first, second, 20)
        self.assertEqual(row['window_wall_ms_per_call'], 50)
        self.assertEqual(row['window_in_mysql_ms_per_call'], 25)
        self.assertEqual(row['window_in_query_outside_mysql_ms_per_call'], 15)
        self.assertEqual(row['window_between_queries_ms_per_call'], 10)
        self.assertEqual(row['window_round_trips_per_call'], 15)
        self.assertEqual(row['window_stage_parse_optimize_ms_per_call'], 10)

    def test_intervals_that_do_not_nest_or_an_empty_window_are_refused(self):
        first = self.sample(100.0, 0, 0, 0, 0)
        with self.assertRaisesRegex(ValueError, 'nest'):
            mysql_cost.window_intervals(first, self.sample(101.0, 1, 900_000_000, 950, 0), 1)
        with self.assertRaisesRegex(ValueError, 'Empty'):
            mysql_cost.window_intervals(first, self.sample(101.0, 1, 900_000_000, 500, 0), 0)

    @staticmethod
    def lanes(at, query_ns_per_lane, round_trips_per_lane=(0, 0), wait_ms=0):
        sample = WindowIntervalsTest.sample(at, 0, 0, wait_ms, 0)
        sample['wire'] = [(trips, 0, 0, 0, 0, query_ns) for trips, query_ns in zip(round_trips_per_lane, query_ns_per_lane, strict=True)]
        return sample

    def test_window_round_trips_are_summed_and_lane_query_time_is_reported_per_lane(self):
        first = self.lanes(100.0, (0, 0), (0, 0))
        second = self.lanes(101.0, (400_000_000, 300_000_000), (300, 200), wait_ms=500)
        row = mysql_cost.window_intervals(first, second, 20)
        self.assertEqual(row['window_round_trips_per_call'], 25)
        self.assertEqual(row['window_lane_query_ms_per_call'], 35)
        self.assertEqual(row['window_busiest_lane_query_ms_per_call'], 20)
        self.assertNotIn('window_in_query_outside_mysql_ms_per_call', row)
        self.assertNotIn('window_between_queries_ms_per_call', row)

    def test_overlapping_lanes_are_accepted_and_their_time_sums_past_the_wall_time(self):
        first = self.lanes(100.0, (0, 0))
        second = self.lanes(101.0, (800_000_000, 800_000_000), wait_ms=500)
        row = mysql_cost.window_intervals(first, second, 1)
        self.assertEqual(row['window_wall_ms_per_call'], 1000)
        self.assertEqual(row['window_lane_query_ms_per_call'], 1600)
        self.assertEqual(row['window_busiest_lane_query_ms_per_call'], 800)

    def test_lanes_that_do_not_overlap_are_accepted_with_their_summed_time(self):
        first = self.lanes(100.0, (0, 0))
        second = self.lanes(101.0, (300_000_000, 400_000_000), wait_ms=500)
        row = mysql_cost.window_intervals(first, second, 1)
        self.assertEqual(row['window_lane_query_ms_per_call'], 700)
        self.assertEqual(row['window_busiest_lane_query_ms_per_call'], 400)

    def test_one_lane_whose_query_time_exceeds_wall_time_is_refused(self):
        first = self.lanes(100.0, (0, 0))
        second = self.lanes(101.0, (1_100_000_000, 100_000_000), wait_ms=500)
        with self.assertRaisesRegex(ValueError, 'lane 0'):
            mysql_cost.window_intervals(first, second, 1)


class LaneWireCostTest(unittest.TestCase):
    def test_lane_files_sum_into_host_totals_and_keep_each_lane(self):
        before = [record(0, 2), record(1, 2)]
        after = [record(0, 2, groups=[0, 2, 0, 1], inline=1, rounds=6, query_ms=4, wait_ms=8, holds={1: 2}),
                 record(1, 2, groups=[1, 0, 1], rounds=4, query_ms=2, wait_ms=4, holds={3: 1})]
        cost = measure(before, after, 7, 5)
        self.assertEqual((cost['round_trips'], cost['commits'], cost['calls'], cost['inline_commits']), (10, 5, 7, 1))
        self.assertEqual((cost['query_ms'], cost['wait_ms']), (6, 12))
        self.assertEqual((cost['hold_p50_us'], cost['hold_p95_us']), (3, 15))
        self.assertEqual([(lane['commits'], lane['round_trips']) for lane in cost['lanes']], [(3, 6), (2, 4)])
        row = mysql_cost.per_call(cost, 7)
        self.assertEqual(row['lane_0_commits_per_call'], round(3 / 7, 3))
        self.assertEqual(row['lane_1_round_trips_per_call'], round(4 / 7, 3))
        self.assertEqual(row['wait_ms_per_call'], round(12 / 7, 3))
        self.assertEqual((row['hold_p50_us'], row['hold_p95_us']), (3, 15))
        with self.subTest('digest commits'), self.assertRaisesRegex(ValueError, 'commit counts disagree'):
            measure(before, after, 7, 4)
        with self.subTest('model responses'), self.assertRaisesRegex(ValueError, 'calls for 6 model responses'):
            measure(before, after, 6, 5)

    def test_transitions_merge_by_name_when_lanes_order_their_slots_differently(self):
        cost = measure([record(0, 2), record(1, 2)], [
            record(0, 2, groups=[0, 2], rounds=5, query_ms=1, wait_ms=1, slots=[
                slot('Admit', 2, 3, wait_ms=1), slot('SettleAttempt', 1, 2)]),
            record(1, 2, groups=[0, 1, 1], rounds=6, query_ms=1, wait_ms=5, slots=[
                slot('SettleAttempt', 4, 5, wait_ms=3), slot('Admit', 1, 1, wait_ms=2)]),
        ], 5, 4)
        self.assertEqual(set(cost['transitions']), {'Admit', 'SettleAttempt'})
        admit, settle = cost['transitions']['Admit'], cost['transitions']['SettleAttempt']
        self.assertEqual((admit['runs'], admit['trips'], admit['wait_ms']), (3, 4, 3.0))
        self.assertEqual((settle['runs'], settle['trips'], settle['wait_ms']), (5, 7, 3.0))
        self.assertEqual(cost['wait_ms'], 6)
        row = mysql_cost.per_call(cost, 5)
        self.assertEqual((row['wait_Admit_share'], row['wait_SettleAttempt_share']), (0.5, 0.5))
        self.assertEqual(row['trips_SettleAttempt_per_call'], 1.4)

    def test_missing_lane_file_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_lanes(root, [record(0, 3), record(1, 3), record(2, 3)])
            (root / '77.1.mysql').unlink()
            with self.assertRaisesRegex(ValueError, 'missing'):
                mysql_cost.read_wire(root, 77)

    def test_lane_file_must_have_this_layout_and_embed_its_own_index_and_the_lane_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cases = {
                'Unexpected MySQL lane counters': ([record(1, 2), record(1, 2)], [record(0, 3), record(1, 3)]),
                'version': ([struct.pack('=Q', 10) + record(0, 2)[8:], record(1, 2)],),
                'size': ([record(0, 2)[:-8], record(1, 2)], [b'', record(1, 2)]),
            }
            for reason, rejected in cases.items():
                for lanes in rejected:
                    with self.subTest(reason), self.assertRaisesRegex(ValueError, reason):
                        write_lanes(root, lanes)
                        mysql_cost.read_wire(root, 77)
