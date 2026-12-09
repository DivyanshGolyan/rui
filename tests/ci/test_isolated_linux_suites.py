"""Exercise the paired runner's real namespace and per-gate verdicts."""
from concurrent.futures import Future
from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import isolated_linux_suites as isolated
from steps import failures


@unittest.skipUnless(sys.platform == 'linux', 'requires Linux namespaces')
class NamespaceInitTest(unittest.TestCase):
    def namespace(self, program):
        if os.getuid() == 0:
            self.skipTest('the gate runs as the ordinary runner UID; init refuses root')
        unshare = ['unshare', '--pid', '--fork', '--mount-proc', '--kill-child=TERM']
        invocations = [[*unshare, '--user', '--map-current-user']]
        if shutil.which('sudo'):
            invocations.append(['sudo', '-n', *unshare, 'setpriv', '--reuid', str(os.getuid()),
                                '--regid', str(os.getgid()), '--init-groups'])
        # Use the same PID1 and ordinary runner UID as the actual hosted gate.
        for invocation in invocations:
            probe = subprocess.run([*invocation, '/usr/bin/true'], capture_output=True, timeout=5)
            if probe.returncode == 0:
                break
        else:
            reason = probe.stderr.decode(errors='replace').strip()
            if os.environ.get('GITHUB_ACTIONS') == 'true':
                self.fail(f'hosted worker cannot create a PID namespace: {reason}')
            self.skipTest(reason)
        with tempfile.TemporaryDirectory() as root:
            state = Path(root) / 'env.json'
            state.write_text(json.dumps(dict(os.environ)))
            result = subprocess.run([*invocation, sys.executable, '-B', isolated.SCRIPT, 'init', str(state),
                                     sys.executable, '-B', '-c', program], capture_output=True, text=True, timeout=10)
            self.assertFalse(state.exists())
            return result

    def test_orphan_is_reaped_and_the_named_gate_exit_survives(self):
        result = self.namespace("""
import os
import select
read_pid, write_pid = os.pipe()
release, hold = os.pipe()
helper = os.fork()
if helper == 0:
    child = os.fork()
    if child == 0:
        os.close(hold)
        os.read(release, 1)
        assert os.getppid() == 1
        os._exit(12)
    os.write(write_pid, str(child).encode())
    os._exit(2)
child = int(os.read(read_pid, 32))
assert os.waitstatus_to_exitcode(os.waitpid(helper, 0)[1]) == 2
descriptor = os.pidfd_open(child)
poll = select.poll()
poll.register(descriptor, select.POLLHUP)
os.close(hold)
assert poll.poll(5000) == [(descriptor, select.POLLHUP)]
raise SystemExit(7)
""")
        self.assertEqual(result.returncode, 7, result.stdout + result.stderr)

    def test_termination_signals_reach_the_gate(self):
        result = self.namespace("""
import os
import signal

# Wait for the interrupt with it blocked: a handler plus pause() hangs when the signal lands
# between the handler check and the pause call. SIGTERM's default action needs no handler.
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT})
os.kill(1, signal.SIGINT)
signal.sigwait({signal.SIGINT})
print('interrupt reached gate', flush=True)
os.kill(1, signal.SIGTERM)
while True:
    signal.pause()
""")
        self.assertEqual(result.returncode, 143, result.stdout + result.stderr)
        self.assertEqual(result.stdout, 'interrupt reached gate\n')


class PairedVerdictTest(unittest.TestCase):
    def test_each_gate_reports_its_own_verdict_and_replay(self):
        groups = [{'name': 'full-execution', 'part': 'execution', 'targets': ['check-full']},
                  {'name': 'settings', 'part': 'all', 'targets': ['host-status-integration', 'settings-integration']}]
        for codes in ((0, 0), (7, 0), (0, 8), (7, 8), (None, 8)):
            with self.subTest(codes=codes), tempfile.TemporaryDirectory() as root:
                combined = Path(root) / 'summary.md'
                env = dict(QUARANTINE='[]', RUNTIME_PLAN='/temporary/release-runtime')
                pending = []
                for group, code in zip(groups, codes, strict=True):
                    name = group['name']
                    outcome = Future()
                    if code is None:
                        outcome.set_exception(OSError(f'{name} namespace unavailable'))
                    else:
                        summary = Path(root) / f'{name}.md'
                        summary.write_text(f'{name} summary\n')
                        outcome.set_result((code, f'{name} diagnostic\n', summary))
                    pending.append((name, isolated.group_command(group, env), outcome))

                printed = StringIO()
                old_temp = os.environ.get('RUNNER_TEMP')
                os.environ['RUNNER_TEMP'] = root
                try:
                    with redirect_stdout(printed):
                        self.assertEqual(isolated.report(pending, combined), int(codes != (0, 0)))
                finally:
                    if old_temp is None:
                        del os.environ['RUNNER_TEMP']
                    else:
                        os.environ['RUNNER_TEMP'] = old_temp
                entries = failures(Path(root) / 'rui-failed-steps.jsonl')
                failed = [(group, code) for group, code in zip(groups, codes, strict=True) if code != 0]
                self.assertEqual([entry['name'] for entry in entries], [group['name'] for group, _ in failed])
                for entry, (group, code) in zip(entries, failed, strict=True):
                    message = 'namespace unavailable' if code is None else 'diagnostic'
                    self.assertTrue(any(f"{group['name']} {message}" in line for line in entry['excerpt']))
                    self.assertEqual(json.loads(entry['argv'][3]), group['targets'])
                    self.assertNotIn('--runtime-plan', entry['argv'])
                for group, code in zip(groups, codes, strict=True):
                    name = group['name']
                    if code is not None:
                        self.assertIn(f'{name} diagnostic', printed.getvalue())
                        self.assertIn(f'{name} summary', combined.read_text())


if __name__ == '__main__':
    unittest.main()
