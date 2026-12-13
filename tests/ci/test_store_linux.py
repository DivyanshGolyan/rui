import contextlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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
                linux.revisions(head, base, '')
            linux.git('update-ref', 'refs/remotes/origin/topic', head)
            self.assertEqual(linux.revisions(head, base, ''), {'base': base, 'head': head})
            self.assertEqual(linux.revisions(head, '', 'admission'), {'head': head})
            for args in ((head, base, 'test'), (head, '', ' '), ('main', base, ''), (head, '--help', ''), (base, head, '')):
                with self.subTest(args=args), self.assertRaises(ValueError):
                    linux.revisions(*args)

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

    def test_mixed_requires_paired_mysql_metrics(self):
        for args in [('off', 'base', 'mixed'), ('0', '', 'mixed'), ('0', 'base', 'real')]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                linux.metrics_settings(*args)

    def mixed_run(self, calls):
        return {'engine': 'mysql', 'profile': 'mixed', 'agents': 1000, 'turns': None, 'calls': calls,
                'window': {'seconds': 90.0, 'calls': 9000, 'calls_per_s': 100.0}, 'loop_cpu_s': 1,
                'server': {'cpu_ms': 10, 'statements': 20}, 'commits': 1,
                'mysql_cost': {'round_trips': 30, 'sql_bytes': 40}}

    def test_mixed_requires_a_complete_window_and_live_counters(self):
        run = self.mixed_run(9000)
        linux.validate(run, 'mysql', workload='mixed')
        for change in ({'turns': 2}, {'agents': 999}, {'profile': 'bench'}, {'calls': 8999}, {'window': {}},
                       {'commits': 0}, {'loop_cpu_s': 0}, {'server': {'cpu_ms': 1, 'statements': 0}}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                linux.validate(run | change, 'mysql', workload='mixed')
        for change in ({'seconds': 89}, {'calls': 0}, {'calls': 1.5}, {'calls_per_s': 0}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                linux.validate(run | {'window': run['window'] | change}, 'mysql', workload='mixed')
        with self.assertRaises(ValueError):
            linux.validate(run, 'mysql', lost=1, workload='mixed')

    def test_mixed_reports_different_call_totals_without_gating(self):
        def measure(args, *, check, cwd):
            if args[0] == 'zig':
                return
            self.assertEqual(args[args.index('--profile') + 1], 'mixed')
            self.assertIn('--mysql-metrics-dir', args)
            run = self.mixed_run(9100 if cwd == 'base' else 9200)
            args[args.index('--out') + 1].write_text(json.dumps(run))

        with (tempfile.TemporaryDirectory() as root,
              mock.patch.object(linux.loop_cost, 'cpu_halves', return_value=({0}, {1})),
              mock.patch.object(linux.subprocess, 'run', side_effect=measure),
              mock.patch.object(linux.mysql_server, 'start_tls', return_value=(1234, 'ca')),
              mock.patch.object(linux, 'configure_mysql'),
              mock.patch.object(linux.loop_cost, 'Mysql') as server,
              mock.patch.object(linux.loop_cost, 'compare') as compare):
            server.return_value.sql.side_effect = ['1 1 1 1', '', 'lost 0', '', 'lost 0']
            compare.return_value = linux.loop_cost.Comparison(['timing report'], ['loop_ms_per_call'])
            settings = linux.metrics_settings('0', 'base', 'mixed')
            linux.benchmark({'base': 'base', 'head': 'head'}, Path(root), 'mysql', Path(root) / 'socket',
                            'test', settings, 'mixed')
            self.assertEqual((Path(root) / 'mysql.txt').read_text(), 'timing report\n')
            for side, calls in [('base', 9100), ('head', 9200)]:
                record = json.loads((Path(root) / f'mysql-{side}.json').read_text())
                self.assertEqual(record, self.mixed_run(calls) | settings)

    def test_metrics_require_a_pair_and_a_supported_added_rtt(self):
        for choice, base in [('0', ''), ('2', 'base'), ('', 'base')]:
            with self.subTest(choice=choice), self.assertRaisesRegex(ValueError, 'base SHA'):
                linux.metrics_settings(choice, base)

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
