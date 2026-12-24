import sqlite3
import unittest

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


class WireCostTest(unittest.TestCase):
    def test_counter_snapshot_excludes_setup_and_keeps_zero_call_groups(self):
        import struct
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            record = root / '77.mysql'
            record.write_bytes(struct.pack('=73Q', 1, *([2] * 72)))
            before = mysql_cost.read_wire(root, 77)
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63
            record.write_bytes(struct.pack('=73Q', 1, *(n + 2 for n in counts)))
            after = mysql_cost.read_wire(root, 77)
            cost = mysql_cost.wire_delta(before, after, 5, 10)
            self.assertEqual(cost['query_ms'], 2)
            row = mysql_cost.per_call(cost, 5)
            self.assertEqual(row['round_trips_per_call'], 8.2)
            self.assertEqual(row['sql_bytes_per_call'], 80.2)
            self.assertEqual(row['calls_per_pass_p50'], 0)
            self.assertEqual(row['calls_per_pass_p95'], 2)
            record.write_bytes(b'')
            with self.assertRaisesRegex(ValueError, 'size'):
                mysql_cost.read_wire(root, 77)

    def test_rejects_counter_reset_overflow_and_unreconciled_totals(self):
        counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63
        for index, value in ((0, -1), (1, 0), (2, 11), (3, 11), (4, 7), (6, 5), (71, 1)):
            with self.subTest(index=index), self.assertRaises(ValueError):
                changed = counts.copy()
                changed[index] = value
                mysql_cost.wire_delta([0] * 72, changed, 5, 10)

    def test_one_reason_per_confirmed_commit_including_zero_call_groups(self):
        import struct
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            record = root / '77.mysql'
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63
            reasons = [0] * 15
            reasons[3], reasons[12] = 6, 4
            record.write_bytes(struct.pack('=88Q', 2, *counts, *reasons))
            after = mysql_cost.read_wire(root, 77)
            before = [0] * len(after)
            cost = mysql_cost.wire_delta(before, after, 5, 10)
            self.assertEqual(cost['commit_causes']['observed_write'], 6)
            self.assertEqual(mysql_cost.per_call(cost, 5)['commit_pass_end_per_call'], 0.8)
            for change in (-1, 1):
                changed = list(after)
                changed[75] += change
                with self.assertRaisesRegex(ValueError, 'causes'):
                    mysql_cost.wire_delta(before, changed, 5, 10)

    def test_pass_reasons_replace_the_old_total_only_in_the_raw_histogram(self):
        import struct
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63
            reasons = [0] * 12 + [4, 0, 0, 3, 2, 1]
            (root / '77.mysql').write_bytes(struct.pack('=91Q', 3, *counts, *reasons))
            after = mysql_cost.read_wire(root, 77)
            cost = mysql_cost.wire_delta([0] * len(after), after, 5, 10)
            self.assertNotIn('pass_end', cost['commit_causes'])
            self.assertEqual(sum(cost['commit_causes'].values()), 10)
            row = mysql_cost.per_call(cost, 5)
            for name, value in [('idle', 0.8), ('cap', 0.6), ('ending', 0.4), ('redo', 0.2), ('end', 2)]:
                self.assertEqual(row[f'commit_pass_{name}_per_call'], value)

    def test_pass_counters_report_ready_widths_trips_per_transition_and_redos(self):
        import struct
        import tempfile
        from pathlib import Path

        def slot(name, runs, trips, per_pass):
            words = list(struct.unpack('=7Q', name.encode().ljust(56, b'\0')))
            return words + [runs, trips, 9] + per_pass + [0] * (18 - len(per_pass))

        def record(rewinds, rollbacks, widths, slots, started=True):
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63 if started else [0] * 72
            reasons = [0] * 12 + [4, 0, 0, 3, 2, 1] if started else [0] * 18
            tail = [rewinds, rollbacks, sum(widths[0])] + [n for histogram in widths for n in histogram]
            tail += [n for words in slots for n in words] + [0] * (28 * (64 - len(slots)))
            return struct.pack(f'={1 + 72 + 18 + len(tail)}Q', 4, *counts, *reasons, *tail)

        empty = [[0] * 18] * 3
        widths = [[8, 2] + [0] * 16, [5, 3, 1, 1] + [0] * 14, [0] * 5 + [6, 4] + [0] * 11]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / '77.mysql'
            path.write_bytes(record(0, 0, empty, [slot('Admit', 1, 1, [0, 1])], started=False))
            before = mysql_cost.read_wire(Path(tmp), 77)
            path.write_bytes(record(2, 1, widths, [slot('Admit', 6, 11, [0, 6]), slot('SettleAttempt', 4, 8, [0, 0, 2])]))
            after = mysql_cost.read_wire(Path(tmp), 77)
            cost = mysql_cost.wire_delta(before, after, 5, 10)
            self.assertEqual(cost['transitions']['Admit'], {'runs': 5, 'trips': 10, 'runs_per_pass': [0, 5] + [0] * 16})
            row = mysql_cost.per_call(cost, 5)
            self.assertEqual(row['redos_per_call'], 0.4)
            self.assertEqual(row['group_rollbacks_per_call'], 0.2)
            self.assertEqual(row['passes_per_call'], 2)
            self.assertEqual(row['ready_model_completion_busy_share'], 0.2)
            self.assertEqual((row['ready_model_admission_p50'], row['ready_model_admission_p95']), (1, 3))
            self.assertEqual((row['ready_bash_admission_p50'], row['ready_bash_admission_p95']), (5, 6))
            self.assertEqual(row['trips_SettleAttempt_per_call'], 1.6)
            self.assertEqual(row['same_pass_SettleAttempt_p95'], 2)
            self.assertEqual(row['trips_outside_transitions_per_call'], 4.6)
            moved = record(2, 1, widths, [slot('Other', 6, 11, [1, 5])])
            path.write_bytes(moved)
            with self.assertRaisesRegex(ValueError, 'slots changed'):
                mysql_cost.wire_delta(before, mysql_cost.read_wire(Path(tmp), 77), 5, 10)
            uneven = [widths[0], widths[1][:-1] + [1], widths[2]]
            path.write_bytes(record(2, 1, uneven, [slot('Admit', 6, 11, [0, 6])]))
            with self.assertRaisesRegex(ValueError, 'reconcile with passes'):
                mysql_cost.wire_delta(before, mysql_cost.read_wire(Path(tmp), 77), 5, 10)

    def test_homes_counters_split_each_commit_by_the_lane_homes_its_sessions_span(self):
        import struct
        import tempfile
        from pathlib import Path

        def record(version, homes, started=True):
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63 if started else [0] * 72
            reasons = [0] * 12 + [4, 0, 0, 3, 2, 1] if started else [0] * 18
            tail = [0] * (3 + 54 + 64 * 46)
            tail += homes if version == 6 else []
            return struct.pack(f'={1 + 72 + 18 + len(tail)}Q', version, *counts, *reasons, *tail)

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / '77.mysql'
            path.write_bytes(record(6, [0] * 7, started=False))
            before = mysql_cost.read_wire(Path(tmp), 77)
            path.write_bytes(record(6, [5, 0, 1, 1, 2, 1, 2]))
            after = mysql_cost.read_wire(Path(tmp), 77)
            cost = mysql_cost.wire_delta(before, after, 5, 10)
            self.assertEqual(cost['homes'], dict(changed=5, everything=0, no_session=1, one_session=1,
                                                 many_one_home2=2, span_home2=1, span_home4=2))
            row = mysql_cost.per_call(cost, 5)
            self.assertEqual((row['homes_changed_per_call'], row['homes_span_home4_per_call']), (1.0, 0.4))
            self.assertEqual(row['redos_per_call'], 0)
            for bad in ([6, 0, 1, 1, 2, 1, 2], [6, 0, 1, 1, 2, 2, 1], [5, 0, 1, 1, 2, 1, 4]):
                with self.subTest(homes=bad), self.assertRaisesRegex(ValueError, 'lane homes do not reconcile'):
                    path.write_bytes(record(6, bad))
                    mysql_cost.wire_delta(before, mysql_cost.read_wire(Path(tmp), 77), 5, 10)
            path.write_bytes(record(5, [], started=False))
            before = mysql_cost.read_wire(Path(tmp), 77)
            path.write_bytes(record(5, []))
            cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(Path(tmp), 77), 5, 10)
            self.assertNotIn('homes', cost)
            self.assertFalse([key for key in mysql_cost.per_call(cost, 5) if key.startswith('homes_')])

    def test_cohort_counters_report_chats_per_cohort_with_partial_cohorts_at_their_size(self):
        import struct
        import tempfile
        from pathlib import Path

        def slot(name, runs, trips, per_pass, cohorts):
            words = list(struct.unpack('=7Q', name.encode().ljust(56, b'\0')))
            return words + [runs, trips, 0] + per_pass + [0] * (18 - len(per_pass)) + cohorts + [0] * (18 - len(cohorts))

        def record(passes, slots):
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63 if passes else [0] * 72
            reasons = [0] * 12 + [4, 0, 0, 3, 2, 1] if passes else [0] * 18
            tail = [0, 0, passes] + [passes] + [0] * 17 + [passes] + [0] * 17 + [passes] + [0] * 17
            tail += [n for words in slots for n in words] + [0] * (46 * (64 - len(slots)))
            return struct.pack(f'={1 + 72 + 18 + len(tail)}Q', 5, *counts, *reasons, *tail)

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / '77.mysql'
            path.write_bytes(record(0, []))
            before = mysql_cost.read_wire(Path(tmp), 77)
            cohorts = [0, 2, 0, 1] + [0] * 12 + [3]
            path.write_bytes(record(6, [slot('AdmitNextBash', 2 + 3 + 48, 12, [0, 2, 0, 1] + [0] * 12 + [3], cohorts)]))
            cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(Path(tmp), 77), 5, 10)
            self.assertEqual(cost['transitions']['AdmitNextBash']['members_per_cohort'], cohorts + [0])
            row = mysql_cost.per_call(cost, 5)
            self.assertEqual(row['cohorts_AdmitNextBash_per_call'], 1.2)
            self.assertEqual(row['cohort_AdmitNextBash_mean'], 8.83)
            self.assertEqual((row['cohort_AdmitNextBash_p50'], row['cohort_AdmitNextBash_p95']), (3, 16))


class WindowIntervalsTest(unittest.TestCase):
    @staticmethod
    def sample(at, rounds, query_ns, wait_ms, parse_ps):
        stages = {1: {'stage/sql/optimizing': parse_ps, 'bytes_received': 0, 'bytes_sent': 0}}
        return {'at': at, 'wire': (rounds, 0, 0, 0, 0, query_ns), 'stages': stages, 'wait_ms': wait_ms}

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

    def test_a_single_lane_list_keeps_the_flat_tuple_nest_check_and_report(self):
        first = self.sample(100.0, 1000, 5_000_000_000, 2_000, 0)
        second = self.sample(101.0, 1300, 5_800_000_000, 2_500, 200_000_000_000)
        flat = mysql_cost.window_intervals(first, second, 20)
        first['wire'] = [first['wire']]
        second['wire'] = [second['wire']]
        self.assertEqual(mysql_cost.window_intervals(first, second, 20), flat)
        self.assertEqual(flat['window_in_query_outside_mysql_ms_per_call'], 15)
        third = self.sample(101.0, 1, 900_000_000, 950, 0)
        third['wire'] = [third['wire']]
        with self.assertRaisesRegex(ValueError, 'nest'):
            mysql_cost.window_intervals(first, third, 1)


class LaneWireCostTest(unittest.TestCase):
    @staticmethod
    def slot(name, runs, trips, per_pass, wait_ms=0):
        import struct
        words = list(struct.unpack('=7Q', name.encode().ljust(56, b'\0')))
        return words + [runs, trips, 0] + [*per_pass, *[0] * (18 - len(per_pass))] + [0] * 18 + [wait_ms * 1_000_000]

    @staticmethod
    def lane(index, lanes, groups=(), inline=0, rounds=0, query_ms=0, wait_ms=0, holds=None, slots=(), sets=None, version=8):
        import struct
        groups = [*groups, *[0] * (66 - len(groups))]
        commits = sum(groups)
        calls = sum(size * count for size, count in enumerate(groups))
        hold_counts = [0] * 32
        for bucket, count in (holds or {}).items():
            hold_counts[bucket] = count
        slot_words = [n for words in slots for n in words] + [0] * (47 * (64 - len(slots)))
        words = [rounds, 10 * rounds, commits, inline, calls, query_ms * 1_000_000, *groups, commits, *[0] * (13 if version == 10 else 17)]
        words += [0] * 57 + slot_words + [0] * 7
        words += [index, lanes, wait_ms * 1_000_000, *hold_counts]
        if version in (8, 9):
            words += sets or [0] * (41 if version == 9 else 39)
        return struct.pack(f'=Q{len(words)}Q', version, *words)

    @staticmethod
    def write_lanes(root, lanes, pid=77):
        for index, data in enumerate(lanes):
            (root / f'{pid}.{index}.mysql').write_bytes(data)

    def test_lane_files_sum_into_host_totals_and_keep_each_lane(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 2), self.lane(1, 2)])
            before = mysql_cost.read_wire(root, 77)
            self.write_lanes(root, [
                self.lane(0, 2, groups=[0, 2, 0, 1], inline=1, rounds=6, query_ms=4, wait_ms=8, holds={1: 2}),
                self.lane(1, 2, groups=[1, 0, 1], rounds=4, query_ms=2, wait_ms=4, holds={3: 1}),
            ])
            after = mysql_cost.read_wire(root, 77)
            self.assertEqual(len(after), 2)
            cost = mysql_cost.wire_delta(before, after, 7, 5)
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
                mysql_cost.wire_delta(before, after, 7, 4)
            with self.subTest('model responses'), self.assertRaisesRegex(ValueError, 'calls for 6 model responses'):
                mysql_cost.wire_delta(before, after, 6, 5)

    def test_transitions_merge_by_name_when_lanes_order_their_slots_differently(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 2), self.lane(1, 2)])
            before = mysql_cost.read_wire(root, 77)
            self.write_lanes(root, [
                self.lane(0, 2, groups=[0, 2], rounds=5, query_ms=1, wait_ms=1, slots=[
                    self.slot('Admit', 2, 3, [0, 2], wait_ms=1), self.slot('SettleAttempt', 1, 2, [0, 1])]),
                self.lane(1, 2, groups=[0, 1, 1], rounds=6, query_ms=1, wait_ms=5, slots=[
                    self.slot('SettleAttempt', 4, 5, [0, 0, 4], wait_ms=3), self.slot('Admit', 1, 1, [0, 1], wait_ms=2)]),
            ])
            cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(root, 77), 5, 4)
            self.assertEqual(set(cost['transitions']), {'Admit', 'SettleAttempt'})
            admit, settle = cost['transitions']['Admit'], cost['transitions']['SettleAttempt']
            self.assertEqual((admit['runs'], admit['trips'], admit['wait_ms']), (3, 4, 3.0))
            self.assertEqual(admit['runs_per_pass'][:3], [0, 3, 0])
            self.assertEqual((settle['runs'], settle['trips'], settle['wait_ms']), (5, 7, 3.0))
            self.assertEqual(settle['runs_per_pass'][:3], [0, 1, 4])
            self.assertEqual(cost['wait_ms'], 6)
            row = mysql_cost.per_call(cost, 5)
            self.assertEqual((row['wait_Admit_share'], row['wait_SettleAttempt_share']), (0.5, 0.5))
            self.assertEqual(row['trips_SettleAttempt_per_call'], 1.4)

    def test_single_lane_file_reports_its_wait_share_and_hold_percentiles(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 1)])
            before = mysql_cost.read_wire(root, 77)
            self.write_lanes(root, [self.lane(0, 1, groups=[0, 2], rounds=3, query_ms=1, wait_ms=4, holds={0: 1},
                                              slots=[self.slot('Admit', 2, 2, [0, 2], wait_ms=4)])])
            after = mysql_cost.read_wire(root, 77)
            self.assertEqual(len(after), 1)
            cost = mysql_cost.wire_delta(before, after, 2, 2)
            self.assertEqual(len(cost['lanes']), 1)
            self.assertEqual(cost['transitions']['Admit']['wait_ms'], 4)
            self.assertEqual((cost['hold_p50_us'], cost['hold_p95_us']), (1, 1))
            row = mysql_cost.per_call(cost, 2)
            self.assertEqual((row['wait_ms_per_call'], row['wait_Admit_share'], row['lane_0_commits_per_call']), (2, 1, 1))

    def test_set_counters_report_width_wall_time_and_shared_waits_per_lane(self):
        import tempfile
        from pathlib import Path
        widths = [0] * 17
        widths[2] = 3
        wall = [0] * 17
        wall[2] = 2_000_000
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 1)])
            before = mysql_cost.read_wire(root, 77)
            self.write_lanes(root, [self.lane(0, 1, groups=[0, 2], rounds=3, query_ms=1,
                                              sets=[*widths, *wall, 1, 4_000_000, 8_000_000, 5, 1])])
            cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(root, 77), 2, 2)
        self.assertEqual(cost['sets']['widths'], widths)
        self.assertEqual(cost['sets']['wall_ms'][2], 2.0)
        self.assertEqual((cost['sets']['shared_waits'], cost['sets']['shared_wait_ms'], cost['sets']['shared_lane_ms']), (1, 4.0, 8.0))
        self.assertEqual((cost['sets']['page_joined'], cost['sets']['page_fallbacks']), (5, 1))

    def test_set_counters_report_admission_joins_and_fallbacks_in_version_9(self):
        import tempfile
        from pathlib import Path
        widths = [0] * 17
        widths[2] = 3
        wall = [0] * 17
        wall[2] = 2_000_000
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 1, version=9)])
            before = mysql_cost.read_wire(root, 77)
            self.write_lanes(root, [self.lane(0, 1, groups=[0, 2], rounds=3, query_ms=1, version=9,
                                              sets=[*widths, *wall, 1, 4_000_000, 8_000_000, 5, 1, 2, 3])])
            cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(root, 77), 2, 2)
        sets = cost['sets']
        self.assertEqual((sets['admit_joined'], sets['admit_fallbacks']), (2, 3))
        self.assertEqual((sets['page_joined'], sets['page_fallbacks']), (5, 1))
        self.assertEqual((sets['shared_waits'], sets['shared_wait_ms'], sets['shared_lane_ms']), (1, 4.0, 8.0))

    def test_a_version_8_set_block_has_no_admission_counts(self):
        import tempfile
        from pathlib import Path
        widths = [0] * 17
        wall = [0] * 17
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 1)])
            before = mysql_cost.read_wire(root, 77)
            self.write_lanes(root, [self.lane(0, 1, groups=[0, 2], rounds=3, query_ms=1,
                                              sets=[*widths, *wall, 1, 4_000_000, 8_000_000, 5, 1])])
            cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(root, 77), 2, 2)
        self.assertNotIn('admit_joined', cost['sets'])
        self.assertNotIn('admit_fallbacks', cost['sets'])
        self.assertEqual((cost['sets']['page_joined'], cost['sets']['page_fallbacks']), (5, 1))

    def test_version_10_counts_group_idle_without_pass_reasons(self):
        before = self.lane(0, 1, version=10)
        after = bytearray(self.lane(0, 1, groups=[0, 1], rounds=1, version=10))
        after[73 * 8] = 0
        after[(73 + 11) * 8] = 1
        cost = mysql_cost._lane_delta(mysql_cost._unpack(before)[1], mysql_cost._unpack(after)[1])
        self.assertEqual(cost['commit_causes']['group_idle'], 1)
        self.assertNotIn('pass_idle', cost['commit_causes'])

    def test_a_version_7_parent_and_a_version_8_head_are_both_read(self):
        import tempfile
        from pathlib import Path
        widths = [0] * 17
        widths[2] = 3
        wall = [0] * 17
        wall[2] = 2_000_000
        with tempfile.TemporaryDirectory() as parent, tempfile.TemporaryDirectory() as head:
            parent_root, head_root = Path(parent), Path(head)
            self.write_lanes(parent_root, [self.lane(0, 1, version=7)], pid=77)
            before = mysql_cost.read_wire(parent_root, 77)
            self.write_lanes(parent_root, [self.lane(0, 1, groups=[0, 2], rounds=3, query_ms=1, wait_ms=4, version=7)], pid=77)
            parent_cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(parent_root, 77), 2, 2)
            self.write_lanes(head_root, [self.lane(0, 1)], pid=78)
            before = mysql_cost.read_wire(head_root, 78)
            self.write_lanes(head_root, [self.lane(0, 1, groups=[0, 2], rounds=3, query_ms=1, wait_ms=4,
                                                   sets=[*widths, *wall, 1, 4_000_000, 8_000_000, 5, 1])], pid=78)
            head_cost = mysql_cost.wire_delta(before, mysql_cost.read_wire(head_root, 78), 2, 2)
        self.assertNotIn('sets', parent_cost)
        self.assertEqual((parent_cost['wait_ms'], parent_cost['commits']), (4, 2))
        sets = head_cost['sets']
        self.assertEqual(sets['widths'], widths)
        self.assertEqual(sets['wall_ms'][2], 2.0)
        self.assertEqual((sets['shared_waits'], sets['shared_wait_ms'], sets['shared_lane_ms']), (1, 4.0, 8.0))
        self.assertEqual((sets['page_joined'], sets['page_fallbacks']), (5, 1))
        self.assertEqual((head_cost['wait_ms'], head_cost['commits']), (4, 2))

    def test_missing_lane_file_is_rejected(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write_lanes(root, [self.lane(0, 3), self.lane(1, 3), self.lane(2, 3)])
            (root / '77.1.mysql').unlink()
            with self.assertRaisesRegex(ValueError, 'missing'):
                mysql_cost.read_wire(root, 77)

    def test_lane_file_must_be_v7_v8_or_v9_and_embed_its_own_index_and_the_lane_count(self):
        import struct
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cases = {
                'index': [self.lane(1, 2), self.lane(1, 2)],
                'count': [self.lane(0, 3), self.lane(1, 3)],
                'version': [struct.pack('=3099Q', 6, *([0] * 3098)), self.lane(1, 2)],
                'mixed versions': [self.lane(0, 2, version=7), self.lane(1, 2)],
            }
            for name, lanes in cases.items():
                with self.subTest(name), self.assertRaisesRegex(ValueError, 'Unexpected MySQL lane counters'):
                    self.write_lanes(root, lanes)
                    mysql_cost.read_wire(root, 77)

    def test_v6_single_file_still_decodes_as_flat_words_without_lane_fields(self):
        import struct
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            counts = [41, 401, 10, 6, 5, 2_000_000, 6, 3, 1] + [0] * 63
            reasons = [0] * 12 + [4, 0, 0, 3, 2, 1]
            (root / '77.mysql').write_bytes(struct.pack('=3099Q', 6, *([0] * 3098)))
            before = mysql_cost.read_wire(root, 77)
            (root / '77.mysql').write_bytes(struct.pack('=3099Q', 6, *counts, *reasons, *([0] * 3008)))
            after = mysql_cost.read_wire(root, 77)
            self.assertEqual(len(after), 3098)
            cost = mysql_cost.wire_delta(before, after, 5, 10)
            self.assertEqual((cost['commits'], cost['round_trips']), (10, 41))
            self.assertNotIn('lanes', cost)
            self.assertNotIn('wait_ms', cost)
            self.assertNotIn('hold_p50_us', cost)
