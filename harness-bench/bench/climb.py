import math
from itertools import pairwise

SEEDS = ('round-1-a', 'round-1-b', 'round-1-c')
AGREE = 2
FIND_SEED = 'round-1-find'
START = 100
MAX = 5000
RETRIES = 3


def find_levels(start=START, top=MAX, previous=None):
    if previous is not None:
        passed, failed = previous
        if type(passed) is not int or type(failed) is not int:
            raise ValueError('--previous needs two integer counts')
        if not 1 <= passed < failed <= top or not close_enough(passed, failed):
            raise ValueError('--previous needs 1 <= PASS < FAIL <= max, within 10% or one agent')
        levels = [passed, failed]
        for _ in range(2):
            if levels[0] == 1:
                break
            levels.insert(0, min(levels[0] - 1, -(-levels[0] * 10 // 11)))
        for _ in range(4):
            if levels[-1] == top:
                break
            levels.append(min(top, max(levels[-1] + 1, levels[-1] * 11 // 10)))
        return levels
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


def next_find(results, start=START, top=MAX, previous=None):
    found = finds(results)
    if decided(found) or len(found) > RETRIES:
        return None
    return find_levels(start, top, previous)


def by_count(holds):
    counts = {}
    for result in sorted(holds, key=lambda result: result['outcome'] == 'fail'):
        counts.setdefault(result['levels_planned'][0], {})[result['seed']] = result
    return counts


def verdict(runs):
    outcomes = [result['outcome'] for result in runs.values()]
    for outcome in ('pass', 'fail'):
        if outcomes.count(outcome) >= AGREE:
            return outcome, True
    first = runs.get(SEEDS[0])
    return first and first['outcome'], False


def bracket(verdicts):
    held = max((agents for agents, one in verdicts.items() if one == ('pass', True)), default=0)
    ceiling = min((agents for agents, (outcome, _) in verdicts.items() if outcome == 'fail' and agents > held),
                  default=None)
    best = max((agents for agents, (outcome, _) in verdicts.items()
                if outcome == 'pass' and held <= agents and (ceiling is None or agents < ceiling)), default=0)
    return best, ceiling


def close_enough(low, high):
    return high * 10 <= low * 11 or high - low <= 1


def short_neighbor(find, best, ceiling, top):
    for low, high in pairwise(find['levels_planned']):
        if not (0 < low < high <= top and close_enough(low, high)):
            continue
        if ceiling is None and low == best == find['passed'] and high == find['broke_at']:
            return high
        if not best and high == ceiling and high <= find['passed']:
            return low
    return None


def closer(best, ceiling, top):
    if ceiling is None:
        return min(top, -(-best * 6 // 5)) if best < top else None
    if close_enough(best, ceiling):
        return None
    if not best:
        return ceiling * 5 // 6
    return min(ceiling - 1, max(best + 1, math.isqrt(best * ceiling)))


def hold_state(results, top):
    find = finished_find(results)
    if not find:
        raise ValueError('no finished find run')
    holds = [result for result in results
             if result['hold'] and result['seed'] in SEEDS and len(result['levels_planned']) == 1
             and result['levels_planned'][0] <= top]
    done = [result for result in holds if result['outcome'] != 'invalid']
    counts = by_count(done)
    verdicts = {agents: verdict(runs) for agents, runs in counts.items()}
    held = {seed: max((result['levels_planned'][0] for result in of(done, seed) if result['outcome'] == 'pass'),
                      default=0)
            for seed in SEEDS if of(done, seed)}

    def over(score, broke_at, broke_rule):
        return None, {'score': score, 'broke_at': broke_at, 'broke_rule': broke_rule, 'held_by_seed': held,
                      'reason': None}

    def hold(agents):
        seed = next(seed for seed in SEEDS if seed not in counts.get(agents, {}))
        tried = sum(result['outcome'] == 'invalid' and result['levels_planned'] == [agents]
                    for result in of(holds, seed))
        if tried > RETRIES:
            return None, {'score': None, 'reason': f'{tried} holds of {agents} agents with seed {seed} were invalid'}
        return (seed, agents), {'score': None, 'reason': f'no finished hold of {agents} agents with seed {seed}'}

    if wrong := next((result for result in [find, *done] if result['files_wrong']), None):
        return over(0, wrong['levels_planned'][0], wrong['broke_rule'])
    best, ceiling = bracket(verdicts)
    if not best and ceiling is None:
        return hold(max(1, min(top, find['passed'] or find['broke_at'] * 3 // 4)))
    if agents := short_neighbor(find, best, ceiling, top) or closer(best, ceiling, top):
        return hold(agents)
    if agents := next((agents for agents in (best, ceiling) if agents and not verdicts[agents][1]), None):
        return hold(agents)
    rule = ceiling and next(counts[ceiling][seed]['broke_rule'] for seed in SEEDS
                            if seed in counts[ceiling] and counts[ceiling][seed]['outcome'] == 'fail')
    return over(best, ceiling, rule)


def next_hold(results, top=MAX):
    return hold_state(results, top)[0]


def next_run(results, start=START, top=MAX, previous=None):
    if levels := next_find(results, start, top, previous):
        return FIND_SEED, levels, False
    if finished_find(results) and (move := next_hold(results, top)):
        return move[0], [move[1]], True
    return None


def score(results, top=MAX):
    if not finished_find(results):
        return {'score': None, 'reason': 'no finished find run'}
    return hold_state(results, top)[1]
