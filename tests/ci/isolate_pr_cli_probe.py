"""Run one existing CLI acceptance command in a private fixture namespace."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run():
    env = os.environ.copy()
    for key in ('GH_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN'):
        env.pop(key, None)
    old_temp = env['RUNNER_TEMP']
    external = Path(env.pop('RUI_CI_CLI_NAMESPACE'))
    fixture_temp = str(Path(env['TMPDIR']).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='rui-pr-cli-', dir=old_temp) as root:
        lane = Path(root)
        for directory in ('tmp', 'fixture-tmp', 'home'):
            (lane / directory).mkdir()
        env.update(HOME=str(lane / 'home'), RUNNER_TEMP=str(lane),
                   GITHUB_STEP_SUMMARY=str(lane / 'summary.md'),
                   RUI_FAILURE_ARTIFACTS=str(Path(env['RUI_FAILURE_ARTIFACTS']) / 'human-cli'))
        state = lane / 'env.json'
        with os.fdopen(os.open(state, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'w') as out:
            json.dump(env, out)
        code = subprocess.run(['sudo', '-n', 'unshare', '--mount', '--pid', '--fork', '--mount-proc',
                               '--kill-child=TERM', '/usr/bin/python3', '-B', str(external), 'enter',
                               str(os.getuid()), str(os.getgid()), fixture_temp, str(lane), sys.executable,
                               *sys.argv[1:]]).returncode
        return code


if __name__ == '__main__':
    raise SystemExit(run())
