import collections

from bench import box
from bench.ledger import NS, distribution

DELAY_S = 1.0
DELAY_SENSITIVITY_S = (0.5, 1.0, 2.0)


def step_delays(rows, begin_ns, end_ns):
    delays, overlaps = {'tool_calls': [], 'messages': [], 'finishes': []}, 0
    for row in rows:
        sent = row.get('sent_ns')
        if row.get('history') or not sent or sent >= end_ns:
            continue
        done = row.get('next_ns')
        if done is not None and done < begin_ns:
            continue
        gap = (end_ns if done is None else min(done, end_ns)) - sent
        overlaps += gap < 0
        kind = {None: 'finishes', 'message': 'messages'}.get(row['kind'], 'tool_calls')
        delays[kind].append(max(0, gap - row['sleep_ns']) / NS)
    return delays, overlaps


def reply_in_window(row, begin_ns, end_ns):
    return row['kind'] != 'message' and begin_ns <= row.get('sent_ns', -1) < end_ns


def calls_per_agent(agents, rows, begin_ns, end_ns):
    made = collections.Counter(row['agent'] for row in rows if reply_in_window(row, begin_ns, end_ns))
    counts = [made[agent] for agent in range(agents)]
    return {'min': min(counts), 'max': max(counts), **distribution(counts)}


def kill_reason(kills):
    return f'the kernel killed {kills} process(es) for memory'


def judge(measured, rows, memory, *, size=box.DEFAULT_SIZE):
    begin, end = measured['begin_ns'], measured['end_ns']
    delays, overlaps = step_delays(rows, begin, end)
    steps = [one for kind in delays.values() for one in kind]
    delay = distribution(steps) if steps else None
    by_kind = {kind: distribution(found) if found else None for kind, found in delays.items()}
    ideal = measured['ideal_calls']
    share = measured['calls'] / ideal if ideal > 0 else None
    health = measured.get('health')
    stopped_early = measured.get('stopped_early', False)
    invalid = []
    if not health:
        invalid = ['the level records no generator health']
    elif health['verdict'] != 'valid':
        invalid = health['reasons'] or [f"generator health is {health['verdict']}"]
    elif share is None:
        invalid = ['the plan allows no model call in the level']

    def failures(delay_s):
        found = {}
        if delay and delay['p99'] >= delay_s:
            found['delay'] = f"delay p99 {delay['p99']:.2f} s, not below {delay_s:g} s"
        if memory['oom_kills']:
            found['memory'] = kill_reason(memory['oom_kills'])
        elif memory['own_bytes'] > size.memory_bytes:
            found['memory'] = f"the processes' own memory {memory['own_bytes']} bytes is over {size.memory_bytes}"
        return found

    if invalid and memory['oom_kills']:
        invalid, share, delay, by_kind = [], None, None, dict.fromkeys(by_kind)
    found = {} if invalid else failures(DELAY_S)
    sensitivity = {} if invalid else {
        'delay_s': {value: not failures(value) for value in DELAY_SENSITIVITY_S
                    if value <= DELAY_S or not stopped_early}}
    return {'outcome': 'invalid' if invalid else 'fail' if found else 'pass', 'failed': list(found),
            'reasons': invalid or list(found.values()), 'calls': measured['calls'], 'ideal_calls': ideal,
            'share': share, 'delay_s': delay, 'delay_s_by_kind': by_kind, 'steps': len(steps), 'overlaps': overlaps,
            'calls_per_agent': calls_per_agent(measured['agents'], rows, begin, end), 'sensitivity': sensitivity}


def broken(outcome, reasons, oom_kills):
    if oom_kills:
        return {'outcome': 'fail', 'failed': ['memory'],
                'reasons': [*reasons, kill_reason(oom_kills)]}
    return {'outcome': outcome, 'failed': ['correct'] if outcome == 'fail' else [], 'reasons': reasons}


def settle(level, fault, observed, adapter_exit):
    def with_samples(grade):
        reasons = list(grade['reasons'])
        if observed.sampling_error and observed.sampling_error not in reasons:
            reasons.insert(0, observed.sampling_error)
        if observed.lookup_error and observed.lookup_error not in reasons:
            reasons.append(observed.lookup_error)
        if observed.kills:
            if not grade['failed'] or grade['failed'] == ['correct']:
                return broken('fail', reasons, observed.kills)
        elif observed.sampling_error or (observed.lookup_error and grade['outcome'] == 'pass'):
            return broken('invalid', reasons, 0)
        return {'outcome': grade['outcome'], 'failed': grade['failed'], 'reasons': reasons}

    closing = broken(fault[0], [fault[1]], 0) if fault else {'outcome': 'pass', 'failed': [], 'reasons': []}
    after_pass = with_samples(closing)
    grade = after_pass if level['outcome'] == 'pass' else with_samples(level)
    final = {**level, **grade}
    if observed.kills and 'memory' in level:
        final['memory'] = {**level['memory'], 'oom_kills': observed.kills}
    if adapter_exit and final['outcome'] == 'fail' and not final['reasons'][0].startswith('adapter'):
        final['reasons'].append(f'adapter exited with code {adapter_exit}')
    if limits := level.get('sensitivity', {}).get('delay_s'):
        if final['outcome'] == 'invalid':
            final['sensitivity'] = {}
        elif after_pass['outcome'] == 'fail':
            final['sensitivity'] = {'delay_s': dict.fromkeys(limits, False)}
        elif after_pass['outcome'] == 'invalid':
            final['sensitivity'] = {'delay_s': {value: False for value, passed in limits.items() if not passed}}
    return final
