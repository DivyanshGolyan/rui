SEEDS = ('round-1-a', 'round-1-b', 'round-1-c')
FIND_SEED = 'round-1-find'
START = 100
MAX = 5000
RETRIES = 3


def find_levels(start=START, top=MAX):
    if not 1 <= start <= top:
        raise ValueError(f'levels need 1 <= start <= max, not {start} and {top}')
    levels = [start]
    while levels[-1] < top:
        levels.append(min(top, -(-levels[-1] * 3 // 2)))
    return levels


def confirm_levels(first, failing):
    levels = [max(1, first)]
    while levels[-1] <= failing:
        levels.append(-(-levels[-1] * 105 // 100))
    return levels


def of(results, seed):
    return [result for result in results if result['seed'] == seed]


def decided(results):
    return next((result for result in reversed(results) if result['outcome'] != 'invalid'), None)


def finished(results, seed):
    mine = of(results, seed)
    return bool(mine) and mine[-1]['outcome'] != 'invalid'


def failed_first(result):
    return result['passed'] == 0 and not result['files_wrong'] and result['levels_planned'][0] > 1


def next_find(results, start=START, top=MAX):
    found = of(results, FIND_SEED)
    if decided(found) or len(found) > RETRIES:
        return None
    return find_levels(start, top)


def next_confirm(results, seed):
    find = decided(of(results, FIND_SEED))
    if not find:
        raise ValueError('no finished find run')
    mine = of(results, seed)
    failing = find['broke_at'] or find['passed']
    last = decided(mine)
    if sum(result['outcome'] == 'invalid' for result in mine) > RETRIES or last and not failed_first(last):
        return None
    if last:
        return confirm_levels(last['levels_planned'][0] * 3 // 4, failing)
    return confirm_levels(find['passed'] * 9 // 10 if find['passed'] else failing * 3 // 4, failing)


def next_run(results, start=START, top=MAX):
    if levels := next_find(results, start, top):
        return FIND_SEED, levels
    if not decided(of(results, FIND_SEED)):
        return None
    for seed in SEEDS:
        if levels := next_confirm(results, seed):
            return seed, levels
    return None


def score(results):
    if not decided(of(results, FIND_SEED)):
        return {'score': None, 'reason': 'no finished find run'}
    confirmed = {}
    for seed in SEEDS:
        last = decided(of(results, seed))
        if not last or failed_first(last):
            return {'score': None, 'reason': f'seed {seed} has no finished confirm run'}
        confirmed[seed] = last
    lowest = min(confirmed.values(), key=lambda result: result['passed'])
    return {'score': lowest['passed'], 'broke_at': lowest['broke_at'], 'broke_rule': lowest['broke_rule'],
            'passed_by_seed': {seed: result['passed'] for seed, result in confirmed.items()}, 'reason': None}
