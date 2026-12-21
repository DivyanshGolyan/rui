import collections
import math
import statistics

NS = 10 ** 9


def report_kind(row):
    if row['kind'] is None:
        return 'answer'
    if row['kind'] == 'shell':
        return 'bash_wait' if row['sleep_ns'] > 0 else 'bash'
    return row['kind']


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


def distribution(values):
    ordered = sorted(values)
    return {'n': len(values), 'p50': statistics.median(values),
            **{f'p{q}': ordered[math.ceil(len(values) * q / 100) - 1] for q in (95, 99)}}
