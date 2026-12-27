import contextlib
import tempfile
import unittest
from pathlib import Path

import store_linux as linux


class StoreLinuxTest(unittest.TestCase):
    def test_dispatch_accepts_one_kind_of_work_and_only_repository_commits(self):
        with tempfile.TemporaryDirectory() as root, contextlib.chdir(root):
            linux.git('init', '-q', '-b', 'main')
            commit = ('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit',
                      '--no-gpg-sign', '--allow-empty', '-qm')
            linux.git(*commit, 'base')
            base = linux.git('rev-parse', 'HEAD')
            linux.git(*commit, 'head')
            head = linux.git('rev-parse', 'HEAD')
            with self.assertRaisesRegex(ValueError, 'repository branch'):
                linux.revisions(head, base, '', 'bench')
            linux.git('update-ref', 'refs/remotes/origin/topic', head)
            for workload in ('bench', *linux.mixed_workload.TIMED):
                with self.subTest(workload=workload):
                    self.assertEqual(linux.revisions(head, base, '', workload), {'base': base, 'head': head})
            with self.assertRaises(ValueError):
                linux.revisions(head, base, '', 'real')
            self.assertEqual(linux.revisions(head, '', 'admission', 'bench'), {'head': head})
            for workload in linux.mixed_workload.TIMED:
                with self.subTest(workload=workload), self.assertRaisesRegex(ValueError, 'base SHA'):
                    linux.revisions(head, '', 'admission', workload)
            for args in ((head, base, 'test'), (head, '', ' '), ('main', base, ''), (head, '--help', ''), (base, head, '')):
                with self.subTest(args=args), self.assertRaises(ValueError):
                    linux.revisions(*args, 'bench')

    def test_a_successful_build_is_not_evidence_of_live_conformance(self):
        with tempfile.TemporaryDirectory() as root:
            record = Path(root) / 'mysql.txt'
            for text in ('prepares=3', 'prepares=3 conformance=0'):
                record.write_text(text)
                with self.assertRaisesRegex(ValueError, 'no MySQL conformance'):
                    linux.check_record(record)
            record.write_text('prepares=3 conformance=1')
            linux.check_record(record)

    def test_comparison_requires_complete_work_and_nonzero_counters(self):
        sqlite = {'engine': 'sqlite', 'profile': 'bench', 'agents': 1000, 'turns': 2, 'calls': 8000, 'loop_cpu_s': 1}
        mysql = sqlite | {'engine': 'mysql', 'server': {'cpu_ms': 10, 'statements': 20}, 'commits': 1}
        linux.validate(sqlite, 'sqlite')
        linux.validate(mysql, 'mysql')
        for change in ({'calls': 7999}, {'engine': 'sqlite'}, {'profile': 'real'}, {'agents': 500, 'turns': 4},
                       {'loop_cpu_s': 0}, {'commits': 0}, {'server': {'cpu_ms': 0, 'statements': 20}},
                       {'server': {'cpu_ms': 10, 'statements': 0}}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                linux.validate(mysql | change, 'mysql')
        with self.assertRaisesRegex(ValueError, 'lost statement digests'):
            linux.validate(mysql, 'mysql', lost=1)

    def test_traces_require_mysql_metrics_but_untraced_mixed_workloads_do_not(self):
        for profile in ('mixed-trace', 'mixed-2x-trace'):
            self.assertEqual(linux.mixed_workload.PACE[profile], linux.mixed_workload.PACE[profile.removesuffix('-trace')])
        for profile in ('mixed-trace', 'mixed-2x-trace', 'isolated-trace'):
            with self.subTest(profile=profile), self.assertRaises(ValueError):
                linux.metrics_settings('off', 'base', profile)
        for profile in ('mixed', 'mixed-2x'):
            self.assertEqual(linux.metrics_settings('off', 'base', profile), {})
        with self.assertRaises(ValueError):
            linux.metrics_settings('0', '', 'mixed')

    def mixed_run(self, calls):
        return {'engine': 'mysql', 'profile': 'mixed', 'agents': 1000, 'turns': None, 'calls': calls,
                'window': {'seconds': 90.0, 'agents': 1000, 'calls': 9000, 'calls_per_s': 100.0,
                           'responses': {'answer': 2000, 'bash': 7000}, 'turnaround_ms': {'bash': {'n': 7000}}}, 'loop_cpu_s': 1,
                'server': {'cpu_ms': 10, 'statements': 20}, 'commits': 1,
                'mysql_cost': {'round_trips': 30, 'sql_bytes': 40}}

    def test_isolation_requires_one_session_and_only_no_delay_bash_turns(self):
        profile = linux.mixed_workload.ISOLATED
        run = self.mixed_run(9000) | {'profile': profile, 'agents': 1}
        window = run['window']
        window.update(agents=1, responses={'answer': 4500, 'bash': 4500}, turnaround_ms={'bash': {'n': 4500}})
        linux.validate(run, 'mysql', workload=profile)
        for change in ({'agents': 1000}, {'window': window | {'agents': 2}},
                       {'window': window | {'responses': {'answer': 9000}, 'turnaround_ms': {}}},
                       {'window': window | {'responses': {'answer': 4500, 'bash_wait': 4500},
                                             'turnaround_ms': {'bash_wait': {'n': 4500}}}}):
            with self.assertRaises(ValueError):
                linux.validate(run | change, 'mysql', workload=profile)

    def test_mixed_requires_a_complete_window_and_live_counters(self):
        run = self.mixed_run(9000)
        linux.validate(run, 'mysql', workload='mixed')
        for change in ({'turns': 2}, {'agents': 999}, {'profile': 'bench'}, {'calls': 8999}, {'window': {}},
                       {'commits': 0}, {'loop_cpu_s': 0}, {'server': {'cpu_ms': 1, 'statements': 0}}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                linux.validate(run | change, 'mysql', workload='mixed')
        for change in ({'seconds': 89}, {'calls': 0}, {'calls': 1.5}, {'calls_per_s': 0}, {'agents': 0},
                       {'calls_per_s': 99}, {'responses': {}}, {'turnaround_ms': {}}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                linux.validate(run | {'window': run['window'] | change}, 'mysql', workload='mixed')
        with self.assertRaises(ValueError):
            linux.validate(run, 'mysql', lost=1, workload='mixed')

    def test_load_curve_runs_validate_their_requested_agent_count(self):
        run = self.mixed_run(9000) | {'agents': 500}
        run['window']['agents'] = 500
        linux.validate(run, 'mysql', workload='mixed', agents=500)
        for agents in (None, 1000, 250):
            with self.subTest(agents=agents), self.assertRaises(ValueError):
                linux.validate(run, 'mysql', workload='mixed', agents=agents)

    def test_cross_connection_overlaps_account_for_excluded_samples(self):
        run = self.mixed_run(9000)
        run['window']['turnaround_ms']['bash']['n'] -= 1
        run['window']['flush_overlaps'] = {'bash': 1}
        linux.validate(run, 'mysql', workload='mixed')
        for incorrect in ({}, {'skill': 1}, {'bash': 2}):
            run['window']['flush_overlaps'] = incorrect
            with self.assertRaises(ValueError):
                linux.validate(run, 'mysql', workload='mixed')

    def test_accelerated_workload_accepts_different_verified_totals(self):
        for total in (9100, 9200):
            run = self.mixed_run(total) | {'profile': 'mixed-2x'}
            linux.validate(run, 'mysql', workload='mixed-2x')
            with self.assertRaises(ValueError):
                linux.validate(run, 'mysql', workload='mixed')

    def test_metrics_require_a_pair_and_a_supported_added_rtt(self):
        for choice, base in [('0', ''), ('2', 'base'), ('', 'base')]:
            with self.subTest(choice=choice), self.assertRaisesRegex(ValueError, 'base SHA'):
                linux.metrics_settings(choice, base)

    def test_ping_summary_reads_the_iputils_round_trip_line(self):
        output = ('PING 172.17.0.2 (172.17.0.2) 56(84) bytes of data.\n\n--- 172.17.0.2 ping statistics ---\n'
                  '20 packets transmitted, 20 received, 0% packet loss, time 3810ms\n'
                  'rtt min/avg/max/mdev = 0.031/0.045/0.160/0.008 ms\n')
        self.assertEqual(linux.ping_summary(output), {'min': 0.031, 'avg': 0.045, 'max': 0.16})
        with self.assertRaises(AttributeError):
            linux.ping_summary('20 packets transmitted, 0 received, 100% packet loss\n')

    def test_only_the_requested_root_delay_with_microsecond_rounding_is_accepted(self):
        root = {'kind': 'netem', 'root': True, 'options': {}}
        self.assertEqual(linux.verified_netem([root], 0), root)
        for delay, reported in ((500, 500), (500, 499), (1000, 1000)):
            state = root | {'options': {'delay': {'delay': reported / 1_000_000}}}
            self.assertEqual(linux.verified_netem([state], delay), state)
        for state in ([], [root], [root | {'root': False}], [root | {'kind': 'other'}],
                      [root | {'options': {'delay': {'delay': 0.000498}}}]):
            with self.subTest(state=state), self.assertRaisesRegex(ValueError, 'netem delay'):
                linux.verified_netem(state, 500)

    def test_metrics_directories_are_private_and_distinct(self):
        self.assertEqual(linux.metrics_settings('off', 'base'), {})
        with tempfile.TemporaryDirectory() as root:
            dirs = linux.metric_directories(Path(root) / 'socket', ('base', 'head'))
            self.assertNotEqual(dirs['base'], dirs['head'])
            for directory in dirs.values():
                self.assertTrue(Path(directory).is_absolute() and directory.endswith('/'))
                self.assertEqual(Path(directory).stat().st_mode & 0o777, 0o700)

    def test_bench_refuses_a_server_not_sized_like_production(self):
        self.assertIn('--innodb-buffer-pool-size=6G', linux.RDS_2_VCPU_8_GIB_SIZING)
        linux.check_buffer_pool('6442450944\n')
        for value in ('134217728', '100663296', '', '6442450944 6442450944'):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, '6 GiB'):
                linux.check_buffer_pool(value)
