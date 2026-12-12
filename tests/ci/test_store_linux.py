import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import store_linux as linux

HEAD = '1' * 40
BASE = '2' * 40


class StoreLinuxTest(unittest.TestCase):
    def test_only_the_socket_directory_is_writable_by_mysql_even_when_a_run_fails(self):
        with patch.object(linux.subprocess, 'run') as process, patch.object(linux.mysql_server, 'docker') as docker, \
                patch.object(linux.mysql_server, 'wait_ready'), patch.object(linux.os, 'chmod'):
            docker.return_value.stdout = '127.0.0.1:1234'
            with self.assertRaisesRegex(RuntimeError, 'failed run'), linux.mysql_server.fixture_socket('db') as socket:
                _, ca = linux.mysql_server.start_tls('db', socket, 'pw')
                root = Path(socket).parent
                self.assertEqual(Path(ca).parent.parent, root)
                self.assertNotEqual(Path(ca).parent, Path(socket))
                command = docker.call_args_list[0].args
                self.assertIn(f'{socket}:/var/run/mysqld', command)
                self.assertIn(f'{Path(ca).parent}:/certs:ro', command)
                raise RuntimeError('failed run')
            self.assertFalse(root.exists())
            self.assertEqual(process.call_args.args[0], ['docker', 'rm', '--force', '--volumes', 'db'])

    def test_dispatch_accepts_one_kind_of_work_and_only_repository_commits(self):
        with patch.object(linux, 'git', side_effect=['origin/main', BASE, 'origin/topic', '', 'origin/topic', HEAD]):
            self.assertEqual(linux.revisions(HEAD, BASE, ''), {'base': BASE, 'head': HEAD})
            self.assertEqual(linux.revisions(HEAD, '', 'admission'), {'head': HEAD})
            for args in ((HEAD, BASE, 'test'), (HEAD, '', ' '), ('main', BASE, ''), (HEAD, '--help', ''),
                         (HEAD, '', 'not published'), (HEAD, BASE, '')):
                with self.subTest(args=args), self.assertRaises(ValueError):
                    linux.revisions(*args)

    def test_store_check_requires_live_conformance_after_a_successful_build(self):
        with tempfile.TemporaryDirectory() as root, patch.object(linux.mysql_server, 'start'), \
                patch.object(linux.mysql_server, 'wait_ready'), patch.object(linux.subprocess, 'run') as run:
            record = Path(root) / 'mysql.txt'
            for count in (0, 1):
                record.write_text(f'prepares=3 conformance={count}')
                args = (root, 'a specific case', Path(root), 'db', root, 'pw')
                if count:
                    linux.store_test(*args)
                else:
                    with self.assertRaises(ValueError):
                        linux.store_test(*args)
                self.assertIn('-Dtest-filter=a specific case', run.call_args.args[0])
                self.assertEqual(run.call_args.kwargs['env'][linux.live_engines.REQUIRE], 'sqlite,mysql')

    def test_both_builds_finish_before_the_first_measurement_and_digests_must_survive(self):
        events = []

        def run(args, *, cwd, check):
            if args[0] == 'zig':
                events.append(('build', cwd))
                return
            engine = args[args.index('--engine') + 1]
            events.append((engine, cwd))
            data = {'engine': engine, 'profile': 'bench', 'agents': 1000, 'turns': 2, 'calls': 8000,
                        'loop_cpu_s': 1, 'host_cpu_s': 2, 'elapsed_s': 100}
            if engine == 'mysql':
                data.update(server={'cpu_ms': 10, 'statements': 20, 'wait_ms': 30}, commits=1,
                            off_list={'statements': 1, 'cpu_ms': 1})
            Path(args[args.index('--out') + 1]).write_text(json.dumps(data))

        with tempfile.TemporaryDirectory() as root, patch.object(linux.loop_cost, 'cpu_halves'), \
                patch.object(linux.mysql_server, 'start_tls', return_value=('1234', 'ca')), \
                patch.object(linux.subprocess, 'run', side_effect=run), patch.object(linux.loop_cost.Mysql, 'sql') as sql:
            args = ({'base': 'old', 'head': 'new'}, Path(root), 'db', root, 'pw')
            sql.side_effect = ['1\t1\t1\t1', '', 'lost\t0', '', 'lost\t0']
            linux.benchmark(*args)
            self.assertEqual(events, [(phase, site) for phase in ('build', 'sqlite', 'mysql') for site in ('old', 'new')])
            self.assertIn('statements_per_call', (Path(root) / 'mysql.txt').read_text())
            sql.side_effect = ['1\t1\t1\t1', '', 'lost\t1']
            with self.assertRaisesRegex(ValueError, 'lost statement digests'):
                linux.benchmark(*args)
