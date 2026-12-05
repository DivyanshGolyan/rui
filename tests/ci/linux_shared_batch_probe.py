"""Compare the real combined acceptance graph with two isolated fixture lanes."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import time


TARGETS = (
    'chatgpt-login-integration', 'codex-credential-integration', 'deep-modules',
    'human-cli-integration', 'measurement-check', 'public-parts-integration',
    'skills-integration', 'test-logic', 'ts-client',
)
LANES = {
    'cli-and-companions': [target for target in TARGETS if target != 'ts-client'],
    'typescript': ['ts-client'],
}
CONTROLLER = str(Path('tests/ci/isolated_linux_suites.py').resolve())


def execute(targets, name, arm):
    lane = arm / name
    lane.mkdir()
    for subdir in ('tmp', 'fixture-tmp', 'home'):
        (lane / subdir).mkdir()
    env = dict(os.environ)
    for key in ('GH_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN'):
        env.pop(key, None)
    env.update(
        HOME=str(lane / 'home'),
        RUNNER_TEMP=str(lane),
        RUI_FAILURE_ARTIFACTS=str(lane / 'failures'),
        GITHUB_STEP_SUMMARY=str(lane / 'summary.md'),
        npm_config_cache=os.environ.get('npm_config_cache', str(Path(os.environ['HOME']) / '.npm')),
    )
    state = lane / 'env.json'
    state.write_text(json.dumps(env))
    state.chmod(0o600)
    command = [sys.executable, '-B', 'tests/ci/run_selected.py', json.dumps(targets),
               '--ci-artifacts', '.zig-cache/o/ci-compiled', '--quarantine', 'off', '--parallel-clock-witnesses']
    namespace = ['sudo', '-n', 'unshare', '--mount', '--pid', '--fork', '--mount-proc', '--kill-child=TERM',
                 '/usr/bin/python3', '-B', CONTROLLER, 'enter', str(os.getuid()), str(os.getgid()),
                 str(Path(env['TMPDIR']).resolve(strict=True)), str(lane), sys.executable, *command]
    start = time.monotonic()
    output = lane / 'acceptance.log'
    try:
        with output.open('w') as log:
            code = subprocess.run([sys.executable, '-B', 'tests/ci/case_deadline.py', '1200', *namespace],
                                  stdout=log, stderr=subprocess.STDOUT).returncode
    finally:
        state.unlink(missing_ok=True)
    return {'name': name, 'targets': list(targets), 'code': code, 'seconds': time.monotonic() - start,
            'log': str(output)}


def main():
    directory, order = Path(sys.argv[1]), sys.argv[2]
    records = {}
    for mode in (('serial', 'parallel') if order == 'serial-first' else ('parallel', 'serial')):
        arm = directory / mode
        arm.mkdir(parents=True)
        start = time.monotonic()
        if mode == 'serial':
            outcomes = [execute(TARGETS, 'shared', arm)]
        else:
            with ThreadPoolExecutor(max_workers=2) as workers:
                lanes = [workers.submit(execute, targets, name, arm) for name, targets in LANES.items()]
                outcomes = [lane.result() for lane in lanes]
        records[mode] = dict(seconds=time.monotonic() - start, lanes=outcomes)
        for outcome in outcomes:
            print(f"::group::{mode} {outcome['name']}", flush=True)
            print(Path(outcome['log']).read_text(errors='replace'), end='', flush=True)
            print('::endgroup::', flush=True)
        print(json.dumps({mode: records[mode]}), flush=True)
    (directory / 'timing.json').write_text(json.dumps(records, indent=2) + '\n')
    return int(any(lane['code'] for mode in records.values() for lane in mode['lanes']))


if __name__ == '__main__':
    raise SystemExit(main())
