import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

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

    def test_a_core_pair_needs_both_threads_allowed(self):
        self.assertEqual(box.core_pair({0, 1, 2, 3}, PAIR.get), (1, 3))
        self.assertEqual(box.core_pair({0, 2, 3}, PAIR.get), (0, 2))
        with self.assertRaises(box.Refused):
            box.core_pair({0, 1}, PAIR.get)

    def test_every_box_records_the_adapter_pid_before_it_runs_the_adapter(self):
        for kind, first in (('none', '/bin/sh'), ('slurm', 'srun'), ('systemd', 'systemd-run')):
            with self.subTest(kind=kind):
                command = box.launch_command(kind, ['adapter', '--x'], '/p', (1, 3), 'u.scope')
                self.assertEqual(command[0], first)
                self.assertEqual(command[-5:], ['-c', 'echo $$ >"$0"; exec "$@"', '/p', 'adapter', '--x'])
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory, 'pid')
            proc = subprocess.run(box.wrap([sys.executable, '-c', 'import os; print(os.getpid())'], pidfile),
                                  capture_output=True, text=True, timeout=30)
            self.assertEqual(pidfile.read_text(), proc.stdout)

    def test_limits_are_read_from_the_outermost_group_that_holds_four_gibibytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tree(root, {
                'cg/job/memory.max': str(8 << 30),
                'cg/job/step/user/memory.max': str(4 << 30),
                'cg/job/step/user/memory.swap.max': '0',
                'cg/job/step/user/cpuset.cpus.effective': '1,3',
                'cg/job/step/user/task/memory.max': str(4 << 30),
                'cpu/cpu1/topology/thread_siblings_list': '1,3\n'})
            leaf = box.cgroup_of('1:cpu:/x\n0::/job/step/user/task\n', root / 'cg')
            group, limits = box.read_limits(leaf, root / 'cg', root / 'cpu')
            self.assertEqual(group, root / 'cg/job/step/user')
            self.assertEqual(limits, box.Limits(4 << 30, 0, (1, 3), (1, 3)))
            box.check_limits(limits)
            tree(root, {'cg/job/step/user/memory.max': 'max', 'cg/job/step/user/task/memory.max': 'max'})
            with self.assertRaisesRegex(box.Refused, 'limits memory'):
                box.read_limits(leaf, root / 'cg', root / 'cpu')

    def test_any_other_box_is_refused_with_what_is_wrong(self):
        good = box.Limits(4 << 30, 0, (1, 3), (1, 3))
        for change, word in (({'memory_max': None}, 'memory.max'), ({'swap_max': None}, 'swap'),
                             ({'cpus': (0, 1), 'siblings': (0, 2)}, 'one core'),
                             ({'cpus': (1,), 'siblings': (1,)}, 'one core')):
            with self.subTest(change=change), self.assertRaisesRegex(box.Refused, word):
                box.check_limits(good._replace(**change))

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
