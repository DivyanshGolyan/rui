import math
import random
from collections import Counter
from itertools import groupby
from typing import NamedTuple

from bench.ledger import NS
from bench.verdict import DELAY_S

PROFILE = 'round-1'
SETTLE_S = 20
WINDOW_S = 40
MIN_CALLS = 500
MAX_WINDOW_S = 300
HOLD_S = 900
MAX_REPEATS = 1
HISTORY_BASE_S = 60
HISTORY_PER_AGENT_S = 0.5
SAFETY = 1.5
CALLS_PER_AGENT_S = 0.0792
TURN_TIMEOUT_S = 600
DRAIN_S = 120
REPLY_BYTES_CUT = 128
REPLY_LINE = 'Reviewed the module and updated the failing case; the assertion now covers the boundary path. '
HISTORY_REPLY_BYTES = 128
HISTORY_PROMPT_BYTES = 8 * 1024
HISTORY_PARALLEL = 32
FILES = 8
FILE_BYTES = (4 * 1024, 16 * 1024)
MODULES = ('parser', 'router', 'store', 'session', 'cache', 'scheduler', 'codec', 'config')
LINES = (
    '2026-03-{day:02} {hour:02}:{minute:02}:{second:02} INFO {module}: handled request id={number:08}',
    '2026-03-{day:02} {hour:02}:{minute:02}:{second:02} WARN {module}: retry {attempt} after {number} ms',
    'def check_{module}_{number}(value):',
    '    if value.{module}_count > {number}:',
    "        raise ValueError(f'{module} limit {number} exceeded: {{value}}')",
    '    return value.{module}_count + {attempt}',
    'test_{module}_{number} ... ok',
    'src/{module}.py:{number}: assertion failed, expected {attempt}',
)


class Call(NamedTuple):
    first_s: float
    duration_s: float
    reply_bytes: int
    tool: str | None
    sleep_s: int
    output_bytes: int


def turn(rng):
    length = rng.choices([1, 2, 4, 8, 16, 32, 64], weights=[28, 20, 20, 16, 8, 6, 2])[0]
    for index in range(length):
        first = rng.uniform(1, 5)
        duration = first + rng.choices([3, 6, 12, 24], weights=[4, 4, 1, 1])[0]
        size = rng.choice([256, 512, 1024, 2048]) if length >= 8 else rng.choice([128, 256, 512])
        tool = None
        if index + 1 < length:
            tool = rng.choices(['shell', 'read', 'edit'], weights=[8, 1, 1])[0]
        sleep = rng.choices([0, 1, 5, 25], weights=[5, 2, 2, 1])[0] if tool == 'shell' else 0
        yield Call(first, duration, size, tool, sleep, rng.choice([256, 1024, 2048, 8192, 16384]))


def schedule(rng):
    past = [call for _ in range(32) for call in turn(rng)]
    remaining = rng.random() * sum(c.duration_s + c.sleep_s for c in past)
    for index, call in enumerate(past):
        remaining -= call.duration_s + call.sleep_s
        if remaining < 0:
            yield -remaining
            yield from past[index + 1:]
            break
    while True:
        yield from turn(rng)


def filler(rng, size):
    lines, length = [], 0
    while length < size:
        line = rng.choice(LINES).format(
            day=rng.randint(1, 28), hour=rng.randrange(24), minute=rng.randrange(60), second=rng.randrange(60),
            module=rng.choice(MODULES), number=rng.randrange(10_000), attempt=rng.randint(1, 9))
        lines.append(line + '\n')
        length += len(line) + 1
    return ''.join(lines)[:size - 1] + '\n'


def token(rng, *parts):
    return '-'.join(['p', *map(str, parts), f'{rng.getrandbits(24):06x}'])


def agent_files(seed, agent):
    rng = random.Random(f'{seed}/{agent}/files')
    for number in range(FILES):
        first = token(rng, agent, f'f{number}') + '\n'
        body = filler(rng, rng.randint(*FILE_BYTES) - len(first))
        yield f'files/f{number}.txt', (first + body).encode('ascii')


def files(agents, seed, latest=None):
    for agent in range(agents):
        for path, data in agent_files(seed, agent):
            if latest and (agent, path) in latest:
                _, new = latest[agent, path]
                data = new.encode('ascii') + data[data.index(b'\n'):]
            yield agent, path, data


def first_line(data):
    return data.split(b'\n', 1)[0].decode('ascii')


def level_bound_s(agents, new, settle, window, min_calls, max_window):
    measuring = min(max_window, max(window, min_calls / (CALLS_PER_AGENT_S * agents)))
    return HISTORY_BASE_S + HISTORY_PER_AGENT_S * new + (1 + MAX_REPEATS) * (settle + measuring)


def horizons_s(levels, settle, window, min_calls, max_window):
    bounds = [level_bound_s(agents, agents - before, settle, window, min_calls, max_window)
              for before, agents in zip([0, *levels], levels)]
    return [SAFETY * sum(bounds[index:]) for index in range(len(levels))]


def plan(levels, seed, settle=SETTLE_S, window=WINDOW_S, min_calls=MIN_CALLS, max_window=MAX_WINDOW_S):
    if not levels or levels[0] < 1 or any(after <= before for before, after in zip(levels, levels[1:])):
        raise ValueError(f'levels must be increasing agent counts, not {levels}')
    header = {'version': 2, 'profile': PROFILE, 'seed': seed, 'agents': levels[-1], 'mode': 'levels',
              'levels': list(levels), 'settle_ns': settle * NS, 'window_ns': window * NS, 'min_calls': min_calls,
              'max_window_ns': max_window * NS, 'delay_limit_ns': round(DELAY_S * NS), 'turn_timeout_ns': TURN_TIMEOUT_S * NS,
              'drain_ns': DRAIN_S * NS, 'cutoff_reply_bytes': REPLY_BYTES_CUT, 'reply_line': REPLY_LINE,
              'trailer': 'immediate', 'history_turns_parallel': HISTORY_PARALLEL}
    horizons = horizons_s(levels, settle, window, min_calls, max_window)

    def rows():
        for before, agents, horizon in zip([0, *levels], levels, horizons):
            for agent in range(before, agents):
                yield from agent_rows(seed, agent, round(horizon * NS))

    return header, rows()


def history_prompt(rng, agent, turn_no):
    head = f'History turn {turn_no} of agent {agent}: keep this output from the last run for later.\n'
    return head + filler(rng, HISTORY_PROMPT_BYTES - len(head))


def timed_prompt(agent, turn_no):
    return (f'Turn {turn_no} of agent {agent}: re-run the affected tests and summarize any failures '
            f'along with the modules they belong to.')


def agent_rows(seed, agent, horizon):
    rng = random.Random(f'{seed}/{agent}')
    history = rng.choices([2, 4, 8, 16], weights=[1, 2, 3, 2])[0]
    for turn_no in range(history):
        yield {'agent': agent, 'turn': turn_no, 'call': 0, 'history': True,
               'prompt': history_prompt(rng, agent, turn_no), 'first_ns': 0, 'finish_ns': 0,
               'reply_bytes': HISTORY_REPLY_BYTES, 'action': None}
    contents = {path: (first_line(data), len(data)) for path, data in agent_files(seed, agent)}
    source = schedule(rng)
    offset_ns = round(next(source) * NS)
    total, turn_no, call_no = offset_ns, history, 0
    for call in source:
        row = {'agent': agent, 'turn': turn_no, 'call': call_no}
        if turn_no == history and call_no == 0:
            row['offset_ns'] = offset_ns
        if call_no == 0:
            row['prompt'] = timed_prompt(agent, turn_no)
        action = action_of(rng, call, contents, (agent, turn_no, call_no))
        row.update(first_ns=round(call.first_s * NS), finish_ns=round(call.duration_s * NS),
                   reply_bytes=call.reply_bytes, action=action)
        total += row['finish_ns'] + (action['sleep_ns'] if action else 0)
        yield row
        if call.tool is not None:
            call_no += 1
        elif total >= horizon:
            return
        else:
            turn_no, call_no = turn_no + 1, 0


def action_of(rng, call, contents, place):
    if call.tool is None:
        return None
    if call.tool == 'shell':
        return shell(rng, call, place)
    path = f'files/f{rng.randrange(FILES)}.txt'
    current, size = contents[path]
    if call.tool == 'read':
        return {'kind': 'read', 'path': path, 'sleep_ns': 0, 'output_bytes': size, 'proof': current}
    new = token(rng, *place)
    contents[path] = new, size + len(new) - len(current)
    return {'kind': 'edit', 'path': path, 'old': current, 'new': new, 'sleep_ns': 0, 'output_bytes': 0}


def shell(rng, call, place):
    proof = token(rng, *place)
    padding = call.output_bytes - len(proof) - 1
    command = f"printf '%s\\n' {proof}; printf '%0{padding}d' 0"
    if call.sleep_s:
        command = f'sleep {call.sleep_s} && {{ {command}; }}'
    return {'kind': 'shell', 'command': command, 'description': 'Generate test output',
            'sleep_ns': call.sleep_s * NS, 'output_bytes': call.output_bytes, 'proof': proof}


class PlannedEdit(NamedTuple):
    ordinal: int
    path: str
    new: str


def noting_edits(rows, edits):
    for agent, steps in groupby(rows, key=lambda row: row['agent']):
        for ordinal, row in enumerate(steps, 1):
            action = row['action']
            if action and action['kind'] == 'edit':
                edits[agent, row['turn'], row['call']] = PlannedEdit(ordinal, action['path'], action['new'])
            yield row


def latest_edits(pending, calls):
    latest, last_call, cutoffs = {}, {}, {}
    counts = Counter()
    for row in calls:
        agent = row['agent']
        place = agent, row['turn'], row['call']
        if row.get('cutoff'):
            if agent in cutoffs or row['kind'] is not None or row['proof'] != 'none':
                raise ValueError(f'invalid cutoff at {place}')
            cutoffs[agent] = place
            continue
        counts[agent] += 1
        last_call[agent] = max(last_call.get(agent, ()), place)
        if row['kind'] != 'edit':
            if place in pending:
                raise ValueError(f'expected an edit at {place}')
            continue
        edit = pending.get(place)
        if edit is None:
            raise ValueError(f'unplanned or duplicate edit at {place}')
        pending[place] = None
        if row['proof'] == 'none':
            continue
        key = agent, edit.path
        if key not in latest or place > latest[key][0]:
            latest[key] = place, edit.new
    for agent, cutoff in cutoffs.items():
        if cutoff <= last_call.get(agent, ()):
            raise ValueError(f'cutoff at {cutoff} was not the last call')
    for place, edit in pending.items():
        if edit is None:
            continue
        agent = place[0]
        if edit.ordinal <= counts[agent] or place <= last_call.get(agent, ()) or place < cutoffs.get(agent, ()):
            raise ValueError(f'missing planned edit at {place}')
    return latest
