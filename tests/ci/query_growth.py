import hashlib
import mmap
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

import trusted_main
from unit_reach import leg_environment

ROOT = Path(__file__).resolve().parents[2]
LIST = 'tests/ci/query_growth.txt'


def inventory(binary):
    with open(binary, 'rb') as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        return {hashlib.sha256(sql).hexdigest()[:10]: sql.decode() for sql in
                re.findall(rb'rui-growth\x1f([^\x00\x1c]+)\x1c', data)}


def evaluate(engine, output, statements, allowed):
    slack = {'sqlite': 128, 'mysql': 32}[engine]
    calls = {}
    for line in output.splitlines():
        if line.startswith('CASE ') or '...CASE ' in line:
            size, fixture, name = line.partition('CASE ')[2].split(maxsplit=2)
        elif line.startswith('W '):
            _, key, steps, rows = line.split()
            if key in statements:
                pair = calls.setdefault((key, fixture, name), {})
                rate = int(steps) / max(1, int(rows))
                pair[size] = max(pair.get(size, ()), (rate, f'{steps}/{rows}'))
    covered, found = {}, {}
    for (key, fixture, name), pair in calls.items():
        if len(pair) != 2:
            continue
        covered[key] = name
        (small, a), (large, b) = pair['32'], pair['512']
        if large > 2 * small + slack:
            pin = f'{engine} {key} {fixture}'
            detail = (f'in {name}: work/rows {a} at 32 -> {b} at 512. Work per row {large:g} exceeds '
                      f'{allowed.get(pin, 2 * small + slack):g}. Bound the lookup to the requested chat. {statements[key][:240]}')
            found[pin] = max(found.get(pin, ()), (large, detail))
    if not covered:
        raise ValueError(f'No paired {engine} measurements. Check the test-store binary and replay selection.')
    for key in statements.keys() - covered.keys():
        found[f'{engine} {key} uncovered'] = (0, f'Add a test running this SQL at both sizes to waiting_cases '
                                             f'or mixed_cases in src/store/neighbours.zig: {statements[key][:240]}')
    print(f'{engine}: {len(covered)}/{len(statements)} statements paired', flush=True)
    errors = [f'{pin} {detail}' for pin, (rate, detail) in found.items() if rate > allowed.get(pin, -1)]
    for pin in allowed.keys() - found.keys():
        owner, key, _ = pin.split()
        if owner == engine or key not in statements:
            errors.append(f'Remove {pin} from {LIST}. {covered.get(key, "No current pair")}.')
    return errors


def limits(lines, base):
    allowed = {}
    for line in lines:
        entry = re.fullmatch(r'((?:sqlite|mysql) [0-9a-f]+ (?:waiting|mixed|uncovered))(?: ([1-9]\d*) #[1-9]\d*)?', line)
        if not entry or entry[1].endswith('uncovered') != (entry[2] is None):
            raise ValueError(f'{LIST}: use engine hash fixture bound #issue or engine hash uncovered, got {line}')
        if entry[1] in allowed:
            raise ValueError(f'{LIST}: duplicate entry {entry[1]}')
        allowed[entry[1]] = int(entry[2] or 0)
    if base is not None and (added := set(lines) - set(base.splitlines())):
        raise ValueError(f'{LIST} may only shrink. Cover the statement or fix the lookup instead of adding {sorted(added)}')
    return allowed


def check(binary, engine, scratch=None):
    start = time.monotonic()
    base = trusted_main.text(ROOT, trusted_main.merge_base(ROOT), LIST) if engine == 'sqlite' else None
    allowed = limits((ROOT / LIST).read_text().splitlines(), base)
    env = dict(leg_environment(engine, os.environ), RUI_UNIT_ONLY='store.neighbours.', RUI_NEIGHBOURS=engine)
    env.pop('RUI_UNIT_NAMES', None)
    env.pop('RUI_TEST_MYSQL_RECORD', None)
    with tempfile.TemporaryDirectory(dir=scratch) as cwd:
        run = subprocess.run([Path(binary).resolve()], env=env, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if run.returncode:
        raise ValueError(f'{engine} replay failed: {run.stdout.rpartition("CASE ")[-1]}')
    errors = evaluate(engine, run.stdout, inventory(binary), allowed)
    print(f'{engine} neighbour replay took {time.monotonic() - start:.2f}s', flush=True)
    if errors:
        raise ValueError('\n'.join(errors))
