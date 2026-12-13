import contextlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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

    def test_metrics_require_a_pair_and_a_supported_added_rtt(self):
        for choice, base in [('0', ''), ('2', 'base'), ('', 'base')]:
            with self.subTest(choice=choice), self.assertRaisesRegex(ValueError, 'base SHA'):
                linux.metrics_settings(choice, base)

    @patch.object(linux.os, 'readlink', return_value='net:[42]')
    @patch.object(linux.os, 'sched_getaffinity', create=True, return_value={4, 6})
    @patch.object(linux.subprocess, 'check_output')
    @patch.object(linux.subprocess, 'run')
    def test_only_container_egress_gets_the_verified_delay(self, run, output, affinity, readlink):
        inspect = '123 /run/docker/netns/mysql'
        state = {'kind': 'netem', 'root': True, 'options': {}}
        settings = {'mysql_cpus': [4, 6]}
        for delay, reported in ((0, 0), (500, 500), (500, 499), (1000, 1000)):
            if delay:
                state['options']['delay'] = {'delay': reported / 1_000_000}
            output.side_effect = [inspect, json.dumps([state])]
            linux.configure_mysql('db', settings | {'added_rtt_ms': delay / 1000})
            affinity.assert_called_with(123)
            command = run.call_args.args[0]
            self.assertTrue(run.call_args.kwargs['check'])
            self.assertIn('--net=/run/docker/netns/mysql', command)
            self.assertEqual(command[-8:], ['qdisc', 'add', 'dev', 'eth0', 'root', 'netem', 'delay', f'{delay}us'])
            self.assertEqual(output.call_args.args[0][:-5], command[:-8])
        state['options']['delay'] = {'delay': 0.000498}
        output.side_effect = [inspect, json.dumps([state])]
        with self.assertRaisesRegex(ValueError, 'netem delay'):
            linux.configure_mysql('db', settings | {'added_rtt_ms': 0.5})
        run.reset_mock()
        output.side_effect = [inspect]
        affinity.return_value = {0, 1}
        with self.assertRaisesRegex(ValueError, 'affinity'):
            linux.configure_mysql('db', settings)
        run.assert_not_called()

    @patch.object(linux.loop_cost, 'cpu_halves', return_value=({0, 2}, {4, 6}))
    @patch.object(linux.loop_cost, 'compare')
    @patch.object(linux.loop_cost, 'Mysql')
    @patch.object(linux.mysql_server, 'start_tls', return_value=('3306', 'ca'))
    @patch.object(linux, 'configure_mysql')
    @patch.object(linux.subprocess, 'run')
    def test_matched_driver_preserves_default_and_pairs_metrics_directories(self, run, configure, start, mysql, compare, halves):
        compare.return_value.regressed = False
        mysql.return_value.sql.side_effect = lambda sql: 'lost 0' if sql.startswith('SHOW') else '1 1 1 1'
        for choice in ('off', '0', '0.5', '1'):
            with self.subTest(choice=choice), tempfile.TemporaryDirectory() as root:
                settings = linux.metrics_settings(choice, 'base')
                results = Path(root).resolve() / 'results'
                prefixes = {}
                measured = []

                def invoke(args, cwd, check):
                    self.assertTrue(check)
                    if args[0] == 'zig':
                        if settings:
                            prefix = args[-1].removeprefix('-Dstore-metrics-prefix=')
                            self.assertTrue(Path(prefix).is_absolute() and prefix.endswith('/'))
                            self.assertEqual(Path(prefix).stat().st_mode & 0o777, 0o700)
                            self.assertNotIn(prefix, prefixes.values())
                            prefixes[cwd] = prefix
                        else:
                            self.assertEqual(args[-1], '-Doptimize=ReleaseSafe')
                        return
                    engine = args[args.index('--engine') + 1]
                    measured.append((engine, cwd))
                    data = dict(engine=engine, profile='bench', agents=1000, turns=2, calls=8000,
                                loop_cpu_s=1, server=dict(cpu_ms=1, statements=1), commits=1)
                    if settings:
                        self.assertEqual(args[-2:], ['--mysql-metrics-dir', prefixes[cwd]])
                        data['mysql_cost'] = dict(round_trips=3, sql_bytes=100)
                    else:
                        self.assertNotIn('--mysql-metrics-dir', args)
                    args[args.index('--out') + 1].write_text(json.dumps(data))

                run.side_effect = invoke
                refs = {'base': 'old', 'head': 'new'}
                trees = {side: results.parent / f'store-{side}' for side in refs}
                fixture = contextlib.nullcontext(results.parent / 'socket')
                with patch.object(linux, 'revisions', return_value=refs), patch.object(linux, 'git', return_value='driver'), \
                        patch.object(linux.mysql_server, 'fixture_socket', return_value=fixture):
                    linux.main('new', 'old', '', results, choice)
                revisions = json.loads((results / 'revisions.json').read_text())
                self.assertEqual(revisions, refs | {'driver': 'driver', 'filter': ''} | settings)
                engines = ['mysql'] if settings else ['sqlite', 'mysql']
                self.assertEqual(measured, [(engine, tree) for engine in engines for tree in trees.values()])
                if settings:
                    self.assertEqual(start.call_args.args[3:5], ('--cpuset-cpus', '4,6'))
                    configure.assert_called_with(start.call_args.args[0], settings)
                    for side in trees:
                        data = json.loads((results / f'mysql-{side}.json').read_text())
                        self.assertEqual(data['added_rtt_ms'], float(choice))
                        self.assertEqual(data['host_cpus'], [0, 2])
                        self.assertEqual(data['mysql_cpus'], [4, 6])
                        self.assertEqual(data['mysql_cost']['round_trips'], 3)
                else:
                    configure.assert_not_called()
                    self.assertNotIn('--cpuset-cpus', start.call_args.args)
