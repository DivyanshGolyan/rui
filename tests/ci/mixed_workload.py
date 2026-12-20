import collections
import hashlib
import json
import math
import random
import statistics
from pathlib import Path
from typing import NamedTuple

WARMUP = 60
SECONDS = 90
PACE = {'mixed': 1, 'mixed-2x': 2}
PACE.update({f'{name}-trace': speed for name, speed in PACE.items()})
ISOLATED = 'isolated-trace'
TIMED = (*PACE, ISOLATED)
NS = 10 ** 9
CUTOFF_REPLY_BYTES = 128
REPLY_LINE = 'Reviewed the module and updated the failing case; the assertion now covers the boundary path. '
DRAIN_S = 120
TURN_TIMEOUT_S = 600


def user_text(agent, turn):
    return (f"Turn {turn}: re-run the affected tests for agent-{agent} and summarize any failures "
            f"along with the modules they belong to.")


def agents_for(profile):
    return 1 if profile == ISOLATED else 1000


class Call(NamedTuple):
    first_s: float
    duration_s: float
    reply_bytes: int
    tool: str | None
    delay: float
    output_bytes: int
    response_id: str | None = None

    def paced(self, speed):
        return self._replace(first_s=self.first_s / speed, duration_s=self.duration_s / speed, delay=self.delay / speed)

    def delivery(self, started, now, count):
        first = started + self.first_s
        if now >= started + self.duration_s:
            return count, None
        step = (self.duration_s - self.first_s) / (count - 1)
        due = max(0, min(count - 1, math.floor((now - first) / step) + 1))
        return due, first + due * step

    @property
    def arguments(self):
        if self.tool == 'read_transcript':
            return {'kinds': ['received'], 'limit': 2}
        if self.tool == 'skill':
            return {'operation': 'invoke', 'name': 'demo'}
        pause = f'sleep {self.delay} && ' if self.delay else ''
        return {'cmd': pause + f"printf '%0{self.output_bytes}d' 0", 'timeout_ms': None, 'description': 'Generate test output'}


def turn(rng):
    length = rng.choices([1, 2, 4, 8, 16, 32, 64], weights=[28, 20, 20, 16, 8, 6, 2])[0]
    for index in range(length):
        first = rng.uniform(1, 5)
        duration = first + rng.choices([3, 6, 12, 24], weights=[4, 4, 1, 1])[0]
        size = rng.choice([256, 512, 1024, 2048]) if length >= 8 else rng.choice([128, 256, 512])
        tool = None
        if index + 1 < length:
            tool = rng.choices(['bash', 'read_transcript', 'skill'], weights=[8, 1, 1])[0]
        delay = rng.choices([0, 1, 5, 25], weights=[5, 2, 2, 1])[0] if tool == 'bash' else 0
        yield Call(first, duration, size, tool, delay, rng.choice([256, 1024, 2048, 8192, 16384]))


def schedule(agent, speed=1):
    rng = random.Random(4055 + agent)
    history = [call for _ in range(32) for call in turn(rng)]
    remaining = rng.random() * sum(c.duration_s + c.delay for c in history)
    for index, call in enumerate(history):
        remaining -= call.duration_s + call.delay
        if remaining < 0:
            yield -remaining / speed
            for item in history[index + 1:]:
                yield item.paced(speed)
            break
    while True:
        for item in turn(rng):
            yield item.paced(speed)


def isolated():
    yield 0
    while True:
        yield Call(.05, .25, 256, 'bash', 0, 1024)
        yield Call(.05, .25, 256, None, 0, 0)


def action_kind(tool):
    return 'shell' if tool == 'bash' else tool


def report_kind(row):
    if row['kind'] is None:
        return 'answer'
    if row['kind'] == 'shell':
        return 'bash_wait' if row['sleep_ns'] > 0 else 'bash'
    return row['kind']


def plan(agents, profile):
    if profile == ISOLATED:
        if agents != agents_for(profile):
            raise ValueError('isolated trace requires one Session')
        sources = [isolated()]
    elif profile in PACE:
        sources = [schedule(agent, PACE[profile]) for agent in range(agents)]
    else:
        raise ValueError(f'unknown timed profile {profile!r}')
    header = {'version': 1, 'profile': profile, 'agents': agents, 'mode': 'timed',
              'warmup_ns': WARMUP * NS, 'window_ns': SECONDS * NS, 'turn_timeout_ns': TURN_TIMEOUT_S * NS,
              'drain_ns': DRAIN_S * NS,
              'cutoff_reply_bytes': CUTOFF_REPLY_BYTES, 'reply_line': REPLY_LINE}
    horizon = (WARMUP + SECONDS) * NS
    rows = (row for agent, source in enumerate(sources) for row in agent_rows(agent, source, horizon))
    return header, rows


def group_turns(calls):
    turn_calls = []
    for call in calls:
        turn_calls.append(call)
        if call.tool is None:
            yield turn_calls
            turn_calls = []


def agent_rows(agent, source, horizon):
    offset_ns = round(next(source) * NS)
    total = offset_ns
    for turn_no, calls in enumerate(group_turns(source)):
        for call_no, call in enumerate(calls):
            row = {'agent': agent, 'turn': turn_no, 'call': call_no}
            if turn_no == 0 and call_no == 0:
                row['offset_ns'] = offset_ns
            if call_no == 0:
                row['prompt'] = user_text(agent, turn_no)
            action = action_of(call)
            row.update(first_ns=round(call.first_s * NS), finish_ns=round(call.duration_s * NS),
                       reply_bytes=call.reply_bytes, action=action)
            total += row['finish_ns'] + (action['sleep_ns'] if action else 0)
            yield row
        if total >= horizon:
            return


def action_of(call):
    if call.tool is None:
        return None
    if call.tool == 'bash':
        arguments = call.arguments
        return {'kind': 'shell', 'command': arguments['cmd'], 'description': arguments['description'],
                'sleep_ns': round(call.delay * NS), 'output_bytes': call.output_bytes}
    return {'kind': call.tool, 'sleep_ns': 0, 'output_bytes': call.output_bytes}


def json_line(value):
    return (json.dumps(value, separators=(',', ':')) + '\n').encode()


def write_plan(directory, header, rows):
    directory = Path(directory)
    plan_bytes = json_line(header)
    digest = hashlib.sha256(plan_bytes)
    (directory / 'plan.json').write_bytes(plan_bytes)
    with (directory / 'steps.ndjson').open('wb') as steps:
        for row in rows:
            line = json_line(row)
            digest.update(line)
            steps.write(line)
    return digest.hexdigest()


class Window:
    def __init__(self, agents, *, profile='mixed'):
        if profile == ISOLATED:
            if agents != agents_for(profile):
                raise ValueError('isolated trace requires one Session')
            self.plans = [isolated()]
        else:
            self.plans = [schedule(agent, PACE[profile]) for agent in range(agents)]
        self.offsets = [next(plan) for plan in self.plans]
        self.expected = {}
        self.responses = 0
        self.pending = {}
        self.followups = {}
        self.flushed = {}
        self.all_bash = set()
        self.positions = [(0, 0)] * len(self.plans)
        self.slots = {}
        self.ledger = []

    def start(self, now):
        self.begin = now + WARMUP
        self.end = self.begin + SECONDS

    def request(self, agent, now, response_id):
        if agent in self.pending:
            self.followups[self.pending.pop(agent)] = response_id, now
        cutoff = now >= self.end
        call = Call(0, 0, CUTOFF_REPLY_BYTES, None, 0, 0) if cutoff else next(self.plans[agent])
        if call.tool:
            self.pending[agent] = response_id
        self.expected[response_id] = 'tool_proposals\tsucceeded' if call.tool else 'answer\t-'
        turn_no, number = self.positions[agent]
        self.positions[agent] = (turn_no, number + 1) if call.tool else (turn_no + 1, 0)
        self.slots[response_id] = {'agent': agent, 'turn': turn_no, 'call': number, 'response_id': response_id, 'cutoff': cutoff}
        return call._replace(response_id=response_id)

    def verify(self, rows):
        outcomes = rows.splitlines()
        if len(outcomes) != self.responses or dict(row.split('\t', 1) for row in outcomes) != self.expected:
            raise ValueError('mixed responses disagree with saved model calls')

    def sent(self, agent, call, started, now):
        self.responses += 1
        if call.tool == 'bash':
            self.all_bash.add(call.response_id)
        if self.begin <= now < self.end and call.tool:
            self.flushed[call.response_id] = 'bash_wait' if call.delay else call.tool, now, call.delay
        requested = self.slots.pop(call.response_id, None)
        if requested is not None:
            self.ledger.append(requested | {'kind': action_kind(call.tool), 'sleep_ns': round(call.delay * NS),
                                            'received_ns': round(started * NS),
                                            'due_ns': round((started + call.duration_s) * NS), 'sent_ns': round(now * NS)})

    def outstanding(self):
        missing = {}
        if self.pending:
            missing['follow_ups'] = sorted(self.pending.values(), key=lambda r: int(r[1:]))
        if self.responses != len(self.expected):
            missing['unreported_replies'] = len(self.expected) - self.responses
        return missing

    def result(self):
        if missing := self.outstanding():
            raise ValueError(f'unfinished mixed workload: {missing}')
        begin = round(self.begin * NS)
        return reduce({'begin_ns': begin, 'end_ns': begin + SECONDS * NS}, self.ledger)


def reduce(run, calls):
    begin, end = run['begin_ns'], run['end_ns']
    rows = list(calls)
    by_place = {(row['agent'], row['turn'], row['call']): row for row in rows}
    window = [row for row in rows if begin <= row['sent_ns'] < end]
    if not window:
        raise ValueError('empty window')
    pairs, missing = [], []
    for row in window:
        if row['kind'] is None:
            continue
        follow = by_place.get((row['agent'], row['turn'], row['call'] + 1))
        if follow is None:
            missing.append(row['response_id'])
        else:
            pairs.append((row, follow))
    if missing:
        unfinished = {'follow_ups': sorted(missing, key=lambda r: int(r[1:]))}
        raise ValueError(f'unfinished mixed workload: {unfinished}')
    overlaps = collections.Counter()
    gaps = collections.defaultdict(list)
    bash_overhead = []
    for row, follow in pairs:
        kind = report_kind(row)
        gap = follow['received_ns'] - row['sent_ns']
        if gap < 0:
            overlaps[kind] += 1
            continue
        gaps[kind].append(gap / 1e6)
        if kind in ('bash', 'bash_wait'):
            bash_overhead.append((gap - row['sleep_ns']) / 1e6)
    count = len(window)
    span = end - begin
    seconds = span // NS if span % NS == 0 else span / NS
    counts = collections.Counter(report_kind(row) for row in window)
    return {'flush_overlaps': dict(overlaps), 'seconds': seconds, 'agents': len({row['agent'] for row in window}),
            'calls': count, 'calls_per_s': count / seconds, 'responses': dict(counts),
            'provider_late_ms': distribution([(row['sent_ns'] - row['due_ns']) / 1e6 for row in window]),
            'turnaround_ms': {kind: distribution(values) for kind, values in gaps.items()},
            'bash_overhead_ms': distribution(bash_overhead) if bash_overhead else None}


def outcomes(calls):
    return {row['response_id']: 'tool_proposals\tsucceeded' if row['kind'] is not None else 'answer\t-' for row in calls}


def distribution(values):
    ordered = sorted(values)
    return {'n': len(values), 'p50': statistics.median(values),
            **{f'p{q}': ordered[math.ceil(len(values) * q / 100) - 1] for q in (95, 99)}}
