import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from bench import sample


def process(pid, exe='/bin/x', own=1.0, reaped=0.0, ppid=1):
    return sample.Process(pid, ppid, exe, own, reaped)


class SampleTest(unittest.TestCase):
    def test_stat_fields_survive_a_command_name_with_spaces_and_parentheses(self):
        ticks = sample.TICKS
        fields = ['S', '7', *['0'] * 9, str(2 * ticks), str(ticks), str(4 * ticks), '0', '0']
        self.assertEqual(sample.parse_stat(f'42 (a) b)) {" ".join(fields)}'), (42, 7, 3.0, 4.0))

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
        groups = {'adapter': [process(1, own=1, reaped=0.5)], 'harness': [process(2, own=2, reaped=3)],
                  'commands': [process(3, own=0.25, reaped=0.25)]}
        self.assertEqual(sample.cpu_seconds(groups), {'adapter': 1, 'harness': 2, 'commands': 4.0})
        self.assertEqual(sample.cpu_seconds(groups, 10.0), {'adapter': 1, 'harness': 2, 'commands': 7.0})

    def test_a_cgroup_is_read_into_one_row(self):
        files = {'memory.current': '100\n', 'memory.peak': '200\n', 'memory.stat': 'anon 60\nfile 30\n',
                 'memory.events': 'low 0\noom 1\noom_kill 2\n',
                 'cpu.stat': 'usage_usec 9\nuser_usec 5\nsystem_usec 4\n',
                 'cpu.pressure': 'some avg10=1.50 avg60=0.00 avg300=0.00 total=7\n',
                 'io.stat': '8:0 rbytes=1 wbytes=10 rios=1\n8:1 rbytes=1 wbytes=5\n'}
        with tempfile.TemporaryDirectory() as directory:
            for name, text in files.items():
                Path(directory, name).write_text(text)
            self.assertEqual(sample.cgroup_sample(Path(directory)), {
                'memory_current': 100, 'memory_peak': 200, 'anon': 60, 'file': 30, 'oom': 1, 'oom_kill': 2,
                'usage_usec': 9, 'user_usec': 5, 'system_usec': 4,
                'cpu_pressure': {'some_avg10': 1.5, 'some_total_us': 7}, 'io_write_bytes': 15})

    def test_descendants_and_private_memory_of_real_processes(self):
        script = 'import subprocess, sys\np = subprocess.Popen(["cat"])\nprint(p.pid, flush=True)\np.wait()\n'
        with subprocess.Popen([sys.executable, '-c', script], stdin=-1, stdout=-1) as proc:
            grandchild = int(proc.stdout.readline())
            found = sample.descendants(sample.all_processes(), os.getpid())
            self.assertIn(proc.pid, found)
            self.assertIn(grandchild, found)
            self.assertGreater(sample.rollup(proc.pid)[1], 0)
            proc.stdin.close()
