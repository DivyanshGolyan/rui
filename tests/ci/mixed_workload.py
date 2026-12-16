import collections
import math
import random
import statistics
from typing import NamedTuple

WARMUP = 60
SECONDS = 90
PACE = {'mixed': 1, 'mixed-2x': 2}
PACE.update({f'{name}-trace': speed for name, speed in PACE.items()})
ISOLATED = 'isolated-trace'
TIMED = (*PACE, ISOLATED)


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
        self.participants = set()
        self.counts = collections.Counter()
        self.late_ms = []

    def start(self, now):
        self.begin = now + WARMUP
        self.end = self.begin + SECONDS

    def request(self, agent, now, response_id):
        if agent in self.pending:
            self.followups[self.pending.pop(agent)] = response_id, now
        call = Call(0, 0, 128, None, 0, 0) if now >= self.end else next(self.plans[agent])
        if call.tool:
            self.pending[agent] = response_id
        self.expected[response_id] = 'tool_proposals\tsucceeded' if call.tool else 'answer\t-'
        return call._replace(response_id=response_id)

    def verify(self, rows):
        outcomes = rows.splitlines()
        if len(outcomes) != self.responses or dict(row.split('\t', 1) for row in outcomes) != self.expected:
            raise ValueError('mixed responses disagree with saved model calls')

    def sent(self, agent, call, started, now):
        self.responses += 1
        if call.tool == 'bash':
            self.all_bash.add(call.response_id)
        kind = 'bash_wait' if call.delay else call.tool or 'answer'
        if self.begin <= now < self.end:
            if call.tool:
                self.flushed[call.response_id] = kind, now, call.delay
            self.participants.add(agent)
            self.counts[kind] += 1
            self.late_ms.append(1000 * (now - started - call.duration_s))

    def outstanding(self):
        missing = {}
        if self.pending:
            missing['follow_ups'] = sorted(self.pending.values(), key=lambda r: int(r[1:]))
        if self.responses != len(self.expected):
            missing['unreported_replies'] = len(self.expected) - self.responses
        return missing

    def result(self):
        if not sum(self.counts.values()):
            raise ValueError('empty window')
        if missing := self.outstanding():
            raise ValueError(f'unfinished mixed workload: {missing}')
        count = sum(self.counts.values())
        gaps = collections.defaultdict(list)
        overlaps = collections.Counter()
        bash_overhead = []
        for response_id, (kind, sent, delay) in self.flushed.items():
            _, received = self.followups[response_id]
            gap = received - sent
            if gap < 0:
                overlaps[kind] += 1
            else:
                gaps[kind].append(1000 * gap)
                if kind in ('bash', 'bash_wait'):
                    bash_overhead.append(1000 * (gap - delay))
        return {'flush_overlaps': dict(overlaps), 'seconds': SECONDS, 'agents': len(self.participants), 'calls': count, 'calls_per_s': count / SECONDS, 'responses': dict(self.counts),
                'provider_late_ms': distribution(self.late_ms),
                'turnaround_ms': {k: distribution(v) for k, v in gaps.items()},
                'bash_overhead_ms': distribution(bash_overhead) if bash_overhead else None}


def distribution(values):
    ordered = sorted(values)
    return {'n': len(values), 'p50': statistics.median(values),
            **{f'p{q}': ordered[math.ceil(len(values) * q / 100) - 1] for q in (95, 99)}}
