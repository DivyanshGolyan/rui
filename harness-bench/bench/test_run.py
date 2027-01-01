import contextlib
import io
import json
import os
import shutil
import signal
import subprocess
import tempfile
import tracemalloc
import unittest
from pathlib import Path
from unittest import mock

from bench import __main__, box, climb, report, run, sample, verdict, workload
from bench.ledger import NS

BROKEN = '''import json, os, socket, subprocess, sys

config = json.load(open(sys.argv[-1]))
when, pidfile = sys.argv[1], sys.argv[2]
left = subprocess.Popen(['sleep', '600'], start_new_session=True, stdout=subprocess.DEVNULL)
open(pidfile, 'w').write(str(left.pid))
if when == 'before-ready':
    print('no such luck', file=sys.stderr)
    sys.exit(5)
server = socket.socket(socket.AF_UNIX)
server.bind(config['socket'])
server.listen()
print('{"type":"ready"}', flush=True)
conn, _ = server.accept()
for line in conn.makefile():
    message = json.loads(line)
    if message['type'] != 'open':
        sys.exit(7)
    conn.sendall((json.dumps({'type': 'opened', 'agent': message['agent']}) + '\\n').encode())
'''


def broken_harness(directory, when):
    directory.mkdir()
    (directory / 'adapter.py').write_text(BROKEN)
    (directory / 'manifest.json').write_text(json.dumps({
        'name': 'broken', 'embedded': True, 'profile': str(run.ROOT / 'loadgen/harness/null.json'),
        'version_command': ['echo', 'broken 1'],
        'adapter': ['python3', '{harness}/adapter.py', when, str(directory / 'left.pid')],
        'build': None, 'persistence': 'none', 'settings': []}))
    return str(directory)


class PiecesTest(unittest.TestCase):
    def test_placeholders_are_filled_or_named(self):
        self.assertEqual(run.fill(['{rui}', '--x={a}', '{"b":1}'], {'rui': '/r', 'a': ''}),
                         ['/r', '--x=', '{"b":1}'])
        with self.assertRaisesRegex(run.UsageError, '--set codex='):
            run.fill(['{codex}'], {})

    def test_the_harness_file_is_given_with_the_agents_directory(self):
        manifest = run.load_manifest('opencode')
        work = Path('/work')
        self.assertEqual(run.profile_args(manifest, work),
                         ['--harness', str(manifest['directory'] / 'harness.json'), '--work-dir', str(work)])

    def test_the_filesystem_is_the_deepest_mount_holding_the_path(self):
        mounts = ('20 1 8:1 / / rw - ext4 /dev/a rw\n'
                  '21 20 0:5 / /data rw shared:1 - btrfs /dev/b rw\n'
                  '22 21 0:6 / /data/fast rw - tmpfs tmpfs rw\n').encode()
        for path, kind in (('/var', 'ext4'), ('/data/x', 'btrfs'), ('/data/fast', 'tmpfs'), ('/database', 'ext4')):
            with self.subTest(path=path):
                self.assertEqual(run.filesystem(path, mounts), kind)

    def test_mount_names_preserve_literal_characters_and_component_boundaries(self):
        mounts = ('20 1 8:1 / / rw - ext4 /dev/a rw\n'
                  '23 21 8:2 / /café/測試\\040disk rw - xfs /dev/b rw\n'
                  '21 20 0:5 / /café rw - tmpfs tmpfs rw\n'
                  '22 20 0:6 / /a\\011b\\012c\\134040 rw - btrfs /dev/c rw\n'
                  '24 20 0:7 / /a\u00a0b\u2028c rw - ramfs ramfs rw\n').encode('utf-8')
        cases = (('/café/state', 'tmpfs'), ('/café/測試 disk/state', 'xfs'), ('/café/測試 disks', 'tmpfs'),
                 ('/café2', 'ext4'), ('/cafÃ©', 'ext4'), ('/a\tb\nc\\040', 'btrfs'), ('/a\tb\nc ', 'ext4'),
                 ('/a\u00a0b\u2028c/state', 'ramfs'))
        for path, kind in cases:
            with self.subTest(path=path):
                self.assertEqual(run.filesystem(path.encode('utf-8'), mounts), kind)

    def test_a_backslash_byte_inside_a_character_does_not_move_a_mount_to_its_sibling(self):
        mounts = (b'20 1 0:5 / /scratch rw - tmpfs tmpfs rw\n'
                  b'21 20 8:1 / /scratch/\x95\\134 rw - ext4 /dev/a rw\n')
        with mock.patch.object(run, 'Path') as proc, mock.patch.object(run, 'os', wraps=os) as system:
            proc.return_value.read_text.return_value = 'MemTotal: 8192 kB\n'
            proc.return_value.read_bytes.return_value = mounts
            for codec in ('shift_jis', 'gbk'):
                system.fsencode.side_effect = lambda path: os.fspath(path).encode(codec)
                system.fsdecode.side_effect = lambda data: data.decode(codec)
                name = b'\x95\\'.decode(codec)
                for suffix, kind in (('', 'ext4'), ('134', 'tmpfs')):
                    with self.subTest(codec=codec, suffix=suffix):
                        host = run.host_description(f'/scratch/{name}{suffix}/state')
                        self.assertEqual(host['state_filesystem'], kind)

    def test_a_directory_at_the_file_or_a_file_at_its_parent_scores_zero(self):
        for case in ('directory at file', 'file at parent'):
            with self.subTest(case), tempfile.TemporaryDirectory() as directory:
                work = Path(directory)
                agent = work / 'agent-0'
                agent.mkdir()
                if case == 'directory at file':
                    (agent / 'files/f0.txt').mkdir(parents=True)
                else:
                    (agent / 'files').touch()
                wrong, errors = run.check_files(work, [(0, 'files/f0.txt', b'planned')])
                result = run.concluded([{'agents': 1, 'outcome': 'pass'}], wrong, [1], errors)
                result.update(seed=climb.FIND_SEED, hold=False, levels_planned=[1])
                self.assertEqual(climb.score([result])['score'], 0)
                self.assertEqual((wrong, errors), (['agent-0/files/f0.txt'], []))
                self.assertIsNone(climb.next_run([result]))

    def test_checking_one_changed_file_needs_less_memory_than_its_call_history(self):
        count = 10_000
        edits = {(0, turn, 0): workload.PlannedEdit(turn + 1, 'files/f0.txt', str(turn))
                 for turn in range(0, count, 10)}
        with tempfile.TemporaryDirectory() as directory:
            ledger = Path(directory)
            (ledger / 'run.json').write_text(json.dumps({'status': 'ok', 'calls': count}))
            path = ledger / 'calls.ndjson'
            with path.open('w') as rows:
                for turn in reversed(range(count)):
                    kind = 'edit' if (0, turn, 0) in edits else 'read'
                    row = {'agent': 0, 'turn': turn, 'call': 0, 'kind': kind, 'proof': 'verified'}
                    print(json.dumps(row), file=rows)
            tracing = tracemalloc.is_tracing()
            if not tracing:
                tracemalloc.start()
            try:
                tracemalloc.reset_peak()
                before, _ = tracemalloc.get_traced_memory()
                _, latest, errors = run.ledger_edits(ledger, count, 1, edits)
                _, peak = tracemalloc.get_traced_memory()
            finally:
                if not tracing:
                    tracemalloc.stop()
            self.assertEqual(errors, [])
            self.assertLess(peak - before, path.stat().st_size)
            contents = {name: data for _, name, data in workload.files(1, 'edits', latest)}
            self.assertEqual(workload.first_line(contents['files/f0.txt']), str(count - 10))

    def test_shell_setup_counts_for_the_seal_but_not_the_planned_edit_position(self):
        setup = dict(agent=0, turn=0, call=0, kind='shell_open', history=True, proof='verified')
        history = dict(setup, call=1, kind=None, proof='none')
        read = dict(agent=0, turn=1, call=0, kind='read', proof='verified')
        edit = dict(read, call=1, kind='edit')

        def latest(*rows, sealed=None):
            edits = {(0, 1, 1): workload.PlannedEdit(3, 'file', 'after')}
            calls = run.call_rows(map(json.dumps, rows), 1, len(rows) if sealed is None else sealed)
            return workload.latest_edits(edits, calls)

        self.assertEqual(latest(setup, history, read), {})
        self.assertEqual(latest(edit, read, history, setup), {(0, 'file'): ((0, 1, 1), 'after')})
        with self.assertRaisesRegex(ValueError, 'missing planned edit'):
            latest(setup, history, read, read)
        with self.assertRaisesRegex(ValueError, 'found 3 calls'):
            latest(setup, history, read, sealed=2)

    def test_shell_setup_requires_one_verified_open_in_history(self):
        setup = dict(agent=0, turn=0, call=0, kind='shell_open', history=True, proof='verified')
        history = dict(setup, call=1, kind=None, proof='none')
        original = dict(history, call=0)
        ordinary = [original, dict(original, turn=1)]
        self.assertEqual(list(run.call_rows(map(json.dumps, ordinary), 1, 2)), ordinary)
        timed = dict(agent=0, turn=0, call=1, kind='edit', proof='verified')
        no_history = dict(agent=0, turn=0, call=0, kind='shell_open', proof='verified')
        for rows in ([setup, history, setup], [setup, history, history], [setup], [history],
                     [original, setup, history], [setup, history, original], [original, original],
                     [no_history, timed], [setup, timed], [dict(setup, history=False), timed],
                     [dict(setup, history=1), history], [setup, dict(history, proof='verified')],
                     [dict(setup, proof='unproven'), history], [dict(setup, cutoff=True), history],
                     [dict(setup, turn=1), history], [dict(setup, call=1), history],
                     [setup, dict(history, agent=1)]):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                list(run.call_rows(map(json.dumps, rows), 2, len(rows)))

    def test_only_the_planned_replacement_may_change_the_file(self):
        seed = 'edits'
        originals = dict(workload.agent_files(seed, 0))
        path = next(iter(originals))
        edits = {(0, 1, 0): workload.PlannedEdit(2, path, 'replacement')}
        calls = [{'agent': 0, 'turn': 1, 'call': 0, 'kind': 'edit', 'proof': 'verified'}]
        latest = workload.latest_edits(edits, calls)
        data = originals[path].replace(workload.first_line(originals[path]).encode(), b'replacement', 1)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            agent = work / 'agent-0'
            (agent / 'files').mkdir(parents=True)
            for name, original in originals.items():
                (agent / name).write_bytes(original)
            target = agent / path
            cases = (('complete', data), ('token', b'replacement'), ('line', b'replacement\n'),
                     ('no final newline', data[:-1]), ('changed body', data[:-2] + b'!\n'),
                     ('malformed', b'\xff'), ('missing', None))
            for name, contents in cases:
                with self.subTest(name):
                    if contents is None:
                        target.unlink()
                    else:
                        target.write_bytes(contents)
                    expected = workload.files(1, seed, latest)
                    wrong = [] if contents == data else [f'agent-0/{path}']
                    self.assertEqual(run.check_files(work, expected), (wrong, []))


class HoldWindowTest(unittest.TestCase):
    def test_only_a_hold_is_planned_for_fifteen_minutes(self):
        class Planned(Exception):
            pass

        for hold, timing, expected in ((True, None, (900, 900)), (False, None, (40, 300)),
                                       (True, {'window': 3, 'max_window': 3}, (3, 3))):
            with self.subTest(hold=hold, timing=timing), \
                    mock.patch.object(run, 'load_manifest', side_effect=Planned), \
                    mock.patch.object(run, 'check_rollup'), \
                    mock.patch.object(workload, 'plan', wraps=workload.plan) as plan, self.assertRaises(Planned):
                run.run('null', [2], 'round-1-a', 'none', '/nonexistent', timing=timing, hold=hold)
            header = workload.plan(*plan.call_args.args, **plan.call_args.kwargs)[0]
            self.assertEqual((header['window_ns'] // NS, header['max_window_ns'] // NS), expected)


class RollupTest(unittest.TestCase):
    def test_a_kernel_that_cannot_tell_own_memory_apart_is_refused(self):
        head = '00400000-7ffd0000 ---p 00000000 00:00 0    [rollup]\nPss: 5 kB\n'
        run.check_rollup(f'{head}Pss_Anon: 2 kB\nPss_Shmem: 0 kB\n')
        for text, named in ((f'{head}Pss_Shmem: 0 kB\n', 'lacks Pss_Anon;'),
                            (f'{head}Pss_Anon: 2 kB\n', 'lacks Pss_Shmem;'), (None, 'is missing')):
            with self.subTest(named), self.assertRaisesRegex(run.UsageError, named):
                run.check_rollup(text)


class LevelRatesTest(unittest.TestCase):
    def test_counters_use_the_sample_interval_and_calls_use_the_model_window(self):
        def sample_at(second, adapter, harness, commands, writes):
            return {'t_ns': second * NS, 'io_write_bytes': writes,
                    'cpu_s': {'adapter': adapter, 'harness': harness, 'commands': commands}}

        begin = sample_at(10, 1, 2, 3, 100)
        cases = (
            ('matching', 8, sample_at(14, 2, 6, 6, 900), 4, 2, 200,
             {'adapter': 125, 'harness': 500, 'commands': 375, 'total': 1000}),
            ('delayed', 8, sample_at(18, 2, 6, 6, 900), 8, 1, 100,
             {'adapter': 62.5, 'harness': 250, 'commands': 187.5, 'total': 500}),
            ('no calls, idle', 0, sample_at(14, 1, 2, 3, 100), 4, 0, 0, None),
            ('no calls, busy', 0, sample_at(14, 1, 18, 3, 900), 4, 4, 200, None),
            ('no elapsed time', 8, begin, 0, None, None, None),
            ('missing end sample', 8, None, None, None, None, None),
        )
        for name, calls, end, interval, vcpus, writes, per_call in cases:
            with self.subTest(name):
                measured = {'begin_ns': 20 * NS, 'end_ns': 24 * NS, 'calls': calls}
                rates = run.level_rates(measured, begin, end)
                self.assertEqual((rates['window_s'], rates['calls_per_s']), (4, calls / 4))
                self.assertEqual(rates['counter_interval_s'], interval)
                self.assertEqual(rates['vcpus_used'], vcpus)
                self.assertEqual(rates['vcpus_by_group'] and sum(rates['vcpus_by_group'].values()), vcpus)
                self.assertEqual(rates['disk_write_bytes_per_s'], writes)
                self.assertEqual(rates['cpu_ms_per_call'], per_call)


class MemoryTest(unittest.TestCase):
    def test_sums_are_peaks_of_one_sample_and_the_harness_excludes_its_client_and_commands(self):
        def row(adapter, harness, commands):
            return {'memory_current': 5000, 'memory_peak': 9000,
                    'own_bytes_by_group': {'adapter': adapter, 'harness': harness, 'commands': commands}}

        cases = (
            ('no samples', False, [], (0, 0, 0, 0)),
            ('commands and cache are not the harness', False, [row(10, 30, 700)], (9000, 740, 30, 15)),
            ('peaks of different samples are not added', False, [row(50, 1, 0), row(1, 60, 0), row(1, 1, 500)],
             (9000, 502, 60, 30)),
            ('a harness not yet started holds nothing', False, [row(50, 0, 0), row(40, 0, 500)], (9000, 540, 0, 0)),
            ('an embedded harness is its client', True, [row(50, 0, 0), row(40, 0, 500)], (9000, 540, 50, 25)),
            ('and any process it keeps', True, [row(50, 1, 0), row(1, 40, 0)], (9000, 51, 51, 25)),
        )
        for name, embedded, rows, expected in cases:
            with self.subTest(name):
                found = run.memory_of(rows, 2, embedded, 0)
                self.assertEqual(tuple(found[key] for key in
                                       ('peak_bytes', 'own_bytes', 'harness_bytes', 'per_agent_bytes')), expected)


class Stub:
    oom_kills = 0

    def send(self, **message):
        pass

    def sample(self, label):
        pass

    def wait(self, timeout):
        return 0


class DrainTest(unittest.TestCase):
    def test_only_a_harness_fault_during_drain_or_seal_fails_the_last_level(self):
        def said(kind, **fields):
            return 'loadgen', {'type': kind, **fields}

        exited, died = ('loadgen', None), ('adapter-exit', 7)
        drained = said('drained')
        invalid, failed = ('invalid', None, None), ('fail', 3, 'correct')
        cases = (
            ('generator exits in drain', [exited], 0, invalid),
            ('generator exits in seal', [drained, exited], 0, invalid),
            ('bad ledger', [drained, said('failed', phase='ledger')], 0, invalid),
            ('the adapter sees the generator exit first', [died, exited], 0, invalid),
            ('the adapter sees a bad ledger first', [died, said('failed', phase='ledger')], 0, invalid),
            ('adapter exits in drain', [died, said('failed', phase='runner')], 0, failed),
            ('turns never end', [said('failed', phase='drain')], 0, failed),
            ('out of memory as the generator exits', [exited], 1, ('fail', 3, 'memory')),
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'adapter.pid').write_text('1')
            for name, events, kills, expected in cases:
                with self.subTest(name):
                    session = run.Run('none', root, root, {'agents': 3, 'drain_ns': 0}, {}, {}, None)
                    session.loadgen = session.adapter = session.sampler = Stub()
                    for event in events:
                        session.events.put(event)
                    levels = [{'agents': agents, 'outcome': 'pass', 'failed': [], 'reasons': []}
                              for agents in (2, 3)]
                    _, fault = run.attempt(session.finish)
                    levels[-1] = verdict.settle(levels[-1], fault, run.Measurement(kills), session.adapter_code)
                    result = run.concluded(levels, [], [2, 3])
                    self.assertEqual((result['outcome'], result['broke_at'], result['broke_rule']), expected)


class FailingSampler(Stub):
    def __init__(self, mark, oom_kills):
        self.mark, self.kills, self.rows, self.failed = mark, oom_kills, [], False

    def sample(self, label):
        self.failed = self.failed or label == self.mark
        if self.failed:
            self.oom_kills = self.kills
            raise sample.Failed('sampling failed')

    def timing_started(self):
        pass

    def stop(self):
        self.oom_kills = self.kills
        if self.mark == 'joined':
            return 'sampling failed'


class SamplingTest(unittest.TestCase):
    def setUp(self):
        LevelsTest.setUp(self)

    def test_a_reading_that_fails_makes_the_run_invalid_unless_the_kernel_killed_for_memory(self):
        lost = 'turn: level 0 turn lost'
        cases = (
            ('while a level plays and again at its closing sample', OK, 'begin', ['sampling failed']),
            ('at the closing sample after a harness failure', [{'die': 'failed'}], 'broke', [lost, 'sampling failed']),
            ('in drain after a passed level', OK, 'drained', ['sampling failed']),
            ('after the last foreground sample', OK, 'joined', ['sampling failed']),
        )
        for name, level, mark, reasons in cases:
            for kills in (0, 1):
                with self.subTest(name, kills=kills):
                    shutil.rmtree(self.root / 'out', ignore_errors=True)
                    sampler = FailingSampler(mark, kills)
                    with mock.patch.object(sample, 'Sampler', lambda *args: sampler), \
                            mock.patch.object(run, 'SETTLE_EXIT_S', 0):
                        result = LevelsTest.played(self, [level])
                    expected = ('invalid', None, reasons)
                    if kills:
                        expected = ('fail', 'memory', [*reasons, 'the kernel killed 1 process(es) for memory'])
                    self.assertEqual((result['outcome'], result['broke_rule'], result['reasons']), expected)

    def test_a_kill_confirmed_before_close_survives_a_later_sampler_failure(self):
        with mock.patch.object(sample, 'Sampler', return_value=FailingSampler('joined', 0)), \
                mock.patch.object(run.Run, 'oom_kills', side_effect=[1, 0]), mock.patch.object(run, 'SETTLE_EXIT_S', 0):
            result = LevelsTest.played(self, [[{'die': 'failed'}]])
        self.assertEqual((result['outcome'], result['broke_rule']), ('fail', 'memory'))
        self.assertCountEqual(result['reasons'], ['turn: level 0 turn lost', 'sampling failed',
                                                   'the kernel killed 1 process(es) for memory'])


class AdmissionTest(unittest.TestCase):
    def test_official_runs_refuse_the_state_mount_before_building(self):
        class Accepted(Exception):
            pass

        root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='a b\tc\nd\\e'))).resolve()
        (root / 'smaps_rollup').write_text('rollup\nPss_Anon: 0 kB\nPss_Shmem: 0 kB\n')
        (root / 'cpuinfo').write_text('')
        (root / 'meminfo').write_text('MemTotal: 8192 kB\n')
        mounts = ('20 1 8:1 / / rw - ext4 /dev/a rw\n'
                  '21 20 0:5 / %(root)s/café rw - tmpfs tmpfs rw\n'
                  '22 20 0:6 / %(root)s/測試 rw - btrfs /dev/b rw\n'
                  '23 20 0:7 / %(root)s/cache\\040dir rw - tmpfs tmpfs rw\n'
                  '24 20 0:8 / %(root)s/a\rb rw - ramfs ramfs rw\n').encode('utf-8')
        (root / 'mountinfo').write_bytes(mounts % {b'root': run.mount_field(os.fsencode(root))})

        def fixture(name):
            path = Path(name)
            return root / path.name if path.is_relative_to('/proc') else path

        cases = (('café', 'tmpfs'), ('測試', 'btrfs'), ('cache dir', 'tmpfs'), ('a\rb', 'ramfs'), ('café2', None))
        with mock.patch.object(run, 'Path', fixture), mock.patch.object(run, 'programs', side_effect=Accepted):
            for name, kind in cases:
                verdict = self.assertRaisesRegex(run.UsageError, f'on {kind}') if kind else self.assertRaises(Accepted)
                with self.subTest(name=name), verdict:
                    state_root = root / os.fsdecode(name.encode('utf-8')) / 'state'
                    run.run('null', [2], 'round-1-a', 'slurm', root / 'out', state_root=state_root)

    def test_the_adapter_must_be_in_a_group_known_to_exclude_the_generator_and_runner(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        group = root / 'group'
        (group / 'child').mkdir(parents=True)
        adapter, generator = 700001, 700002
        (root / 'adapter.pid').write_text(str(adapter))
        limits = box.Limits(box.DEFAULT_SIZE.memory_bytes, 0, (0, 1, 2, 3), ((0, 1), (2, 3)))
        read = Path.read_text

        def reading(path):
            if path == Path(f'/proc/{adapter}/cgroup'):
                return '0::/group'
            if path == group / 'child/cgroup.procs' and denied:
                raise PermissionError('membership denied')
            return read(path)

        cases = (('', str(adapter), False, True), (str(adapter), str(generator), False, False),
                 (str(adapter), str(os.getpid()), False, False), (str(adapter), str(generator), True, False),
                 ('', '', False, False))
        for parent, child, denied, accepted in cases:
            with self.subTest(parent=parent, child=child, denied=denied), mock.patch.object(Path, 'read_text', reading), \
                    mock.patch.object(box, 'read_limits', return_value=(group, limits)), \
                    mock.patch.object(box, 'set_affinity'), mock.patch.object(sample, 'Sampler'):
                (group / 'cgroup.procs').write_text(parent)
                (group / 'child/cgroup.procs').write_text(child)
                session = run.Run('slurm', root, root, {'agents': 1}, {}, {}, None)
                session.allowed = set(range(6))
                session.loadgen = mock.Mock()
                session.loadgen.proc.pid = generator
                _, fault = run.attempt(session.enter_box)
                self.assertEqual(fault and fault[0], None if accepted else 'invalid')
                self.assertEqual(session.sampler is not None, accepted)
                if denied:
                    self.assertIn('membership denied', fault[1])


class ScopeTest(unittest.TestCase):
    def setUp(self):
        LevelsTest.setUp(self)
        self.group = self.root / 'scope'
        self.group.mkdir()
        (self.group / 'cgroup.procs').write_text('')

    def played(self, systemctl, sampler):
        def admit(session):
            session.unit = 'fixture.scope'
            session.group = self.group
            session.sampler = sampler
            self.socket = Path(session.socket_dir)

        allowed = os.sched_getaffinity(0)
        with mock.patch.object(run.Run, 'enter_box', admit), mock.patch.object(run, 'SETTLE_EXIT_S', 0), \
                mock.patch.object(box, 'subprocess', mock.Mock(run=systemctl)), \
                mock.patch.object(os, 'sched_setaffinity') as restore:
            LevelsTest.played(self, [OK])
        restore.assert_called_once_with(0, allowed)
        self.assertFalse(self.socket.exists())
        return json.loads((self.root / 'out/result.json').read_text())

    def test_a_kill_visible_only_after_join_and_before_stop_survives_a_drain_failure(self):
        result = 'success'

        def joined():
            nonlocal result
            result = 'oom-kill'
            return 'sampling failed'

        def systemctl(argv, **options):
            nonlocal result
            if argv[1] in ('stop', 'reset-failed'):
                result = 'success'
            output = result if '--value' in argv else f'LoadState=loaded\nResult={result}\n'
            return subprocess.CompletedProcess(argv, 0, output, '')

        sampler = FailingSampler('drained', 0)
        sampler.stop = joined
        answer = self.played(systemctl, sampler)
        self.assertEqual((answer['outcome'], answer['broke_rule']), ('fail', 'memory'))
        self.assertEqual(answer['drain_error'], 'sampling failed')
        self.assertEqual(answer['levels'][-1]['memory']['oom_kills'], 1)
        self.assertEqual(answer['levels'][-1]['sensitivity'], {'delay_s': {'0.5': False, '1.0': False, '2.0': False}})
        self.assertEqual(answer['reasons'], ['sampling failed', 'the kernel killed 1 process(es) for memory'])

    def test_a_removed_scope_is_harmless_but_a_failed_result_lookup_cannot_verify_a_pass(self):
        for status, output, expected in ((0, 'LoadState=not-found\n', 'pass'), (1, '', 'invalid'),
                                         (0, 'LoadState=loaded\n', 'invalid'),
                                         (0, 'LoadState=error\nResult=success\n', 'invalid')):
            with self.subTest(output=output):
                shutil.rmtree(self.root / 'out', ignore_errors=True)

                def systemctl(argv, **options):
                    if argv[1] == 'show':
                        return subprocess.CompletedProcess(argv, status, output, 'lookup denied' if status else '')
                    if 'not-found' in output:
                        return subprocess.CompletedProcess(argv, 1, '', 'Unit fixture.scope not loaded.')
                    return subprocess.CompletedProcess(argv, 0, '', '')

                answer = self.played(systemctl, FailingSampler(None, 0))
                self.assertEqual(answer['outcome'], expected)
                if expected == 'invalid':
                    self.assertEqual(answer['levels'][-1]['sensitivity'], {})
                self.assertFalse(answer.get('cleanup_errors'))
                if status:
                    self.assertIn('lookup denied', str(answer['reasons']))

    def test_independent_cleanup_failures_are_reported_together_without_changing_the_verdict(self):
        def systemctl(argv, **options):
            if argv[1] == 'stop':
                raise subprocess.TimeoutExpired(argv, options['timeout'])
            if argv[1] == 'reset-failed':
                return subprocess.CompletedProcess(argv, 1, '', 'reset denied')
            return subprocess.CompletedProcess(argv, 0, 'LoadState=loaded\nResult=success\n', '')

        (self.group / 'cgroup.procs').unlink()
        for mark, kills, outcome in ((None, 0, 'pass'), ('joined', 1, 'fail')):
            with self.subTest(outcome=outcome):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                answer = self.played(systemctl, FailingSampler(mark, kills))
                self.assertEqual(answer['outcome'], outcome)
                if kills:
                    self.assertEqual(answer['broke_rule'], 'memory')
                    self.assertIn('sampling failed', answer['reasons'])
                errors = answer['cleanup_errors']
                self.assertEqual(len(errors), 3)
                for detail in ('cgroup.procs', 'stop', 'reset denied'):
                    self.assertIn(detail, str(errors))
                    self.assertIn(detail, report.run_line(answer, box.DEFAULT_SIZE))


class ReadyTimeoutTest(unittest.TestCase):
    def test_an_exit_whose_stdout_a_descendant_holds_is_known_before_the_timeout_is_judged(self):
        adapter = '''import subprocess, sys
left = subprocess.Popen(['sleep', '600'], start_new_session=True)
open(sys.argv[1], 'w').write(str(left.pid))
if sys.argv[2:]:
    print(sys.argv[2], flush=True)
sys.exit(5)
'''
        for name, sent in (('no ready', []), ('ready sent', ['{"type":"ready"}'])):
            with self.subTest(name), tempfile.TemporaryDirectory() as directory, \
                    mock.patch.object(run, 'SETTLE_EXIT_S', 2):
                root = Path(directory)
                (root / 'adapter.pid').write_text('1')
                session = run.Run('none', root, root, {'agents': 1}, {}, {}, None)
                session.loadgen = Stub()
                session.adapter = run.Child('adapter', ['python3', '-c', adapter, str(root / 'left.pid'), *sent],
                                            session.events, root / 'adapter.log', root, watch_exit=True)
                session.adapter.proc.wait()
                try:
                    if sent:
                        self.assertEqual(session.expect('ready', 0.5), {'type': 'ready'})
                    else:
                        with self.assertRaisesRegex(run.Invalid, 'exited with code 5'):
                            session.expect('ready', 0.5)
                        self.assertTrue(session.exited_before_ready)
                finally:
                    os.kill(int((root / 'left.pid').read_text()), signal.SIGKILL)
                    session.adapter.stop()


class LateKillTest(unittest.TestCase):
    def test_a_kill_reported_late_replaces_only_a_broken_or_invalid_answer(self):
        cases = (
            ('lost reply and a kill', 'fail', ['correct'], 1, ('fail', ['memory'])),
            ('invalid and a kill', 'invalid', [], 1, ('fail', ['memory'])),
            ('slow and a kill', 'fail', ['delay'], 1, ('fail', ['delay'])),
            ('passed and a kill', 'pass', [], 1, ('fail', ['memory'])),
            ('lost reply without a kill', 'fail', ['correct'], 0, ('fail', ['correct'])),
        )
        for name, outcome, failed, kills, expected in cases:
            with self.subTest(name):
                level = {'agents': 2, 'outcome': outcome, 'failed': failed, 'reasons': ['why']}
                level = verdict.settle(level, None, run.Measurement(kills), None)
                self.assertEqual((level['outcome'], level['failed']), expected)
                self.assertEqual('why' in level['reasons'], outcome != 'pass')

    def test_a_lookup_error_preserves_the_rule_that_already_failed(self):
        for rule in ('correct', 'delay', 'memory'):
            with self.subTest(rule):
                level = {'outcome': 'fail', 'failed': [rule], 'reasons': ['why']}
                observed = run.Measurement(0, lookup_error='lookup denied')
                level = verdict.settle(level, None, observed, None)
                self.assertEqual((level['outcome'], level['failed']), ('fail', [rule]))
                self.assertEqual(level['reasons'], ['why', 'lookup denied'])

    def test_a_missing_slurm_log_is_optional_but_an_unreadable_one_is_a_failed_lookup(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        session = run.Run('slurm', root, root, {'agents': 1}, {}, {}, None)
        self.assertEqual(session.oom_kills(), 0)
        with mock.patch.object(Path, 'stat', side_effect=PermissionError), \
                mock.patch.object(Path, 'read_text', side_effect=PermissionError), self.assertRaises(PermissionError):
            session.oom_kills()

    def test_only_slurm_lines_report_a_kill(self):
        cases = (
            ('[2026-12-22T07:52:54.875] error: Detected 2 oom_kill events in StepId=821.0. '
             'Some of the step tasks have been OOM Killed.', True),
            ('srun: error: gossypium: task 0: Out Of Memory', True),
            ('Error: tool said out of memory, expecting an oom_kill event', False),
        )
        for line, expected in cases:
            with self.subTest(line):
                self.assertEqual(run.slurm_oom(f'started\n{line}\n'), expected)


STAND_IN = '''#!/usr/bin/env python3
import json, socket, sys
from pathlib import Path

args = dict(zip(sys.argv[2::2], sys.argv[3::2]))
plan, out = Path(args['--plan']), Path(args['--out'])
header = json.loads((plan / 'plan.json').read_text())
script = json.loads((Path(__file__).parent / 'script.json').read_text())
(out / 'levels').mkdir(parents=True)
NS = 10 ** 9


def say(**message):
    print(json.dumps(message), flush=True)


def fail(reason):
    (out / 'run.json').write_text(json.dumps({'status': 'failed'}))
    say(type='failed', phase='turn', level=level, reason=reason)
    sys.exit(1)


def measure():
    attempt = script['levels'][level][min(tries, len(script['levels'][level]) - 1)]
    begin = (level * 10 + tries + 1) * 100 * NS
    say(type='measuring', level=level, begin_ns=begin)
    if attempt.get('die') == 'failed':
        fail('turn lost')
    if attempt.get('die') == 'adapter':
        users.sendall(b'{"type":"die"}\\n')
        sys.stdin.readline()
        fail('aborted')
    agents = header['levels'][level]
    calls = attempt.get('calls', agents)
    slow = attempt.get('delay_s', 0)
    rows = [{'agent': agent, 'turn': 0, 'call': 0, 'kind': 'shell', 'sleep_ns': 0, 'sent_ns': begin + NS,
             'next_ns': begin + NS + int(slow * NS)} for agent in range(calls)]
    if not calls:
        rows = [{'agent': 0, 'kind': 'message', 'sleep_ns': 0, 'sent_ns': begin + 40 * NS - int(slow * NS)}]
    name = f'levels/{level}-{tries}.ndjson'
    contents = attempt.get('contents', ''.join(json.dumps(row) + '\\n' for row in rows))
    if contents is not None:
        (out / name).write_text(contents)
    health = {'verdict': 'valid', 'reasons': []}
    if attempt.get('late'):
        health = {'verdict': 'invalid', 'reasons': ['frame late']}
    say(type='measured', level=level, agents=agents, begin_ns=begin, end_ns=begin + 40 * NS,
        calls=calls, ideal_calls=100, rows=name, health=health, stopped_early=attempt.get('stopped_early', False))


say(type='listening', url='https://127.0.0.1:1', ca_file='/dev/null', **script.get('listening', {'version': 2}))
users = socket.socket(socket.AF_UNIX)
level = tries = 0
for line in sys.stdin:
    message = json.loads(line)
    kind = message['type']
    if kind == 'attach':
        users.connect(message['users']['socket'])
        say(type='prepared')
        continue
    if kind in ('next', 'repeat'):
        level, tries = level + (kind == 'next'), tries + 1 if kind == 'repeat' else 0
    if kind in ('go', 'next'):
        say(type='level', level=level, agents=header['levels'][level])
    if kind in ('go', 'next', 'repeat'):
        measure()
    if kind == 'stop':
        if script.get('stuck'):
            fail('turns never ended')
        say(type='drained', at_ns=1)
    if kind == 'seal':
        steps = [json.loads(row) for row in (plan / 'steps.ndjson').read_text().splitlines()]
        edit = next(row for row in steps if row['action'] and row['action']['kind'] == 'edit')
        claimed = [{'agent': edit['agent'], 'turn': edit['turn'], 'call': edit['call'], 'kind': 'edit',
                    'proof': 'verified'}] if script.get('edit') else []
        if script.get('edit') == 'applied':
            action = edit['action']
            target = Path(args['--work-dir']) / f"agent-{edit['agent']}" / action['path']
            target.write_bytes(target.read_bytes().replace(action['old'].encode(), action['new'].encode(), 1))
        contents = script.get('calls_file', ''.join(json.dumps(row) + '\\n' for row in claimed))
        if contents is not None:
            (out / 'calls.ndjson').write_text(contents)
        seal = {'status': 'ok', 'calls': len(claimed)}
        record = script.get('record', seal)
        if record is not None:
            (out / 'run.json').write_text(json.dumps(record))
        users.sendall((json.dumps({'type': script.get('close', 'close')}) + '\\n').encode())
        say(**script.get('receipt', {'type': 'finished', **seal}))
        sys.exit(script.get('exit', 0))
'''

IDLE = '''import json, socket, sys

config = json.load(open(sys.argv[-1]))
server = socket.socket(socket.AF_UNIX)
server.bind(config['socket'])
server.listen()
print('{"type":"ready"}', flush=True)
conn, _ = server.accept()
for line in conn.makefile():
    sys.exit(7 if json.loads(line)['type'] == 'die' else 0)
'''

OK = [{}]


class LevelsTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / 'bin').mkdir()
        (self.root / 'bin/loadgen').write_text(STAND_IN)
        (self.root / 'bin/loadgen').chmod(0o755)
        harness = self.root / 'idle'
        harness.mkdir()
        (harness / 'adapter.py').write_text(IDLE)
        (harness / 'manifest.json').write_text(json.dumps({
            'name': 'idle', 'embedded': True, 'profile': str(run.ROOT / 'loadgen/harness/null.json'),
            'version_command': ['echo', 'idle 1'], 'adapter': ['python3', '{harness}/adapter.py'],
            'build': None, 'persistence': 'none', 'settings': []}))
        self.harness = str(harness)

    def played(self, levels, **script):
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': levels, **script}))
        said = []
        result = run.run(self.harness, [2, 3, 4][:len(levels)], 'round-1-a', 'none', self.root / 'out',
                         bin_dir=self.root / 'bin', say=said.append)
        reached = result['levels']
        last = len(reached) - 1
        self.assertEqual(said[:last], reached[:last])
        self.assertEqual(said[last]['level'], last)
        self.assertEqual(said[-1], reached[-1])
        self.assertEqual(len(said), len(reached) + (said[last] != reached[-1]))
        return result

    def test_a_generator_with_another_ledger_version_is_refused_before_the_harness_starts(self):
        for name, listening in (('legacy', {}), ('older', {'version': 1})):
            with self.subTest(name):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                with self.assertRaisesRegex(run.UsageError, f'{self.root}/bin/loadgen writes ledger version .*delete it'):
                    self.played([OK], listening=listening)
                self.assertFalse((self.root / 'out/adapter.log').exists())
                self.assertFalse((self.root / 'out/result.json').exists())

    def test_every_level_passes_and_the_files_are_checked(self):
        result = self.played([OK, OK, OK])
        self.assertEqual((result['outcome'], result['passed'], result['broke_at'], result['files_checked']),
                         ('pass', 4, None, True))
        self.assertEqual([level['agents'] for level in result['levels']], [2, 3, 4])
        level = result['levels'][0]
        self.assertGreater(level['memory']['peak_bytes'], 0)
        self.assertEqual(set(level['memory']['own_bytes_by_group']), {'adapter', 'harness', 'commands'})
        self.assertIn('total', level['cpu_ms_per_call'])
        self.assertFalse((self.root / 'out/state').exists())

    def test_the_first_failing_level_ends_the_run(self):
        result = self.played([OK, [{'delay_s': 3}], OK])
        self.assertEqual((result['outcome'], result['passed'], result['broke_at'], result['broke_rule']),
                         ('fail', 2, 3, 'delay'))
        self.assertEqual((len(result['levels']), result['files_checked'], result['adapter_exit']), (2, True, 0))

    def test_measurement_rows_must_account_for_the_replies_sent_in_the_window(self):
        answer = {'agent': 0, 'kind': None, 'sleep_ns': 0, 'sent_ns': 100 * NS, 'next_ns': 100 * NS}
        cases = (
            ('missing', 1, None),
            ('missing even when idle', 0, None),
            ('empty', 1, ''),
            ('truncated', 1, '{"agent":'),
            ('not a row', 0, 'null'),
            ('missing step fields', 1, json.dumps({'agent': 0, 'sent_ns': 100 * NS})),
            ('invalid timing', 1, json.dumps(dict(answer, next_ns='late'))),
            ('too few replies', 2, json.dumps(answer)),
            ('too many replies', 0, json.dumps(answer)),
            ('message', 1, json.dumps(dict(answer, kind='message'))),
            ('reply before the window', 1, json.dumps(dict(answer, sent_ns=100 * NS - 1))),
        )
        for name, calls, contents in cases:
            with self.subTest(name):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                result = self.played([[{'calls': calls, 'contents': contents}]])
                self.assertEqual((result['outcome'], result['invalid_at'], result['broke_rule']), ('invalid', 2, None))

    def test_only_tool_calls_can_claim_a_planned_pause(self):
        cases = (
            ('message', 0, 2 * NS, 'invalid', None, None),
            (None, 1, 2 * NS, 'invalid', None, None),
            ('', 1, 2 * NS, 'invalid', None, None),
            ('message', 0, 0, 'fail', 'delay', 2),
            (None, 1, 0, 'fail', 'delay', 2),
            ('shell', 1, 1_750_000_000, 'pass', None, .25),
        )
        for kind, calls, sleep, outcome, rule, delay in cases:
            with self.subTest(kind=kind, sleep_ns=sleep):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                row = {'agent': 0, 'kind': kind, 'sleep_ns': sleep, 'sent_ns': 138 * NS}
                result = self.played([[{'calls': calls, 'contents': json.dumps(row)}]])
                self.assertEqual((result['outcome'], result['broke_rule']), (outcome, rule))
                if delay is not None:
                    self.assertEqual(result['levels'][0]['delay_s']['p99'], delay)

    def test_zero_calls_still_counts_the_delay_of_a_pending_message(self):
        result = self.played([[{'calls': 0, 'delay_s': .25}]])
        level, = result['levels']
        self.assertEqual((result['outcome'], level['steps'], level['delay_s']['p99']), ('pass', 1, .25))

    def test_a_late_generator_repeats_the_level_once(self):
        result = self.played([OK, [{'late': True}, {}]])
        self.assertEqual((result['outcome'], result['passed'], result['levels'][1]['invalid_attempts']),
                         ('pass', 3, [['frame late']]))
        shutil.rmtree(self.root / 'out')
        result = self.played([OK, [{'late': True}], OK])
        self.assertEqual((result['outcome'], result['passed'], result['broke_at'], result['invalid_at']),
                         ('invalid', 2, None, 3))
        self.assertTrue(result['files_checked'])

    def test_a_failure_or_a_dead_adapter_fails_its_level_and_keeps_the_earlier_ones(self):
        for die, reason in (('failed', 'turn lost'), ('adapter', 'adapter exited with code 7')):
            with self.subTest(die=die):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                result = self.played([OK, [{'die': die}]])
                self.assertEqual((result['outcome'], result['passed'], result['broke_at'], result['broke_rule']),
                                 ('fail', 2, 3, 'correct'))
                self.assertIn(reason, result['reasons'][0])
                self.assertFalse(result['files_checked'])

    def test_shutdown_applies_to_every_measured_delay_limit_and_the_final_progress_line(self):
        seal = {'type': 'failed', 'phase': 'ledger', 'reason': 'write failed'}
        full = {'0.5': True, '1.0': True, '2.0': True}
        failed = dict.fromkeys(full, False)
        slow = {'delay_s': 1.5}
        early = dict(slow, stopped_early=True)
        cases = (
            ('clean', {}, {}, 0, 'pass', None, full),
            ('drain', {}, {'stuck': True}, 0, 'fail', 'correct', failed),
            ('seal', {}, {'receipt': seal, 'exit': 1}, 0, 'invalid', None, {}),
            ('adapter', {}, {'close': 'die'}, 0, 'fail', 'correct', failed),
            ('late kill', {}, {}, 1, 'fail', 'memory', failed),
            ('delay alone', slow, {}, 0, 'fail', 'delay', {**failed, '2.0': True}),
            ('delay and drain', slow, {'stuck': True}, 0, 'fail', 'delay', failed),
            ('delay and kill', slow, {}, 1, 'fail', 'delay', failed),
            ('delay and seal', slow, {'receipt': seal, 'exit': 1}, 0, 'fail', 'delay', {'0.5': False, '1.0': False}),
            ('seal and kill', {}, {'receipt': seal, 'exit': 1}, 1, 'fail', 'memory', failed),
            ('early and kill', early, {}, 1, 'fail', 'delay', {'0.5': False, '1.0': False}),
        )
        for name, window, closing, kills, outcome, rule, limits in cases:
            with self.subTest(name):
                directory = self.root / name
                script = {'levels': [OK, [window]], **closing}
                (self.root / 'bin/script.json').write_text(json.dumps(script))
                live = []
                sampler = FailingSampler(None, kills)
                with mock.patch.object(sample, 'Sampler', return_value=sampler):
                    report.run_levels(self.harness, climb.FIND_SEED, [2, 3], 'none', directory, live.append,
                                      bin_dir=self.root / 'bin')
                result, = report.results(directory)
                first, last = result['levels']
                self.assertEqual((result['outcome'], result['broke_rule']), (outcome, rule))
                self.assertEqual(first['sensitivity'], {'delay_s': full})
                self.assertEqual(last['outcome'], outcome)
                self.assertEqual(last['sensitivity'], {'delay_s': limits} if limits else {})
                lines = report.summary(directory)
                self.assertEqual(live[0], lines[0])
                self.assertIn('agents=3 FAIL ' if window else 'agents=3 PASS ', live[1])
                self.assertEqual(live[-2], lines[2])
                self.assertEqual(len(live), 3 if live[1] == lines[2] else 4)
                if limits:
                    self.assertEqual(lines[3].strip(), ' '.join(
                        f"delay_s@{value}={'pass' if passed else 'fail'}" for value, passed in limits.items()))
                else:
                    self.assertNotIn('delay_s@', lines[3])

    def test_a_saved_level_correction_and_cleanup_can_fail_independently(self):
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': [OK]}))
        for busy, broken in ((True, False), (False, True), (True, True)):
            with self.subTest(busy=busy, broken=broken):
                directory = self.root / f'out-{busy}-{broken}'
                state = directory / 'state'
                live = []

                def say(line):
                    live.append(line)
                    if len(live) == 1 and busy:
                        (state / 'other').touch()
                    if len(live) == 2:
                        self.assertEqual(report.results(directory)[0]['broke_rule'], 'memory')
                        if broken:
                            raise BrokenPipeError('output closed')

                with mock.patch.object(sample, 'Sampler', return_value=FailingSampler(None, 1)), \
                        self.assertRaises(BrokenPipeError if broken else OSError) as failure:
                    report.run_levels(self.harness, climb.FIND_SEED, [2], 'none', directory, say,
                                      bin_dir=self.root / 'bin')
                self.assertIn('agents=2 PASS ', live[0])
                self.assertIn('agents=2 FAIL ', live[-1])
                self.assertEqual(len(live), 2)
                self.assertEqual(live[-1], report.summary(directory)[0])
                self.assertEqual((state / 'other').exists(), busy)
                if not busy:
                    self.assertFalse(state.exists())
                    self.assertFalse((directory / 'plan').exists())
                elif broken:
                    self.assertIn(str(state), str(failure.exception.__notes__))
                else:
                    self.assertEqual(failure.exception.filename, str(state))

    def test_a_harness_that_cannot_drain_has_unchecked_files(self):
        result = self.played([OK, [{'delay_s': 3}]], stuck=True)
        self.assertEqual((result['passed'], result['broke_rule'], result['files_checked']), (2, 'delay', False))
        self.assertIn('turns never ended', result['drain_error'])
        shutil.rmtree(self.root / 'out')
        result = self.played([OK, OK], stuck=True)
        self.assertEqual((result['outcome'], result['passed'], result['broke_at']), ('fail', 2, 3))

    def test_a_failed_seal_cannot_use_even_an_ok_run_record(self):
        failed = {'type': 'failed', 'phase': 'ledger', 'reason': 'write failed'}
        for name, files in (('missing calls', {'calls_file': None}), ('truncated calls', {'calls_file': '{'}),
                            ('no ledger', {'calls_file': None, 'record': None}), ('complete files', {})):
            with self.subTest(name):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                result = self.played([OK], edit='applied', receipt=failed, exit=1, **files)
                self.assertEqual((result['outcome'], result['files_checked'], result['files_wrong']),
                                 ('invalid', False, False))
                self.assertEqual(result['reasons'], ['ledger: write failed'])

    def assert_edit_outcome(self, name, outcome, **script):
        directory = self.root / name
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': [OK], **script}))
        score = report.find(self.harness, 'none', directory, start=2, top=2,
                            bin_dir=self.root / 'bin', say=lambda line: None)
        result, = report.results(directory)
        self.assertEqual((result['outcome'], result['files_checked'], result['files_wrong'], score['score']),
                         (outcome, outcome == 'pass', False, None))

    def test_an_edit_requires_the_whole_ledger_before_it_can_affect_the_score(self):
        cases = (
            ('complete', {}, 'pass'),
            ('unclean exit', {'exit': 1}, 'invalid'),
            ('missing run', {'record': None}, 'invalid'),
            ('missing count', {'record': {'status': 'ok'}}, 'invalid'),
            ('failed record', {'record': {'status': 'failed', 'calls': 1}}, 'invalid'),
            ('no receipt count', {'receipt': {'type': 'finished', 'status': 'ok'}}, 'invalid'),
            ('bad receipt', {'receipt': {'type': 'finished', 'status': 'failed', 'calls': 1}}, 'invalid'),
            ('disagrees', {'receipt': {'type': 'finished', 'status': 'ok', 'calls': 0}}, 'invalid'),
            ('missing calls', {'calls_file': None}, 'invalid'),
            ('short', {'calls_file': ''}, 'invalid'),
            ('truncated', {'calls_file': '{'}, 'invalid'),
            ('not a call', {'calls_file': 'null'}, 'invalid'),
            ('unknown edit', {'calls_file': json.dumps({'kind': 'edit', 'proof': 'verified',
                                                        'agent': 0, 'turn': 0, 'call': 0})}, 'invalid'),
        )
        for name, seal, outcome in cases:
            with self.subTest(name):
                self.assert_edit_outcome(name, outcome, edit='applied', **seal)

    def test_only_a_final_cutoff_answer_can_replace_a_planned_edit(self):
        _, steps = workload.plan([2], climb.FIND_SEED)
        prefix = []
        for step in steps:
            kind = step['action'] and step['action']['kind']
            row = {key: step[key] for key in ('agent', 'turn', 'call')}
            row.update(kind=kind, proof='verified' if kind else 'none')
            if kind == 'edit':
                break
            prefix.append(row)
        edit = row
        cutoff = dict(edit, kind=None, cutoff=True, proof='none')
        after = dict(cutoff, call=edit['call'] + 1)
        cases = (
            ('edited', [edit, after], True, 'pass'),
            ('cut short', [cutoff], False, 'pass'),
            ('substituted', [dict(edit, kind='read'), after], True, 'invalid'),
            ('omitted', [prefix[-1], after], True, 'invalid'),
            ('lost at end', [prefix[-1]], True, 'invalid'),
            ('another agent', [dict(prefix[0], agent=1), after], True, 'invalid'),
            ('duplicate edit', [edit, edit, after], True, 'invalid'),
            ('conflicting duplicate', [dict(edit, kind='read'), edit, after], True, 'invalid'),
            ('two cutoffs', [cutoff, after], False, 'invalid'),
            ('ordinary answer', [dict(cutoff, cutoff=False)], True, 'invalid'),
            ('not final', [cutoff, dict(after, cutoff=False)], True, 'invalid'),
            ('tool cutoff', [dict(edit, cutoff=True)], True, 'invalid'),
            ('proven cutoff', [dict(cutoff, proof='verified')], True, 'invalid'),
            ('nonboolean cutoff', [dict(cutoff, cutoff=1)], True, 'invalid'),
        )
        for name, tail, applied, outcome in cases:
            with self.subTest(name):
                rows = [*prefix, *tail]
                seal = {'status': 'ok', 'calls': len(rows)}
                contents = ''.join(json.dumps(call) + '\n' for call in reversed(rows))
                self.assert_edit_outcome(name, outcome, edit='applied' if applied else None, calls_file=contents,
                                         record=seal, receipt={'type': 'finished', **seal})

    def test_an_adapter_exit_after_sealing_fails_the_level_but_keeps_the_file_check(self):
        result = self.played([OK], edit='applied', close='die')
        self.assertEqual((result['outcome'], result['adapter_exit'], result['files_checked'], result['files_wrong']),
                         ('fail', 7, True, False))

    def test_a_zero_call_seal_requires_an_empty_ledger(self):
        answer = {'agent': 0, 'turn': 0, 'call': 0, 'kind': None, 'proof': 'none'}
        for contents, expected in (('', 'pass'), (None, 'invalid'), (json.dumps(answer), 'invalid')):
            with self.subTest(contents=contents):
                shutil.rmtree(self.root / 'out', ignore_errors=True)
                result = self.played([OK], calls_file=contents)
                self.assertEqual((result['outcome'], result['files_checked']), (expected, expected == 'pass'))

    def test_wrong_files_fail_the_whole_run(self):
        result = self.played([OK, OK], edit='claimed')
        self.assertEqual((result['outcome'], result['passed'], result['broke_rule'], result['files_wrong']),
                         ('fail', 0, 'correct', True))
        self.assertEqual([level['outcome'] for level in result['levels']], ['pass', 'pass'])

    def test_a_file_read_error_leaves_the_result_unchecked_and_retryable(self):
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': [OK]}))
        read = Path.read_bytes
        for error in (PermissionError(13, 'permission denied'), OSError(5, 'disk read failed')):
            def inspect(path):
                if path.parts[-3:] == ('agent-0', 'files', 'f0.txt'):
                    raise error
                return read(path)

            directory = self.root / str(error.errno)
            with self.subTest(error=error), mock.patch.object(Path, 'read_bytes', inspect):
                score = report.find(self.harness, 'none', directory, start=2, top=2,
                                    bin_dir=self.root / 'bin', say=lambda line: None)
                result, = report.results(directory)
                self.assertEqual((result['outcome'], result['files_checked'], result['files_wrong'], score['score']),
                                 ('invalid', False, False, None))
                self.assertIn('agent-0/files/f0.txt', result['reasons'][0])
                self.assertIn(str(error), result['reasons'][0])
                self.assertEqual(climb.next_find([result], 2, 2), [2])

    def test_an_unreadable_file_does_not_hide_a_proven_mismatch(self):
        read = Path.read_bytes

        def inspect(path):
            if path.name == 'f0.txt':
                raise PermissionError('denied')
            if path.name == 'f1.txt':
                return read(path)[:-1]
            return read(path)

        with mock.patch.object(Path, 'read_bytes', inspect):
            result = self.played([OK])
        self.assertEqual((result['outcome'], result['files_checked'], result['files_wrong']), ('fail', False, True))
        self.assertIn('agent-0/files/f1.txt', result['reasons'][0])
        self.assertIn('denied', result['reasons'][1])

    def test_score_prints_recorded_server_use_even_when_no_call_completed(self):
        self.played([OK, [{'calls': 0, 'delay_s': 3}]])
        path = self.root / 'out/result.json'
        result = json.loads(path.read_text())
        self.assertEqual(result['size'], {'vcpus': 4, 'memory_bytes': 8 << 30})
        passed, failed = result['levels']
        self.assertIsNone(failed['cpu_ms_per_call'])
        self.assertIsNotNone(failed['vcpus_used'])
        self.assertIsNone(failed['disk_write_bytes_per_s'])
        passed['disk_write_bytes_per_s'] = 200
        failed['vcpus_by_group'] = {'adapter': 0.5, 'harness': 2, 'commands': 1}
        for name, mib in (('adapter', 8), ('harness', 3072), ('commands', 100)):
            failed['memory']['own_bytes_by_group'][name]['peak_bytes'] = mib << 20
        failed['memory']['harness_bytes'] = 3072 << 20
        passed['vcpus_by_group'] = {'adapter': 1.5, 'harness': 0, 'commands': 1}
        for name, mib in (('adapter', 64), ('harness', 0), ('commands', 100)):
            passed['memory']['own_bytes_by_group'][name]['peak_bytes'] = mib << 20
        result['embedded'] = False
        path.write_text(json.dumps(result))
        lines = report.summary(path.parent)
        self.assertTrue(all(' size=4vcpu/8GiB ' in line for line in lines if not line.startswith('  ')))
        first, second = [line for line in lines if ' level=' in line]
        self.assertIn('agents=2 PASS', first)
        self.assertIn('cpu_per_call=', first)
        self.assertIn('disk_writes=200B/s', first)
        self.assertIn('agents=3 FAIL', second)
        self.assertIn(' harness_cpu=2.000/4vCPUs commands_cpu=1.000/4vCPUs client_cpu=0.500/4vCPUs '
                      'harness_memory=3072MiB/8GiB commands_memory=100MiB/8GiB client_memory=8MiB/8GiB ', second)
        self.assertNotIn('cpu_per_call=', second)
        self.assertNotIn('disk_writes=', second)
        cases = (
            (True, 64, ' harness+client_cpu=1.500/4vCPUs commands_cpu=1.000/4vCPUs '
                       'harness+client_memory=64MiB/8GiB commands_memory=100MiB/8GiB '),
            (False, 0, ' harness_cpu=0.000/4vCPUs commands_cpu=1.000/4vCPUs client_cpu=1.500/4vCPUs '
                       'harness_memory=0MiB/8GiB commands_memory=100MiB/8GiB client_memory=64MiB/8GiB '),
        )
        for embedded, mib, expected in cases:
            with self.subTest(embedded=embedded):
                passed['memory']['harness_bytes'] = mib << 20
                path.write_text(json.dumps({**result, 'embedded': embedded}))
                self.assertIn(expected, report.summary(path.parent)[0])

    def test_previous_guides_find_and_holds_resume_without_it(self):
        directory = self.root / 'climb'
        common = ['--harness', self.harness, '--box', 'none', '--out', str(directory),
                  '--max', '7', '--bin-dir', str(self.root / 'bin')]
        fail = [{'delay_s': 2}]

        def run_command(args, levels):
            (self.root / 'bin/script.json').write_text(json.dumps({'levels': levels}))
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(__main__.main([*args, *common]), 0)
            return json.loads((directory / 'score.json').read_text())

        score = run_command(['find', '--previous', '5', '6'], [OK, OK, fail])
        self.assertEqual(report.results(directory)[0]['levels_planned'], [4, 5, 6, 7])
        for attempt in (OK, fail, OK, fail):
            self.assertIsNone(score['score'])
            score = run_command(['hold'], [attempt])
        self.assertEqual((score['score'], score['broke_at']), (5, 6))
        self.assertEqual(run_command(['climb', '--previous', '4', '5'], []), score)
        self.assertEqual(len(report.results(directory)), 5)

    def test_previous_is_an_alternative_to_start_only_for_find_and_climb(self):
        common = ['--harness', self.harness, '--box', 'none', '--out', str(self.root)]
        for args in (['find', *common, '--start', '100'], ['climb', *common, '--start', '2'],
                     ['hold', *common], ['score', str(self.root)]):
            with self.subTest(args=args), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                __main__.parser().parse_args([*args, '--previous', '100', '110'])

    def test_score_and_resume_require_the_size_used_by_find(self):
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': [OK]}))
        directory = self.root / 'large'
        find = ['find', '--harness', self.harness, '--box', 'none', '--out', str(directory),
                '--start', '2', '--max', '2', '--bin-dir', str(self.root / 'bin')]
        for command in (find, ['score', str(directory)]):
            with self.subTest(command[0]), contextlib.redirect_stdout(io.StringIO()) as said:
                self.assertEqual(__main__.main([*command, '--memory-gib', '32']), 0)
                self.assertRegex(said.getvalue(), r'commands_memory=\d+MiB/32GiB')
                self.assertTrue(all(' size=4vcpu/32GiB ' in line for line in said.getvalue().splitlines()
                                    if not line.startswith('  ')))
                with contextlib.redirect_stderr(io.StringIO()) as error:
                    self.assertEqual(__main__.main(command), 2)
                self.assertIn('server size 4vcpu/8GiB', error.getvalue())
        self.assertEqual(json.loads((directory / 'score.json').read_text())['size'],
                         {'vcpus': 4, 'memory_bytes': 32 << 30})

    def test_a_result_for_another_server_cannot_be_scored_or_resumed(self):
        directory = self.root / 'runs'
        directory.mkdir()
        for size in ({'vcpus': 2, 'memory_bytes': 4 << 30}, {'vcpus': 4, 'memory_bytes': 4 << 30}):
            with self.subTest(size=size):
                (directory / 'result.json').write_text(json.dumps({'format': run.RESULT_FORMAT, 'size': size}))
                with self.assertRaisesRegex(run.UsageError, '4vcpu/8GiB'):
                    report.summary(directory)
                with self.assertRaisesRegex(run.UsageError, '4vcpu/8GiB'):
                    report.find(self.harness, 'none', directory)
                self.assertFalse((directory / 'score.json').exists())

    def test_the_commands_keep_one_directory_and_resume_from_it(self):
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': [OK, [{'calls': 1}]]}))
        options = dict(bin_dir=self.root / 'bin', say=lambda line: None)
        directory = self.root / 'climb'
        score = report.find(self.harness, 'none', directory, start=2, top=3, **options)
        self.assertEqual(score['size'], box.DEFAULT_SIZE.record)
        self.assertEqual(json.loads((directory / 'score.json').read_text()), score)
        for harness, kind in (('null', 'none'), (self.harness, 'slurm')):
            with self.assertRaisesRegex(run.UsageError, 'holds results'):
                report.hold(harness, kind, directory, **options)
        self.assertEqual([one['seed'] for one in report.results(directory)], ['round-1-find'])
        report.find(self.harness, 'none', directory, start=2, top=3, **options)
        self.assertEqual(len(report.results(directory)), 1)
        self.assertIn(f'idle size={box.DEFAULT_SIZE.label} score=None (no finished hold of 3 agents with seed round-1-a)',
                      report.summary(directory, top=3))

    def test_a_climb_stops_at_once_when_the_adapter_never_starts(self):
        harness = broken_harness(self.root / 'broken', 'before-ready')
        (self.root / 'bin/script.json').write_text(json.dumps({'levels': []}))
        directory = self.root / 'climb'
        score = report.climb_all(harness, 'none', directory, start=2, top=4, bin_dir=self.root / 'bin',
                                 say=lambda line: None)
        self.assertIsNone(score['score'])
        self.assertEqual([one['outcome'] for one in report.results(directory)], ['invalid'])

    def test_a_retry_that_never_becomes_ready_leaves_the_command_unfinished(self):
        def result(seed, levels, outcome, passed, hold):
            return {'format': run.RESULT_FORMAT, 'harness': 'null', 'seed': seed, 'levels_planned': levels,
                    'hold': hold, 'outcome': outcome, 'passed': passed, 'broke_at': 150 if outcome == 'fail' else None,
                    'broke_rule': 'delay' if outcome == 'fail' else None, 'files_wrong': False, 'files_checked': True,
                    'exited_before_ready': outcome == 'invalid', 'official': False, 'box': {'kind': 'none'},
                    'size': box.DEFAULT_SIZE.record, 'reasons': [], 'levels': []}

        def save(out, one):
            out.mkdir(parents=True)
            (out / 'result.json').write_text(json.dumps(one))
            written.append(out)
            os.utime(out / 'result.json', ns=(len(written), len(written)))
            return one

        def played(harness, levels, seed, box_kind, out, hold, **options):
            return save(out, result(seed, levels, *next(outcomes), hold))

        passed, never_ready = ('pass', 100), ('invalid', 0)
        first = climb.SEEDS[0]
        saved = [(climb.FIND_SEED, 'fail', 100)]
        unfinished = f'null size={box.DEFAULT_SIZE.label} score=None (no finished hold of'
        cases = (
            ('hold', ['hold'], saved, [never_ready], 3, unfinished),
            ('climb', ['climb'], [], [('fail', 100), never_ready], 3, unfinished),
            ('a hold that finished', ['hold'], saved, [passed], 0, unfinished),
            ('holds given up', ['hold'], saved + [(first, 'invalid', 0)] * (climb.RETRIES + 1), [], 3,
             f'\n4 holds of 100 agents with seed {first} were invalid\n'),
            ('a score', ['hold'], [(climb.FIND_SEED, 'fail', 0), (first, 'fail', 0), (climb.SEEDS[1], 'fail', 0)], [], 0,
             '\nnothing left to hold\n'),
        )
        for name, command, before, runs, expected, line in cases:
            with self.subTest(name), mock.patch.object(run, 'run', played), \
                    contextlib.redirect_stdout(io.StringIO()) as said:
                directory, written, outcomes = self.root / name, [], iter(runs)
                for number, (seed, outcome, count) in enumerate(before):
                    hold = seed != climb.FIND_SEED
                    one = result(seed, [100] if hold else [100, 150], outcome, count, hold)
                    if hold and outcome == 'fail':
                        one.update(levels_planned=[1], broke_at=1)
                    save(directory / f'saved-{number}', one)
                status = __main__.main([*command, '--harness', 'null', '--box', 'none', '--out', str(directory)])
                self.assertEqual((status, list(outcomes)), (expected, []))
                self.assertIn(line, '\n' + said.getvalue())
                self.assertEqual('nothing left to hold' in said.getvalue(), name == 'a score')

    def test_a_result_of_another_format_is_refused(self):
        for name, result in (('missing', {}), ('saved when a startup failure scored zero', {'format': 1}),
                             ('rates used the call window', {'format': 3}),
                             ('different', {'format': run.RESULT_FORMAT + 1})):
            with self.subTest(name):
                path = self.root / name / 'result.json'
                path.parent.mkdir()
                path.write_text(json.dumps(result))
                with self.assertRaisesRegex(run.UsageError, f'{path} was written by another version'):
                    report.results(path.parent)


@unittest.skipUnless(shutil.which('go'), 'go builds the load generator')
class EndToEndTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.root = Path(cls.temporary.name)

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def played(self, harness, name):
        return run.run(harness, [2, 3], 'round-1-a', 'none', self.root / name, bin_dir=self.root / 'bin',
                       timing={'settle': 1, 'window': 5, 'min_calls': 1, 'max_window': 20})

    def test_a_hold_measures_its_own_window_and_says_so(self):
        result = run.run('null', [20], 'round-1-a', 'none', self.root / 'hold', bin_dir=self.root / 'bin',
                         timing={'settle': 1, 'window': 3, 'max_window': 3}, hold=True)
        self.assertEqual((result['hold'], result['outcome'], result['levels'][0]['window_s']), (True, 'pass', 3))
        self.assertIn(' measured=3s ', report.level_line('null', 'round-1-a', result['levels'][0], box.DEFAULT_SIZE,
                                                         result['embedded']))

    def test_the_null_harness_passes_every_level(self):
        result = self.played('null', 'null')
        self.assertEqual((result['outcome'], result['passed'], result['reasons'], result['adapter_exit']),
                         ('pass', 3, [], 0))
        self.assertTrue(result['files_checked'])
        self.assertFalse(result['official'])
        self.assertFalse((self.root / 'null/state').exists())
        self.assertTrue((self.root / 'null/ledger/calls.ndjson').exists())

    def test_an_adapter_that_dies_leaves_nothing_running(self):
        cases = (
            ('exits before ready', 'before-ready', 0, ('invalid', None, 'start', True)),
            ('killed for memory before ready', 'before-ready', 1, ('fail', 'memory', 'start', True)),
            ('exits after ready', 'on-submit', 0, ('fail', 'correct', 'level 0', False)),
        )
        for name, when, kills, expected in cases:
            with self.subTest(name):
                directory = name.replace(' ', '-')
                harness = broken_harness(self.root / f'harness-{directory}', when)
                with mock.patch.object(run.Run, 'oom_kills', lambda session: kills):
                    result = self.played(harness, directory)
                self.assertEqual((result['outcome'], result['broke_rule'], result['stage_reached'],
                                  result['exited_before_ready']), expected)
                reasons = '\n'.join(result['reasons'])
                self.assertIn('adapter exited with code', reasons)
                self.assertEqual('no such luck' in reasons, when == 'before-ready')
                left = int((Path(harness) / 'left.pid').read_text())
                self.assertFalse(Path(f'/proc/{left}').exists())
