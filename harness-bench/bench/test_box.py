import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from bench import box

PAIR = {0: (0, 2), 2: (0, 2), 1: (1, 3), 3: (1, 3)}


def tree(directory, files):
    for name, text in files.items():
        path = Path(directory, name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


class BoxTest(unittest.TestCase):
    def test_cpu_lists(self):
        self.assertEqual(box.parse_cpus('0-1,4,6-7\n'), (0, 1, 4, 6, 7))

    def test_picked_cores_need_both_threads_allowed(self):
        self.assertEqual(box.whole_cores({0, 1, 2, 3}, PAIR.get), (0, 1, 2, 3))
        with self.assertRaises(box.Refused):
            box.whole_cores({0, 2, 3}, PAIR.get)

    def test_every_box_records_the_adapter_pid_before_it_runs_the_adapter(self):
        for kind, first in (('none', '/bin/sh'), ('slurm', 'srun'), ('systemd', 'systemd-run')):
            with self.subTest(kind=kind):
                command = box.launch_command(kind, ['adapter', '--x'], '/p', (0, 1, 2, 3), 'u.scope')
                self.assertEqual(command[0], first)
                self.assertEqual(command[-5:], ['-c', 'echo $$ >"$0"; exec "$@"', '/p', 'adapter', '--x'])
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory, 'pid')
            proc = subprocess.run(box.wrap([sys.executable, '-c', 'import os; print(os.getpid())'], pidfile),
                                  capture_output=True, text=True, timeout=30)
            self.assertEqual(pidfile.read_text(), proc.stdout)

    def test_the_box_asks_for_two_whole_cores_and_the_selected_memory(self):
        for options, mib in (({}, 8192), ({'size': box.Size(32)}, 32768)):
            with self.subTest(mib=mib):
                slurm = box.launch_command('slurm', ['adapter'], '/p', **options)
                self.assertIn('-c4', slurm)
                self.assertIn(f'--mem={mib}M', slurm)
                self.assertIn('--cpu-bind=cores', slurm)
                systemd = box.launch_command('systemd', ['adapter'], '/p', (0, 1, 2, 3), 'u.scope', **options)
                self.assertIn(f'MemoryMax={mib}M', systemd)
                self.assertIn('MemorySwapMax=0', systemd)
                self.assertIn('AllowedCPUs=0,1,2,3', systemd)

    def test_limits_are_read_from_the_outermost_group_that_holds_the_size(self):
        cpus, cores = (0, 1, 2, 3), ((0, 2), (1, 3))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            size = box.Size(10)
            memory = str(size.memory_bytes)
            tree(root, {
                'cg/job/memory.max': str(32 << 30),
                'cg/job/step/user/memory.max': memory,
                'cg/job/step/user/memory.swap.max': '0',
                'cg/job/step/user/cpuset.cpus.effective': ','.join(map(str, cpus)),
                'cg/job/step/user/task/memory.max': memory,
                **{f'cpu/cpu{cpu}/topology/thread_siblings_list': ','.join(map(str, PAIR[cpu])) for cpu in cpus}})
            leaf = box.cgroup_of('1:cpu:/x\n0::/job/step/user/task\n', root / 'cg')
            group, limits = box.read_limits(leaf, root / 'cg', root / 'cpu', size=size)
            self.assertEqual(group, root / 'cg/job/step/user')
            self.assertEqual(limits, box.Limits(size.memory_bytes, 0, cpus, cores))
            box.check_limits(limits, size)
            with self.assertRaisesRegex(box.Refused, 'memory.max'):
                box.check_limits(limits)
            tree(root, {'cg/job/step/user/memory.max': 'max', 'cg/job/step/user/task/memory.max': 'max'})
            with self.assertRaisesRegex(box.Refused, 'limits memory'):
                box.read_limits(leaf, root / 'cg', root / 'cpu', size=size)

    def test_no_group_around_the_adapter_may_limit_memory_below_the_size(self):
        names = ('', 'job', 'job/step', 'job/step/user', 'job/step/user/task')
        exact = box.DEFAULT_SIZE.memory_bytes
        less, more = exact - 1, 2 * exact
        for case, limits, outermost in (
                ('equal at every level', (None, exact, exact, exact, exact), 'job'),
                ('unlimited around', (None, None, None, exact, None), 'job/step/user'),
                ('larger above', (more, more, more, exact, exact), 'job/step/user'),
                ('larger below', (None, None, exact, more, None), 'job/step'),
                ('tighter root', (less, None, None, exact, None), None),
                ('tighter parent', (None, less, None, exact, None), None),
                ('tighter between matches', (None, exact, less, exact, None), None),
                ('tighter task', (None, None, None, exact, less), None)):
            with self.subTest(case), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                tree(root, {str(Path(name, 'memory.max')): 'max' if limit is None else str(limit)
                            for name, limit in zip(names, limits)})
                if outermost:
                    self.assertEqual(box.limit_group(root / names[-1], root), root / outermost)
                else:
                    with self.assertRaisesRegex(box.Refused, 'below'):
                        box.limit_group(root / names[-1], root)

    def test_any_other_box_is_refused_with_what_is_wrong(self):
        good = box.Limits(8 << 30, 0, (0, 1, 2, 3), ((0, 2), (1, 3)))
        for change, word in (
                ({'memory_max': None}, 'memory.max'),
                ({'memory_max': 4 << 30}, 'memory.max'),
                ({'swap_max': None}, 'swap'),
                ({'swap_max': 1}, 'swap'),
                ({'cpus': (1, 3), 'cores': ((1, 3),)}, 'physical core'),
                ({'cpus': (0, 1, 2, 4), 'cores': ((0, 2), (1, 3), (4, 6))}, 'physical core'),
                ({'cpus': (0, 1, 2, 4), 'cores': ((0, 2), (1, 3))}, 'physical core'),
                ({'cores': ((0,), (1,), (2,), (3,))}, 'physical core')):
            with self.subTest(change=change), self.assertRaisesRegex(box.Refused, word):
                box.check_limits(good._replace(**change))

    def test_membership_requires_every_live_group_and_skips_departed_children(self):
        group = Path(self.enterContext(tempfile.TemporaryDirectory()))
        child = group / 'sub'
        tree(group, {'cgroup.procs': '1', 'sub/cgroup.procs': '2\n2', 'sub/leaf/cgroup.procs': '3'})
        self.assertCountEqual(box.members(group), [1, 2, 3])
        scan = os.scandir

        def denied(path):
            if Path(path) == child:
                raise PermissionError('traversal denied')
            return scan(path)

        with mock.patch.object(os, 'scandir', denied), self.assertRaises(PermissionError):
            box.members(group)
        (child / 'cgroup.procs').unlink()
        with self.assertRaises(FileNotFoundError):
            box.members(group)
        read = Path.read_text

        def departing(path):
            if path == child / 'leaf/cgroup.procs':
                path.unlink()
                path.parent.rmdir()
            return read(path)

        (child / 'cgroup.procs').write_text('2')
        with mock.patch.object(Path, 'read_text', departing):
            self.assertCountEqual(box.members(group), [1, 2])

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
