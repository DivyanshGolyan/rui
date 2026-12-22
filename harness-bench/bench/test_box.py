import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from bench import box

PAIR = {0: (0, 2), 2: (0, 2), 1: (1, 3), 3: (1, 3)}
SMALL, LARGE = box.SIZES


def tree(directory, files):
    for name, text in files.items():
        path = Path(directory, name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


class BoxTest(unittest.TestCase):
    def test_cpu_lists(self):
        self.assertEqual(box.parse_cpus('0-1,4,6-7\n'), (0, 1, 4, 6, 7))

    def test_memory_follows_from_the_size(self):
        self.assertEqual([(size.vcpus, size.cores, size.memory_bytes) for size in box.SIZES],
                         [(2, 1, 4 << 30), (4, 2, 8 << 30)])

    def test_picked_cores_need_both_threads_allowed(self):
        for allowed, count, expected in (
                ({0, 1, 2, 3}, 1, (1, 3)), ({0, 2, 3}, 1, (0, 2)), ({0, 1}, 1, None),
                ({0, 1, 2, 3}, 2, (0, 1, 2, 3)), ({0, 2, 3}, 2, None)):
            with self.subTest(allowed=allowed, count=count):
                if expected:
                    self.assertEqual(box.whole_cores(allowed, PAIR.get, count), expected)
                else:
                    with self.assertRaises(box.Refused):
                        box.whole_cores(allowed, PAIR.get, count)

    def test_every_box_records_the_adapter_pid_before_it_runs_the_adapter(self):
        for kind, first in (('none', '/bin/sh'), ('slurm', 'srun'), ('systemd', 'systemd-run')):
            for size in box.SIZES:
                with self.subTest(kind=kind, size=size):
                    command = box.launch_command(kind, size, ['adapter', '--x'], '/p', (1, 3), 'u.scope')
                    self.assertEqual(command[0], first)
                    self.assertEqual(command[-5:], ['-c', 'echo $$ >"$0"; exec "$@"', '/p', 'adapter', '--x'])
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory, 'pid')
            proc = subprocess.run(box.wrap([sys.executable, '-c', 'import os; print(os.getpid())'], pidfile),
                                  capture_output=True, text=True, timeout=30)
            self.assertEqual(pidfile.read_text(), proc.stdout)

    def test_the_box_asks_for_the_size(self):
        for size, cpus, memory in ((SMALL, '-c2', '4096M'), (LARGE, '-c4', '8192M')):
            with self.subTest(size=size):
                slurm = box.launch_command('slurm', size, ['adapter'], '/p')
                self.assertIn(cpus, slurm)
                self.assertIn(f'--mem={memory}', slurm)
                systemd = box.launch_command('systemd', size, ['adapter'], '/p', (1, 3), 'u.scope')
                self.assertIn(f'MemoryMax={memory}', systemd)

    def test_limits_are_read_from_the_outermost_group_that_holds_the_size(self):
        for size, cpus, cores in ((SMALL, (1, 3), ((1, 3),)), (LARGE, (0, 1, 2, 3), ((0, 2), (1, 3)))):
            with self.subTest(size=size), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                memory = str(size.memory_bytes)
                tree(root, {
                    'cg/job/memory.max': str(32 << 30),
                    'cg/job/step/user/memory.max': memory,
                    'cg/job/step/user/memory.swap.max': '0',
                    'cg/job/step/user/cpuset.cpus.effective': ','.join(map(str, cpus)),
                    'cg/job/step/user/task/memory.max': memory,
                    **{f'cpu/cpu{cpu}/topology/thread_siblings_list': ','.join(map(str, PAIR[cpu])) for cpu in cpus}})
                leaf = box.cgroup_of('1:cpu:/x\n0::/job/step/user/task\n', root / 'cg')
                group, limits = box.read_limits(leaf, size, root / 'cg', root / 'cpu')
                self.assertEqual(group, root / 'cg/job/step/user')
                self.assertEqual(limits, box.Limits(size.memory_bytes, 0, cpus, cores))
                box.check_limits(limits, size)
                tree(root, {'cg/job/step/user/memory.max': 'max', 'cg/job/step/user/task/memory.max': 'max'})
                with self.assertRaisesRegex(box.Refused, 'limits memory'):
                    box.read_limits(leaf, size, root / 'cg', root / 'cpu')

    def test_no_group_around_the_adapter_may_limit_memory_below_the_size(self):
        names = ('', 'job', 'job/step', 'job/step/user', 'job/step/user/task')
        for size in box.SIZES:
            exact, less, more = size.memory_bytes, size.memory_bytes - 1, 2 * size.memory_bytes
            for case, limits, outermost in (
                    ('equal at every level', (None, exact, exact, exact, exact), 'job'),
                    ('unlimited around', (None, None, None, exact, None), 'job/step/user'),
                    ('larger above', (more, more, more, exact, exact), 'job/step/user'),
                    ('larger below', (None, None, exact, more, None), 'job/step'),
                    ('tighter root', (less, None, None, exact, None), None),
                    ('tighter parent', (None, less, None, exact, None), None),
                    ('tighter between matches', (None, exact, less, exact, None), None),
                    ('tighter task', (None, None, None, exact, less), None)):
                with self.subTest(case, size=size), tempfile.TemporaryDirectory() as directory:
                    root = Path(directory)
                    tree(root, {str(Path(name, 'memory.max')): 'max' if limit is None else str(limit)
                                for name, limit in zip(names, limits)})
                    if outermost:
                        self.assertEqual(box.limit_group(root / names[-1], size, root), root / outermost)
                    else:
                        with self.assertRaisesRegex(box.Refused, 'below'):
                            box.limit_group(root / names[-1], size, root)

    def test_any_other_box_is_refused_with_what_is_wrong(self):
        small = box.Limits(4 << 30, 0, (1, 3), ((1, 3),))
        large = box.Limits(8 << 30, 0, (0, 1, 2, 3), ((0, 2), (1, 3)))
        for size, good, change, word in (
                (SMALL, small, {'memory_max': None}, 'memory.max'),
                (SMALL, small, {'memory_max': 8 << 30}, 'memory.max'),
                (SMALL, small, {'swap_max': None}, 'swap'),
                (SMALL, small, {'cpus': (0, 1), 'cores': ((0, 2), (1, 3))}, 'physical core'),
                (SMALL, small, {'cpus': (1,), 'cores': ((1,),)}, 'physical core'),
                (SMALL, large, {'memory_max': 4 << 30}, 'physical core'),
                (LARGE, large, {'memory_max': 4 << 30}, 'memory.max'),
                (LARGE, large, {'swap_max': 1}, 'swap'),
                (LARGE, large, {'cpus': (1, 3), 'cores': ((1, 3),)}, 'physical core'),
                (LARGE, large, {'cpus': (0, 1, 2, 4), 'cores': ((0, 2), (1, 3), (4, 6))}, 'physical core'),
                (LARGE, large, {'cpus': (0, 1, 2, 4), 'cores': ((0, 2), (1, 3))}, 'physical core'),
                (LARGE, large, {'cores': ((0,), (1,), (2,), (3,))}, 'physical core')):
            with self.subTest(size=size, change=change), self.assertRaisesRegex(box.Refused, word):
                box.check_limits(good._replace(**change), size)

    def test_affinity_reaches_every_thread_of_a_running_process(self):
        script = ('import sys, threading\n'
                  'stop = threading.Event()\n'
                  'threading.Thread(target=stop.wait, daemon=True).start()\n'
                  'print(flush=True)\n'
                  'sys.stdin.read()\n')
        cpu = {max(os.sched_getaffinity(0))}
        with subprocess.Popen([sys.executable, '-c', script], stdin=-1, stdout=-1) as proc:
            proc.stdout.readline()
            box.set_affinity(proc.pid, cpu)
            threads = os.listdir(f'/proc/{proc.pid}/task')
            self.assertEqual(len(threads), 2)
            self.assertEqual([os.sched_getaffinity(int(thread)) for thread in threads], [cpu, cpu])
            proc.stdin.close()
