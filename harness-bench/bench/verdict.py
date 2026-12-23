import collections

from bench import box
from bench.ledger import NS, distribution

RULES = ('correct', 'throughput', 'delay', 'memory')
THROUGHPUT = 0.99
DELAY_S = 1.0
THROUGHPUT_SENSITIVITY = (0.95, 0.97, 0.99)
DELAY_SENSITIVITY_S = (0.5, 1.0, 2.0)


def tool_delays(rows, begin_ns, end_ns):
    delays, overlaps = [], 0
    for row in rows:
        sent = row.get('sent_ns')
        if row['kind'] is None or not sent or sent >= end_ns:
            continue
        arrived = row.get('next_received_ns')
        if arrived is not None and arrived < begin_ns:
            continue
        gap = (end_ns if arrived is None else min(arrived, end_ns)) - sent
        overlaps += gap < 0
        delays.append(max(0, gap - row['sleep_ns']) / NS)
    return delays, overlaps


def calls_per_agent(agents, rows, begin_ns, end_ns):
    made = collections.Counter(row['agent'] for row in rows if begin_ns <= row.get('sent_ns', -1) < end_ns)
    counts = [made[agent] for agent in range(agents)]
    return {'min': min(counts), 'max': max(counts), **distribution(counts)}


def judge(measured, rows, memory, correct=(), size=box.DEFAULT_SIZE):
    begin, end = measured['begin_ns'], measured['end_ns']
    delays, overlaps = tool_delays(rows, begin, end)
    delay = distribution(delays) if delays else None
    ideal = measured['ideal_calls']
    share = measured['calls'] / ideal if ideal > 0 else None
    health = measured.get('health')
    invalid = []
    if not health:
        invalid = ['the level records no generator health']
    elif health['verdict'] != 'valid':
        invalid = health['reasons'] or [f"generator health is {health['verdict']}"]
    elif share is None:
        invalid = ['the plan allows no model call in the level']

    def failures(throughput, delay_s):
        found = {}
        if correct:
            found['correct'] = correct[0]
        if share is not None and share < throughput:
            found['throughput'] = f"{measured['calls']} of {ideal:g} calls, below {throughput:.0%}"
        if delay and delay['p99'] >= delay_s:
            found['delay'] = f"delay p99 {delay['p99']:.2f} s, not below {delay_s:g} s"
        if memory['oom_kills']:
            found['memory'] = f"the kernel killed {memory['oom_kills']} process(es) for memory"
        elif memory['own_bytes'] > size.memory_bytes:
            found['memory'] = f"the processes' own memory {memory['own_bytes']} bytes is over {size.memory_bytes}"
        return found

    if invalid and memory['oom_kills']:
        invalid, share, delay = [], None, None
    found = {} if invalid else failures(THROUGHPUT, DELAY_S)
    sensitivity = {} if invalid else {
        'throughput': {value: not failures(value, DELAY_S) for value in THROUGHPUT_SENSITIVITY},
        'delay_s': {value: not failures(THROUGHPUT, value) for value in DELAY_SENSITIVITY_S}}
    failed = [rule for rule in RULES if rule in found]
    return {'outcome': 'invalid' if invalid else 'fail' if failed else 'pass', 'failed': failed,
            'reasons': invalid or [found[rule] for rule in failed], 'calls': measured['calls'], 'ideal_calls': ideal,
            'share': share, 'delay_s': delay, 'tool_calls': len(delays), 'overlaps': overlaps,
            'calls_per_agent': calls_per_agent(measured['agents'], rows, begin, end), 'sensitivity': sensitivity}
