import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from bench import sample


def process(pid, exe='/bin/x', own=1.0, reaped=0.0, ppid=1, start=0):
    return sample.Process(pid, ppid, exe, own, reaped, start)


def groups(harness=(), commands=()):
    return {'adapter': [], 'harness': list(harness), 'commands': list(commands)}


class SampleTest(unittest.TestCase):
    def test_stat_fields_survive_a_command_name_with_spaces_and_parentheses(self):
        ticks = sample.TICKS
        fields = ['S', '7', *['0'] * 9, str(2 * ticks), str(ticks), str(4 * ticks), '0', '0', '0', '1', '0', '99']
        self.assertEqual(sample.parse_stat(f'42 (a) b)) {" ".join(fields)}'), (42, 7, 3.0, 4.0, 99))

    def test_processes_alive_at_the_start_of_timing_are_the_harness(self):
        everything = [process(1, '/adapter'), process(2, '/server'), process(3, '/server'), process(4, '/bin/sh')]
        groups = sample.classify(everything, 1, {2}, {'/server'})
        self.assertEqual({name: [one.pid for one in found] for name, found in groups.items()},
                         {'adapter': [1], 'harness': [2, 3], 'commands': [4]})
        before = sample.classify(everything, 1, None, set())
        self.assertEqual([one.pid for one in before['harness']], [2, 3, 4])

    def test_a_harness_program_is_harness_however_late_it_starts(self):
        cases = [
            ('/opt/sdk/claude', (), 'commands'),
            ('/opt/sdk/claude', ('/opt/sdk/claude',), 'harness'),
            ('/opt/sdk/claude', ('claude',), 'harness'),
            ('/other/claude', ('/opt/sdk/claude',), 'commands'),
            ('/opt/sdk/claude-helper', ('claude',), 'commands'),
            ('/bin/sh', ('claude',), 'commands'),
            ('', ('claude',), 'commands'),
        ]
        for exe, programs, expected in cases:
            with self.subTest(exe=exe, programs=programs):
                groups = sample.classify([process(5, exe)], 1, set(), set(), programs)
                self.assertEqual([name for name, found in groups.items() if found], [expected])

    def test_command_time_includes_reaped_children_or_is_what_the_group_leaves(self):
        found = {'adapter': [process(1, own=1, reaped=0.5)], 'harness': [process(2, own=2, reaped=3)],
                 'commands': [process(3, own=0.25, reaped=0.25)]}
        self.assertEqual(sample.CpuAccount().spent(found), {'adapter': 1, 'harness': 2, 'commands': 4.0})
        self.assertEqual(sample.CpuAccount().spent(found, 10.0), {'adapter': 1, 'harness': 2, 'commands': 7.0})

    def test_an_exited_harness_process_keeps_its_cpu_time_out_of_the_commands(self):
        cases = [
            ('reaped', None, None, groups([process(2, own=1, reaped=5)])),
            ('cgroup', 6.0, 6.5, groups([process(2, own=1)])),
            ('zombie', None, None, groups([process(2, own=1)], [process(3, '', own=5)])),
        ]
        for name, usage_before, usage_after, after in cases:
            with self.subTest(name):
                account = sample.CpuAccount()
                before = account.spent(groups([process(2, own=1), process(3, own=5)]), usage_before)
                spent = account.spent(after, usage_after)
                self.assertEqual((before['harness'], spent['harness']), (6, 6))
                self.assertEqual(spent['commands'], 0.5 if name == 'cgroup' else 0)

    def test_a_reused_pid_is_a_new_process(self):
        account = sample.CpuAccount()
        account.spent(groups([process(3, own=5, start=10)]))
        self.assertEqual(account.spent(groups([process(3, own=2, start=20)]))['harness'], 7)

    def test_harness_time_never_decreases(self):
        account = sample.CpuAccount()
        samples = [[process(2, own=1)], [process(2, own=2), process(3, own=4)], [process(2, own=2)],
                   [process(2, own=3), process(3, own=1, start=1)], [process(3, own=2, start=1)], []]
        self.assertEqual([account.spent(groups(found))['harness'] for found in samples], [1, 6, 6, 8, 9, 9])

    def test_a_child_seen_before_it_ran_a_command_is_not_counted_twice(self):
        account = sample.CpuAccount()
        account.spent(groups([process(4, own=0.5)]), 0.5)
        spent = account.spent(groups(commands=[process(4, '/bin/sh', own=2)]), 2.0)
        self.assertEqual(spent, {'adapter': 0, 'harness': 0, 'commands': 2.0})

    def cgroup(self):
        group = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'group'
        group.mkdir()
        (group / 'cgroup.procs').write_text(str(os.getpid()))
        (group / 'memory.events').write_text('oom 0\noom_kill 0\n')
        (group / 'memory.current').write_text('100')
        (group / 'memory.stat').write_text('anon 60\nfile 30\n')
        (group / 'cpu.stat').write_text('usage_usec 9\nuser_usec 5\nsystem_usec 4\n')
        return group

    def foreground_sampler(self):
        group = self.cgroup()
        with mock.patch.object(sample.Sampler, 'loop', return_value=None):
            sampler = sample.Sampler(group.parent / 'samples', 0, group=group)
        self.addCleanup(sampler.stop)
        return group, sampler

    def test_a_failed_counter_read_rejects_the_sample_even_after_a_valid_reading(self):
        read = Path.read_text
        cases = (('memory.events', PermissionError), ('memory.events', FileNotFoundError),
                 ('memory.stat', FileNotFoundError), ('memory.current', FileNotFoundError),
                 ('cpu.stat', OSError), ('cpu.stat', FileNotFoundError), ('io.stat', PermissionError))
        for name, error in cases:
            with self.subTest(name, error=error):
                group, sampler = self.foreground_sampler()
                before = sampler.sample('begin')
                self.assertNotIn('io_write_bytes', before)
                self.assertEqual(before['usage_usec'], 9)
                (group / 'memory.events').write_text('oom 1\noom_kill 1\n')

                def unreadable(path):
                    if path.name == name:
                        raise error(name)
                    return read(path)

                with mock.patch.object(Path, 'read_text', unreadable), self.assertRaisesRegex(sample.Failed, name):
                    sampler.sample('end')
                self.assertEqual(sampler.oom_kills, 0 if name == 'memory.events' else 1)

    def test_only_measured_processes_need_an_executable_identity(self):
        _, sampler = self.foreground_sampler()
        with mock.patch.object(os, 'readlink', side_effect=PermissionError):
            self.assertIn(os.getpid(), sample.all_processes())
            with self.assertRaisesRegex(sample.Failed, 'PermissionError'):
                sampler.timing_started()
        with self.assertRaisesRegex(sample.Failed, 'PermissionError'):
            sampler.sample()

    def test_a_departing_group_loses_only_the_incomplete_row(self):
        read = Path.read_text
        for name in ('memory.stat', 'cpu.stat', 'memory.current'):
            with self.subTest(name):
                group, sampler = self.foreground_sampler()
                sampler.sample('begin')
                (group / 'memory.events').write_text('oom 1\noom_kill 1\n')

                def retiring(path):
                    if path == group / name:
                        group.rename(group.parent / 'retired')
                    return read(path)

                with mock.patch.object(Path, 'read_text', retiring):
                    self.assertIsNone(sampler.sample('end'))
                self.assertIsNone(sampler.stop())
                self.assertEqual(sampler.oom_kills, 1)
                self.assertEqual([row['mark'] for row in sampler.rows], ['begin'])

    def test_unreadable_membership_rejects_the_whole_sample(self):
        group, sampler = self.foreground_sampler()
        (group / 'child').mkdir()
        read = Path.read_text

        def denied(path):
            if path == group / 'child/cgroup.procs':
                raise PermissionError('membership denied')
            return read(path)

        (group / 'child/cgroup.procs').write_text('2')
        with mock.patch.object(Path, 'read_text', denied), self.assertRaisesRegex(sample.Failed, 'membership denied'):
            sampler.sample()
        self.assertEqual(sampler.rows, [])

    def test_shutdown_reports_a_poll_error_after_a_complete_sample(self):
        group = self.cgroup()
        events = group / 'memory.events'
        events.write_text('oom 1\noom_kill 1\n')
        read = Path.read_text

        def corrupt_next_poll(path):
            text = read(path)
            if path == events:
                events.write_text('malformed\n')
            if path == group / 'cgroup.procs':
                path.write_text('')
            return text

        with mock.patch.object(Path, 'read_text', corrupt_next_poll), \
                mock.patch.object(sample.time, 'monotonic_ns', lambda: 0), \
                mock.patch.object(sample, 'EVENTS_WAIT_S', 0):
            sampler = sample.Sampler(group.parent / 'samples', 0, group=group)
            sampler.thread.join(5)
            self.assertRegex(str(sampler.stop()), 'ValueError')
        self.assertEqual([row['oom_kill'] for row in sampler.rows], [1])
        self.assertEqual(sampler.oom_kills, 1)

    def test_shutdown_reports_a_failed_flush(self):
        _, sampler = self.foreground_sampler()
        with mock.patch.object(sampler.file, 'close', side_effect=OSError('disk full')):
            self.assertRegex(sampler.stop(), 'disk full')

    def test_a_cgroup_is_read_into_one_row(self):
        group, sampler = self.foreground_sampler()
        (group / 'memory.peak').write_text('200\n')
        (group / 'memory.events').write_text('low 0\noom 1\noom_kill 2\n')
        (group / 'cpu.pressure').write_text('some avg10=1.50 avg60=0.00 avg300=0.00 total=7\n')
        (group / 'io.stat').write_text('8:0 rbytes=1 wbytes=10 rios=1\n8:1 rbytes=1 wbytes=5\n')
        self.assertEqual(sampler.sample(), {
            't_ns': mock.ANY, 'cpu_s': mock.ANY, 'own_bytes_by_group': mock.ANY,
            'processes': {'adapter': 0, 'harness': 1, 'commands': 0},
            'memory_current': 100, 'memory_peak': 200, 'anon': 60, 'file': 30, 'oom': 1, 'oom_kill': 2,
            'usage_usec': 9, 'user_usec': 5, 'system_usec': 4,
            'cpu_pressure': {'some_avg10': 1.5, 'some_total_us': 7}, 'io_write_bytes': 15})

    def test_descendants_and_own_memory_of_real_processes(self):
        script = 'import subprocess, sys\np = subprocess.Popen(["cat"])\nprint(p.pid, flush=True)\np.wait()\n'
        with subprocess.Popen([sys.executable, '-c', script], stdin=-1, stdout=-1) as proc:
            grandchild = int(proc.stdout.readline())
            found = sample.descendants(sample.all_processes(), os.getpid())
            self.assertIn(proc.pid, found)
            self.assertIn(grandchild, found)
            self.assertGreater(sample.rollup(proc.pid)[1], 0)
            proc.stdin.close()

    def test_only_a_gone_process_has_no_memory(self):
        for error in (FileNotFoundError, ProcessLookupError):
            with self.subTest(error=error), mock.patch.object(Path, 'read_text', side_effect=error):
                self.assertEqual(sample.rollup(1), (0, 0, 0))
        with mock.patch.object(Path, 'read_text', side_effect=PermissionError), self.assertRaises(PermissionError):
            sample.rollup(1)

    def test_an_error_in_the_sampler_thread_reaches_the_next_sample(self):
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(sample.Sampler, 'take', side_effect=PermissionError('denied')):
            sampler = sample.Sampler(Path(directory, 'samples'), os.getpid())
            sampler.thread.join(10)
            self.assertFalse(sampler.thread.is_alive())
            with self.assertRaisesRegex(sample.Failed, 'PermissionError: denied'):
                sampler.sample()
            sampler.stop()

    def test_own_memory_is_the_proportional_anonymous_and_shared_pages(self):
        text = ('00400000-7ffd0000 ---p 00000000 00:00 0    [rollup]\n'
                'Rss: 900 kB\nPss: 500 kB\nPss_Anon: 200 kB\nPss_File: 260 kB\nPss_Shmem: 40 kB\n'
                'Private_Clean: 100 kB\nPrivate_Dirty: 150 kB\n')
        self.assertEqual(sample.parse_rollup(text), (500 << 10, 240 << 10, 150 << 10))

    def test_memory_shared_after_a_fork_is_counted_once(self):
        rollup = Path('/proc/self/smaps_rollup')
        if not rollup.exists() or 'Pss_Anon:' not in rollup.read_text():
            self.skipTest('smaps_rollup has no Pss_Anon')
        script = ('import os, sys\nheld = b"x" * (32 << 20)\nchild = os.fork()\n'
                  'if child:\n    print(child, flush=True)\n'
                  'sys.stdin.read()\n'
                  'if child:\n    os.waitpid(child, 0)\n')
        with subprocess.Popen([sys.executable, '-c', script], stdin=-1, stdout=-1) as proc:
            child = int(proc.stdout.readline())
            own = sample.rollup(proc.pid)[1] + sample.rollup(child)[1]
            proc.stdin.close()
        self.assertGreaterEqual(own, 32 << 20)
        self.assertLess(own, 45 << 20)
