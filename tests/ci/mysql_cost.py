import struct


_VERSION = 11
_CAUSES = (
    'standalone', 'unbatched', 'fenced', 'observed_write', 'alone', 'announcement', 'byte_cap',
    'observation', 'settle', 'action_handoff', 'model_handoff', 'group_idle', 'explicit_close', 'retry',
)
_HOMES = ('changed', 'everything', 'no_session', 'one_session', 'many_one_home2', 'span_home2', 'span_home4')
_COHORT_BUCKETS = 18
_HOLD_BUCKETS = 32
_SLOTS = 64
_NAME_WORDS = 7
_SLOT_WORDS = _NAME_WORDS + 2 + _COHORT_BUCKETS + 1
_HEAD_WORDS = 6 + 66 + len(_CAUSES)
_TRAILER_WORDS = 3 + _HOLD_BUCKETS
_HOMES_AT = _HEAD_WORDS + 2 + _SLOTS * _SLOT_WORDS
_RECORD = struct.Struct(f'={1 + _HOMES_AT + len(_HOMES) + _TRAILER_WORDS}Q')
_PARSE_OPTIMIZE = {
    'stage/sql/starting', 'stage/sql/optimizing', 'stage/sql/statistics', 'stage/sql/preparing',
}
_EXECUTE = {
    'stage/sql/executing', 'stage/sql/sending data', 'stage/sql/update', 'stage/sql/updating',
    'stage/sql/updating main table', 'stage/sql/updating reference tables',
    'stage/sql/deleting from main table', 'stage/sql/deleting from reference tables',
    'stage/sql/searching rows for update',
}
_BYTES = {'bytes_received': 'protocol_bytes_received', 'bytes_sent': 'protocol_bytes_sent'}


def enable(mysql):
    mysql.sql("""
        UPDATE performance_schema.setup_consumers SET ENABLED='YES'
        WHERE NAME IN ('global_instrumentation', 'thread_instrumentation', 'events_stages_current');
        UPDATE performance_schema.setup_instruments SET ENABLED='YES', TIMED='YES'
        WHERE NAME LIKE 'stage/%';
    """)


def snapshot(mysql):
    rows = mysql.sql(f"""
        WITH host_threads AS (
            SELECT THREAD_ID FROM performance_schema.threads
            WHERE TYPE='FOREGROUND' AND PROCESSLIST_DB='{mysql.database}'
              AND PROCESSLIST_ID <> CONNECTION_ID()
        )
        SELECT THREAD_ID, EVENT_NAME, SUM_TIMER_WAIT
        FROM host_threads JOIN performance_schema.events_stages_summary_by_thread_by_event_name USING (THREAD_ID)
        UNION ALL
        SELECT THREAD_ID, VARIABLE_NAME, VARIABLE_VALUE
        FROM host_threads JOIN performance_schema.status_by_thread USING (THREAD_ID)
        WHERE VARIABLE_NAME IN ('Bytes_received', 'Bytes_sent');
    """)
    threads = {}
    for row in rows.splitlines():
        try:
            thread, name, value = row.split('\t')
            threads.setdefault(int(thread), {})[name.lower()] = int(value)
        except ValueError:
            raise RuntimeError('Invalid MySQL counter row') from None
    if not threads:
        raise RuntimeError('No live MySQL Host threads for benchmark database')
    for counters in threads.values():
        if not _BYTES.keys() <= counters.keys() or not any(k.startswith('stage/') for k in counters):
            raise RuntimeError('Missing MySQL stage or protocol counters')
    return threads


def _bucket(name):
    if name in _PARSE_OPTIMIZE:
        return 'stage_parse_optimize_ms'
    if name in _EXECUTE:
        return 'stage_execute_ms'
    if name == 'stage/sql/waiting for handler commit':
        return 'stage_commit_wait_ms'
    return 'stage_other_ms'


def delta(before, after):
    if before.keys() != after.keys():
        raise RuntimeError('MySQL Host connections changed during benchmark')
    stages = dict.fromkeys(('stage_parse_optimize_ms', 'stage_execute_ms', 'stage_commit_wait_ms', 'stage_other_ms'), 0)
    protocol = dict.fromkeys(_BYTES.values(), 0)
    for thread, counters in after.items():
        previous = before[thread]
        if counters.keys() != previous.keys():
            raise RuntimeError('MySQL counters changed during benchmark')
        for name, value in counters.items():
            change = value - previous[name]
            if change < 0:
                raise RuntimeError('MySQL counter reset during benchmark')
            if name in _BYTES:
                protocol[_BYTES[name]] += change
            else:
                stages[_bucket(name)] += change
    return protocol | {key: ps / 1_000_000_000 for key, ps in stages.items()}


def _unpack(data):
    if len(data) >= 8 and struct.unpack_from('=Q', data) != (_VERSION,):
        raise ValueError('Unsupported MySQL counter version')
    if len(data) != _RECORD.size:
        raise ValueError('Unexpected size of MySQL connection counters')
    return _RECORD.unpack(data)[1:]


def read_wire(directory, pid):
    files = {}
    for path in directory.glob(f'{pid}.*.mysql'):
        lane = path.name.removeprefix(f'{pid}.').removesuffix('.mysql')
        if not lane.isdecimal():
            raise ValueError('Unexpected MySQL lane counter file name')
        files[int(lane)] = path
    if not files:
        raise FileNotFoundError(f'No MySQL connection counters for {pid}')
    lanes = len(files)
    if sorted(files) != list(range(lanes)):
        raise ValueError('MySQL lane counters are missing a lane')
    wire = []
    for lane in range(lanes):
        words = _unpack(files[lane].read_bytes())
        lane_id, lane_count = words[-_TRAILER_WORDS:-_TRAILER_WORDS + 2]
        if lane_id != lane or lane_count != lanes:
            raise ValueError('Unexpected MySQL lane counters')
        wire.append(words)
    return wire


def _total(wire, index):
    return sum(lane[index] for lane in wire)


def window_intervals(first, second, calls):
    if calls <= 0:
        raise ValueError('Empty steady window')
    wall_ms = (second['at'] - first['at']) * 1000
    mysql_ms = second['wait_ms'] - first['wait_ms']
    round_trips = (_total(second['wire'], 0) - _total(first['wire'], 0)) / calls
    stages = delta(first['stages'], second['stages'])
    if len(second['wire']) == 1:
        query_ms = (_total(second['wire'], 5) - _total(first['wire'], 5)) / 1_000_000
        if not 0 < mysql_ms <= query_ms <= wall_ms:
            raise ValueError(f'Steady window intervals do not nest: mysql {mysql_ms} ms, query {query_ms} ms, wall {wall_ms} ms')
        result = {'wall_ms_per_call': wall_ms / calls, 'in_mysql_ms_per_call': mysql_ms / calls,
                  'in_query_outside_mysql_ms_per_call': (query_ms - mysql_ms) / calls,
                  'between_queries_ms_per_call': (wall_ms - query_ms) / calls,
                  'round_trips_per_call': round_trips}
    else:
        lane_ms = [(end[5] - start[5]) / 1_000_000 for start, end in zip(first['wire'], second['wire'], strict=True)]
        for index, ms in enumerate(lane_ms):
            if not 0 <= ms <= wall_ms:
                raise ValueError(f'Steady window lane query time outside its wall time: lane {index} {ms} ms, wall {wall_ms} ms')
        result = {'wall_ms_per_call': wall_ms / calls, 'in_mysql_ms_per_call': mysql_ms / calls,
                  'lane_query_ms_per_call': sum(lane_ms) / calls, 'busiest_lane_query_ms_per_call': max(lane_ms) / calls,
                  'round_trips_per_call': round_trips}
    return {f'window_{key}': round(value, 4) for key, value in result.items()} | {
        f'window_{key}_per_call': round(value / calls, 4) for key, value in stages.items() if key.startswith('stage_')}


def _slot_name(words):
    return struct.pack(f'={_NAME_WORDS}Q', *words).rstrip(b'\0').decode(errors='replace')


def _transitions_delta(before, after, round_trips):
    rewinds, rollbacks = (end - start for start, end in zip(before[:2], after[:2], strict=True))
    if min(rewinds, rollbacks) < 0:
        raise ValueError('MySQL redo counters reset during benchmark')
    transitions = {}
    for at in range(2, len(after), _SLOT_WORDS):
        old, new = before[at:at + _SLOT_WORDS], after[at:at + _SLOT_WORDS]
        name = _slot_name(new[:_NAME_WORDS])
        if not name:
            continue
        if any(old[:_NAME_WORDS]) and old[:_NAME_WORDS] != new[:_NAME_WORDS]:
            raise ValueError('MySQL transition slots changed during benchmark')
        runs, trips, *cohorts, wait_ns = (end - start for start, end in zip(old[_NAME_WORDS:], new[_NAME_WORDS:], strict=True))
        if min(runs, trips, wait_ns, *cohorts) < 0:
            raise ValueError('MySQL transition counters reset during benchmark')
        if runs:
            transitions[name] = {'runs': runs, 'trips': trips, 'wait_ms': wait_ns / 1_000_000, 'members_per_cohort': cohorts}
    if sum(t['trips'] for t in transitions.values()) > round_trips:
        raise ValueError('MySQL transition trips exceed all round trips')
    return {'redos': rewinds, 'group_rollbacks': rollbacks, 'transitions': transitions}


def _homes_delta(values):
    if min(values) < 0:
        raise ValueError('MySQL home counters reset during benchmark')
    homes = dict(zip(_HOMES, values, strict=True))
    partition = homes['everything'] + homes['no_session'] + homes['one_session'] + homes['many_one_home2'] + homes['span_home2']
    multi = homes['many_one_home2'] + homes['span_home2']
    if homes['changed'] != partition or not homes['span_home2'] <= homes['span_home4'] <= multi:
        raise ValueError('MySQL lane homes do not reconcile with commits')
    return homes


def _trailer_delta(before, after):
    wait_ns, *holds = (end - start for start, end in zip(before[2:], after[2:], strict=True))
    if min(wait_ns, *holds) < 0:
        raise ValueError('MySQL wait counters reset during benchmark')
    return {'wait_ms': wait_ns / 1_000_000, 'holds': holds}


def _lane_delta(before, after):
    changes = [end - start for start, end in zip(before[:_HEAD_WORDS], after[:_HEAD_WORDS], strict=True)]
    rounds, sql_bytes, confirmed, inline, opened, query_ns, *groups = changes[:72]
    causes = changes[72:]
    if min(changes) < 0:
        raise ValueError('MySQL counters reset during benchmark')
    if groups[-1]:
        raise ValueError('More than 64 calls in a single committed group')
    if sum(groups) != confirmed:
        raise ValueError(f'MySQL commit groups do not reconcile with confirmed commits: groups={sum(groups)}, confirmed={confirmed}')
    if inline > confirmed:
        raise ValueError('MySQL inline commits exceed confirmed commits')
    if sum(causes) != confirmed:
        raise ValueError('MySQL commit causes do not reconcile with confirmed commits')
    if sum(size * count for size, count in enumerate(groups)) != opened:
        raise ValueError(f'MySQL opened {opened} calls in committed groups')
    homes_end = _HOMES_AT + len(_HOMES)
    return ({'calls': opened, 'commits': confirmed, 'query_ms': query_ns / 1_000_000, 'round_trips': rounds,
             'sql_bytes': sql_bytes, 'inline_commits': inline, 'calls_per_committed_group': groups[:-1],
             'commit_causes': dict(zip(_CAUSES, causes, strict=True))}
            | _transitions_delta(before[_HEAD_WORDS:_HOMES_AT], after[_HEAD_WORDS:_HOMES_AT], rounds)
            | {'homes': _homes_delta([end - start for start, end in zip(before[_HOMES_AT:homes_end], after[_HOMES_AT:homes_end], strict=True)])}
            | _trailer_delta(before[homes_end:], after[homes_end:]))


def _add(left, right):
    if isinstance(left, dict):
        return {key: _add(left[key], right[key]) if key in left and key in right else left.get(key, right.get(key))
                for key in left.keys() | right.keys()}
    if isinstance(left, list):
        return [_add(a, b) for a, b in zip(left, right, strict=True)]
    return left + right


def _sum_counts(values):
    total = values[0]
    for value in values[1:]:
        total = _add(total, value)
    return total


def _hold_us(holds, percent):
    return 2 ** (percentile(holds, percent) + 1) - 1


def wire_delta(before, after, calls, commits):
    if len(before) != len(after):
        raise ValueError('MySQL lanes changed during benchmark')
    lanes = [_lane_delta(start, end) for start, end in zip(before, after, strict=True)]
    total = dict(_sum_counts(lanes))
    if min(total['round_trips'], total['sql_bytes'], total['commits'], total['query_ms']) == 0:
        raise ValueError('Missing or reset MySQL counters')
    if total['commits'] != commits:
        raise ValueError(f"MySQL commit counts disagree: confirmed={total['commits']}, digests={commits}")
    if total['calls'] != calls:
        raise ValueError(f"MySQL opened {total['calls']} calls for {calls} model responses")
    if sum(total['holds']):
        total |= {'hold_p50_us': _hold_us(total['holds'], 50), 'hold_p95_us': _hold_us(total['holds'], 95)}
    total['lanes'] = lanes
    return total


def percentile(groups, percent):
    rank = (sum(groups) * percent + 99) // 100
    for calls, count in enumerate(groups):
        rank -= count
        if rank <= 0:
            return calls
    raise ValueError('No committed groups')


def _transitions(cost, calls):
    if 'transitions' not in cost:
        return {}
    row = {'redos_per_call': round(cost['redos'] / calls, 4),
           'group_rollbacks_per_call': round(cost['group_rollbacks'] / calls, 4)}
    traced = 0
    for name, counts in sorted(cost['transitions'].items(), key=lambda item: -item[1]['trips']):
        traced += counts['trips']
        if counts['runs'] / calls < 0.01:
            continue
        row[f'trips_{name}_per_call'] = round(counts['trips'] / calls, 3)
        cohorts = counts['members_per_cohort']
        if sum(cohorts):
            row[f'cohorts_{name}_per_call'] = round(sum(cohorts) / calls, 3)
            row[f'cohort_{name}_mean'] = round(sum(size * n for size, n in enumerate(cohorts)) / sum(cohorts), 2)
            row[f'cohort_{name}_p50'] = percentile(cohorts, 50)
            row[f'cohort_{name}_p95'] = percentile(cohorts, 95)
    row['trips_outside_transitions_per_call'] = round((cost['round_trips'] - traced) / calls, 3)
    return row


def _homes(cost, calls):
    return {f'homes_{name}_per_call': round(value / calls, 4) for name, value in cost.get('homes', {}).items()}


def _waits(cost, calls):
    if 'wait_ms' not in cost:
        return {}
    row = {'wait_ms_per_call': round(cost['wait_ms'] / calls, 3)}
    for name, counts in cost['transitions'].items():
        if counts['runs'] / calls >= 0.01 and cost['wait_ms']:
            row[f'wait_{name}_share'] = round(counts['wait_ms'] / cost['wait_ms'], 3)
    for key in ('hold_p50_us', 'hold_p95_us'):
        if key in cost:
            row[key] = cost[key]
    return row


def _lanes_per_call(cost, calls):
    row = {}
    for index, lane in enumerate(cost.get('lanes', ())):
        row[f'lane_{index}_commits_per_call'] = round(lane['commits'] / calls, 3)
        row[f'lane_{index}_round_trips_per_call'] = round(lane['round_trips'] / calls, 3)
    return row


def per_call(cost, calls):
    groups = cost['calls_per_committed_group']
    return {
        **{f'commit_{key}_per_call': round(n / calls, 4) for key, n in cost.get('commit_causes', {}).items()},
        'round_trips_per_call': round(cost['round_trips'] / calls, 3),
        'sql_bytes_per_call': round(cost['sql_bytes'] / calls, 1),
        'calls_per_commit_p50': percentile(groups, 50),
        'calls_per_commit_p95': percentile(groups, 95),
        'zero_call_commits_per_call': round(groups[0] / calls, 3),
        'inline_commits_per_call': round(cost['inline_commits'] / calls, 3),
        **{f'{key}_per_call': round(value / calls, 4) for key, value in cost.items()
           if key.startswith(('stage_', 'protocol_'))},
        **_transitions(cost, calls),
        **_homes(cost, calls),
        **_waits(cost, calls),
        **_lanes_per_call(cost, calls),
    }
