import hashlib
import mmap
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


def case_peaks(engine, output, statements):
    cases, problems = {}, []
    peaks = None
    for line in output.splitlines():
        if line.startswith('CASE ') or '...CASE ' in line:
            header = line.partition('CASE ')[2]
            peaks = {}
            match = re.fullmatch(r'\s*(32|512)\s+(waiting|mixed)\s+(\S.*)', header)
            if not match:
                problems.append(f'{engine}: unexpected CASE {header}')
                continue
            size, fixture, name = match.groups()
            pair = cases.setdefault((fixture, name), {})
            if size in pair:
                problems.append(f'{engine}: duplicate CASE {header}')
                continue
            pair[size] = peaks
        elif line.startswith('W '):
            if peaks is None:
                problems.append(f'{engine}: work before the first CASE: {line}')
                continue
            _, key, steps, rows = line.split()
            if key not in statements:
                problems.append(f'{engine}: CASE {header} ran statement {key}, which the test-store binary does not list')
                continue
            rate = int(steps) / max(1, int(rows))
            peaks[key] = max(peaks.get(key, ()), (rate, f'{steps}/{rows}'))
    return cases, problems


def evaluate(engine, output, statements, allowed):
    slack = {'sqlite': 128, 'mysql': 32}[engine]
    cases, problems = case_peaks(engine, output, statements)
    covered, found = {}, {}
    for (fixture, name), pair in cases.items():
        if len(pair) != 2:
            missing = '512' if '32' in pair else '32'
            problems.append(f'{engine}: missing CASE {missing} {fixture} {name}')
            continue
        for key, (small, a) in pair['32'].items():
            if key not in pair['512']:
                continue
            covered[key] = name
            large, b = pair['512'][key]
            if large > 2 * small + slack:
                pin = f'{engine} {key} {fixture}'
                detail = (f'in {name}: work/rows {a} at 32 -> {b} at 512. Work per row {large:g} exceeds '
                          f'{allowed.get(pin, 2 * small + slack):g}. Bound the lookup to the requested chat. {statements[key][:240]}')
                found[pin] = max(found.get(pin, ()), (large, detail))
    if not covered:
        problems.append(f'No paired {engine} measurements. Check the test-store binary and replay selection.')
        raise ValueError('\n'.join(problems))
    print(f'{engine}: {len(covered)}/{len(statements)} statements paired', flush=True)
    errors = [f'{pin} {detail}' for pin, (rate, detail) in found.items() if rate > allowed.get(pin, -1)]
    for pin in allowed.keys() - found.keys():
        owner, key, _ = pin.split()
        if owner == engine or key not in statements:
            errors.append(f'Remove {pin} from {LIST}. {covered.get(key, "No current pair")}.')
    if problems:
        raise ValueError('\n'.join(problems + errors))
    return errors


def limits(lines, base):
    allowed = {}
    for line in lines:
        entry = re.fullmatch(r'((?:sqlite|mysql) [0-9a-f]+ (?:waiting|mixed)) ([1-9]\d*) #[1-9]\d*', line)
        if not entry:
            raise ValueError(f'{LIST}: use engine hash fixture bound #issue, got {line}')
        if entry[1] in allowed:
            raise ValueError(f'{LIST}: duplicate entry {entry[1]}')
        allowed[entry[1]] = int(entry[2])
    if base is not None:
        if len(lines) > len(base.splitlines()):
            raise ValueError(f'{LIST} may only shrink. Fix the lookup instead of adding an entry')
        for pin, ceiling in limits(base.splitlines(), None).items():
            if allowed.get(pin, 0) > ceiling:
                raise ValueError(f'{LIST}: {pin} may not rise above {ceiling}. Fix the lookup instead')
    return allowed


def check(binary, engine, environ, scratch=None):
    start = time.monotonic()
    base = trusted_main.text(ROOT, trusted_main.merge_base(ROOT), LIST) if engine == 'sqlite' else None
    allowed = limits((ROOT / LIST).read_text().splitlines(), base)
    env = dict(leg_environment(engine, environ), RUI_UNIT_ONLY='store.neighbours.', RUI_NEIGHBOURS=engine)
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
