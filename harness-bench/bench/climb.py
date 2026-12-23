import math

SEEDS = ('round-1-a', 'round-1-b')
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


def of(results, seed):
    return [result for result in results if result['seed'] == seed]


def decided(results):
    return next((result for result in reversed(results) if result['outcome'] != 'invalid'), None)


def finds(results):
    return [result for result in of(results, FIND_SEED) if not result['hold']]


def finished_find(results):
    return decided(finds(results))


def next_find(results, start=START, top=MAX):
    found = finds(results)
    if decided(found) or len(found) > RETRIES:
        return None
    return find_levels(start, top)


def hold_state(results, top):
    find = finished_find(results)
    if not find:
        raise ValueError('no finished find run')
    holds = [result for result in results
             if result['hold'] and result['seed'] in SEEDS and len(result['levels_planned']) == 1]
    done = [result for result in holds if result['outcome'] != 'invalid']
    wrong = next((result for result in [find, *done] if result['files_wrong']), None)
    failed = [result for result in done if result['outcome'] == 'fail']
    lowest = wrong or min(failed, key=lambda result: result['levels_planned'][0], default=None)
    ceiling = lowest and lowest['levels_planned'][0]
    held = {seed: max((result['levels_planned'][0] for result in of(done, seed) if result['outcome'] == 'pass'
                       and (ceiling is None or result['levels_planned'][0] < ceiling)), default=0)
            for seed in SEEDS}

    def over(score):
        return None, {'score': score, 'broke_at': ceiling, 'broke_rule': lowest and lowest['broke_rule'],
                      'held_by_seed': held, 'reason': None}

    def hold(seed, agents):
        tried = sum(result['outcome'] == 'invalid' and result['levels_planned'] == [agents]
                    for result in of(holds, seed))
        if tried > RETRIES:
            return None, {'score': None, 'reason': f'{tried} holds of {agents} agents with seed {seed} were invalid'}
        return (seed, agents), {'score': None, 'reason': f'no finished hold of {agents} agents with seed {seed}'}

    if wrong:
        return over(0)
    first, second = SEEDS
    best = held[first]
    if not best:
        if ceiling is None:
            return hold(first, max(1, min(top, find['passed'] or find['broke_at'] * 3 // 4)))
        return over(0) if ceiling == 1 else hold(first, max(1, ceiling * 5 // 6))
    if ceiling is None:
        if best < top:
            return hold(first, min(top, -(-best * 6 // 5)))
    elif ceiling * 10 > best * 11 and ceiling - best > 1:
        return hold(first, min(ceiling - 1, max(best + 1, math.isqrt(best * ceiling))))
    return over(best) if held[second] >= best else hold(second, best)


def next_hold(results, top=MAX):
    return hold_state(results, top)[0]


def next_run(results, start=START, top=MAX):
    if levels := next_find(results, start, top):
        return FIND_SEED, levels, False
    if finished_find(results) and (move := next_hold(results, top)):
        return move[0], [move[1]], True
    return None


def score(results, top=MAX):
    if not finished_find(results):
        return {'score': None, 'reason': 'no finished find run'}
    return hold_state(results, top)[1]
