"""Measure one portable inventory supplying tests shared with the native root."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from build_artifact import compile_command
from unit_test_metadata import query

TARGETS = ['test-logic', 'test-native']


def native_inventory(prefix):
    return set(query(prefix / 'bin/unit-native-tests'))


def portable_inventory(prefix):
    return set(query(prefix / 'bin/test-logic_tests'))


def build(prefix, omit=()):
    command = [*compile_command(TARGETS), '--prefix', str(prefix), '--summary', 'all']
    if omit:
        command.append('-Dnative-core-trial-omit=' + ','.join(omit))
    before = time.monotonic()
    subprocess.run(['/usr/bin/time', '-l', *command], check=True)
    print(f'{prefix.name} producer work: {time.monotonic() - before:.3f}s', flush=True)


def run(prefix):
    before = time.monotonic()
    subprocess.run([sys.executable, '-B', 'tests/ci/run_selected.py', json.dumps(TARGETS),
                    '--ci-artifacts', str(prefix / 'bin')], check=True)
    print(f'{prefix.name} acceptance: {time.monotonic() - before:.3f}s', flush=True)


def main():
    owners = json.loads(Path(__file__).with_suffix('.json').read_text())
    for owner in owners:
        path = Path(owner['source'])
        if hashlib.sha256(path.read_bytes()).hexdigest() != owner['sha256']:
            raise ValueError(f'Changed portable trial input: {path}')
    with tempfile.TemporaryDirectory(prefix='rui-portable-native-', dir=os.environ['RUNNER_TEMP']) as directory:
        root = Path(directory)
        for targets, extra in [(['test-logic'], []),
                               (['test-native'], ['-Dtest-filter=the hidden serve options narrow a Host'])]:
            subprocess.run([*compile_command(targets), '--prefix', str(root / 'warm'), '--summary', 'all', *extra], check=True)
        control, treatment = root / 'control', root / 'shared'
        build(treatment, [owner['source'].removeprefix('src/') for owner in owners])
        build(control)
        complete = native_inventory(control)
        reduced = native_inventory(treatment)
        portable = portable_inventory(control)
        prefixes = tuple(owner['prefix'] for owner in owners)
        shared = {name for name in portable if name.startswith(prefixes)}
        if len(shared) < 650 or portable != portable_inventory(treatment) or complete - reduced != shared or reduced - complete:
            raise ValueError('The shared compile changed the required test inventory')
        if (complete | portable) != (reduced | portable):
            raise ValueError('The shared compile lost a test obligation')
        report = {'control_native': sorted(complete), 'reduced_native': sorted(reduced),
                  'portable': sorted(portable), 'shared': sorted(shared)}
        Path(os.environ['RUNNER_TEMP'], 'portable-native-trial.json').write_text(json.dumps(report, indent=2) + '\n')
        print(f'Native {len(complete)} → {len(reduced)} tests, portable {len(portable)}, shared {len(shared)}', flush=True)
        for prefix in (control, treatment):
            run(prefix)


if __name__ == '__main__':
    main()
