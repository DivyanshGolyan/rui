"""Run two compatible acceptance groups on one hosted Linux worker."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import traceback

from qualification import isolated_lane
from steps import record_failure


SCRIPT = str(Path(__file__).resolve())


def mount_and_drop(uid, gid, temporary, root, interpreter, *command):
    for arguments in (('--make-rprivate', '/'), ('--bind', f'{root}/tmp', '/tmp'),
                      ('--bind', f'{root}/fixture-tmp', temporary)):
        subprocess.run(['mount', *arguments], check=True)
    # sudo discards the caller's environment. Restore the per-lane environment
    # only as the ordinary runner user, after establishing the mount namespace.
    os.execvp('setpriv', ['setpriv', '--reuid', uid, '--regid', gid, '--init-groups',
                         interpreter, '-B', SCRIPT, 'init', f'{root}/env.json', *command])


def init(environment, *command):
    if os.getpid() != 1 or os.getuid() == 0:
        raise ValueError('isolated fixture init needs a private PID namespace and the runner UID')
    env = json.loads(Path(environment).read_text())
    Path(environment).unlink()
    # PID 1 drops any signal it has no handler for, so the handlers exist
    # before the child does; a signal that arrives before the child is known
    # waits in `early` and is forwarded once it is.
    child = None
    early = []

    def forward(signum, _frame):
        if child is None:
            early.append(signum)
            return
        try:
            os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass

    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, forward)
    child = subprocess.Popen(command, env=env, start_new_session=True)
    for signum in early:
        forward(signum, None)
    # Several process fixtures verify that a terminated process group actually
    # disappears. Reap orphaned children while the named fixture runs.
    while True:
        pid, status = os.waitpid(-1, 0)
        if pid == child.pid:
            code = os.waitstatus_to_exitcode(status)
            return code if code >= 0 else 128 - code


def lanes(groups):
    if tuple(isolated_lane(group) for group in groups) not in (('processes', 'settings'), ('cli', 'typescript')):
        raise ValueError('isolated suites require two compatible acceptance groups')
    return groups


def group_command(group, env):
    processes = group['part'] == 'execution'
    command = [sys.executable, '-B', 'tests/ci/run_selected.py', json.dumps(group['targets']),
               '--check-part', 'processes' if processes else 'all', '--ci-artifacts', '.zig-cache/o/ci-compiled',
               '--quarantine', env['QUARANTINE']]
    if processes and env.get('RUNTIME_PLAN'):
        command.extend(('--runtime-plan', env['RUNTIME_PLAN']))
    if env.get('CLOCK_WITNESSES'):
        command.append('--parallel-clock-witnesses')
    if env.get('RETRY'):
        command.append('--retry')
    return command


def run_group(group, command, temporary, root):
    name = group['name']
    if not re.fullmatch(r'[a-z][a-z0-9+-]*', name):
        raise ValueError('invalid isolated group name')
    lane_name = isolated_lane(group)
    lane = root / lane_name
    lane.mkdir()
    for directory in ('tmp', 'fixture-tmp', 'home'):
        (lane / directory).mkdir()
    env = os.environ.copy()
    for key in ('GH_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN'):
        env.pop(key, None)
    if lane_name == 'processes':
        for key in ('RUI_TEST_REQUIRE_ENGINES', 'RUI_TEST_MYSQL_ROOT_PASSWORD', 'RUI_TEST_MYSQL_SOCKET',
                    'RUI_TEST_MYSQL_RECORD'):
            env.pop(key, None)
    if lane_name == 'typescript':
        env.setdefault('npm_config_cache', str(Path(env['HOME']) / '.npm'))
    env.update(HOME=str(lane / 'home'), RUNNER_TEMP=str(lane), GITHUB_STEP_SUMMARY=str(lane / 'summary.md'),
               RUI_FAILURE_ARTIFACTS=str(Path(env['RUI_FAILURE_ARTIFACTS']) / name))
    state = lane / 'env.json'
    with os.fdopen(os.open(state, os.O_WRONLY | os.O_CREAT | os.O_EXCL, stat.S_IRUSR | stat.S_IWUSR), 'w') as output:
        json.dump(env, output)
    invocation = ['sudo', '-n', 'unshare', '--mount', '--pid', '--fork', '--mount-proc', '--kill-child=TERM',
                  '/usr/bin/python3', '-B', SCRIPT, 'enter', str(os.getuid()), str(os.getgid()), temporary,
                  str(lane), sys.executable, *command]
    log = lane / 'output.log'
    try:
        with log.open('w') as output:
            code = subprocess.run([sys.executable, '-B', 'tests/ci/case_deadline.py', '2100', *invocation],
                                  stdout=output, stderr=subprocess.STDOUT).returncode
    finally:
        state.unlink(missing_ok=True)
    return code, log.read_text(errors='replace'), lane / 'summary.md'


def report(pending, summary_path):
    failed = False
    for name, command, worker in pending:
        try:
            code, output, summary = worker.result()
        except OSError:
            # Failure to establish a lane is still a failed named gate.
            code, output, summary = 1, traceback.format_exc(), None
        print(f'::group::{name}: {shlex.join(command)}', flush=True)
        print(output, end='', flush=True)
        print('::endgroup::', flush=True)
        if summary_path and summary is not None and summary.is_file():
            with open(summary_path, 'a') as combined:
                print(summary.read_text(), file=combined)
        if code:
            replay = command[:]
            if '--runtime-plan' in replay:
                index = replay.index('--runtime-plan')
                del replay[index:index + 2]
            record_failure(name, replay, output)
            print(f'::error::{name} failed (exit {code})', flush=True)
            failed = True
    return int(failed)


def main():
    env = os.environ
    groups = lanes(json.loads(env['PACKED_GROUPS']))
    temporary = str(Path(env['TMPDIR']).resolve(strict=True))
    with (tempfile.TemporaryDirectory(prefix='rui-isolated-', dir=env['RUNNER_TEMP']) as directory,
          ThreadPoolExecutor(max_workers=2) as workers):
        pending = []
        for group in groups:
            command = group_command(group, env)
            worker = workers.submit(run_group, group, command, temporary, Path(directory))
            pending.append((group['name'], command, worker))
        return report(pending, env.get('GITHUB_STEP_SUMMARY'))


if __name__ == '__main__':
    if sys.argv[1:] and sys.argv[1] == 'enter':
        mount_and_drop(*sys.argv[2:])
    elif sys.argv[1:] and sys.argv[1] == 'init':
        raise SystemExit(init(*sys.argv[2:]))
    else:
        raise SystemExit(main())
