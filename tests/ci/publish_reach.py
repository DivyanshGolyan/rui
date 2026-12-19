import json
import sys
from pathlib import Path

import unit_reach
from select_tests import FIXTURES


def read_map(path, sha, key, expected):
    data = json.loads(path.read_text())
    if data['commit'] != sha or data[key].keys() != expected.keys():
        raise ValueError(f'{path.name}: wrong commit or inventory')
    if not isinstance(data['failed'], list) or not set(data['failed']) <= expected.keys():
        raise ValueError(f'{path.name}: unknown failures')
    return data


def check_leg(leg, data):
    tests = data['tests']
    names = tests + data['unrecorded']
    if not names or len(set(names)) != len(names) or unit_reach.inventory_digest(names) != data['inventory']:
        raise ValueError(f'{leg}: test inventory mismatch')
    if not data['functions'] and tests:
        raise ValueError(f'{leg}: no function coverage')
    for functions in data['functions'].values():
        for indexes in functions.values():
            if not indexes or any(type(i) is not int or not 0 <= i < len(tests) for i in indexes):
                raise ValueError(f'{leg}: invalid test index')


def publish(source, output, sha, outcome):
    fixtures = read_map(source / 'fixture-reach.json', sha, 'fixtures', FIXTURES)
    if not any(fixtures['fixtures'].values()):
        raise ValueError('no fixture coverage')
    for files in fixtures['fixtures'].values():
        for names in files.values():
            if not isinstance(names, list) or not all(isinstance(name, str) for name in names):
                raise ValueError('invalid fixture functions')
    if fixtures['failed']:
        print(f"::warning::Failed fixtures: {fixtures['failed']}")
    if outcome == 'success':
        units = read_map(source / unit_reach.MAP, sha, 'legs', unit_reach.LEGS)
        for leg, data in units['legs'].items():
            check_leg(leg, data)
        failure = units['failed']
    elif outcome == 'failure':
        failure = outcome
    else:
        raise ValueError(f'unexpected unit recorder outcome: {outcome}')
    output.mkdir()
    if failure:
        fixtures['unit_failure'] = failure
        print(f'::warning::Unit recording failed ({failure}). Publishing fixtures only. Run zig build test.')
    else:
        (output / unit_reach.MAP).write_bytes((source / unit_reach.MAP).read_bytes())
    (output / 'fixture-reach.json').write_text(json.dumps(fixtures) + '\n')


if __name__ == '__main__':
    publish(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4])
