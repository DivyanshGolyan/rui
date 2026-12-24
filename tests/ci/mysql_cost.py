import struct


_V2_CAUSES = (
    'standalone', 'unbatched', 'fenced', 'observed_write', 'waiting_writer', 'alone', 'announcement', 'byte_cap',
    'queue_observation', 'settle', 'action_handoff', 'model_handoff', 'pass_end', 'explicit_close', 'retry',
)
_PASS_CAUSES = ('pass_idle', 'pass_cap', 'pass_ending', 'pass_redo')
_V3_CAUSES = tuple('pass_idle' if name == 'pass_end' else name for name in _V2_CAUSES) + _PASS_CAUSES[1:]
_V10_CAUSES = (
    'standalone', 'unbatched', 'fenced', 'observed_write', 'alone', 'announcement', 'byte_cap',
    'observation', 'settle', 'action_handoff', 'model_handoff', 'group_idle', 'explicit_close', 'retry',
)
_LANE_VERSIONS = (7, 8, 9, 10)
_CAUSES_BY_VERSION = {1: (), 2: _V2_CAUSES, 3: _V3_CAUSES, 4: _V3_CAUSES, 5: _V3_CAUSES, 6: _V3_CAUSES,
                      7: _V3_CAUSES, 8: _V3_CAUSES, 9: _V3_CAUSES, 10: _V10_CAUSES}
WIDTHS = ('model_completion', 'model_admission', 'bash_admission')
_BUCKETS = 18
_HOLD_BUCKETS = 32
_SET_BUCKETS = 17
_SLOTS = 64
_NAME_WORDS = 7
_SLOT_WORDS_BY_VERSION = {4: _NAME_WORDS + 3 + _BUCKETS, 5: _NAME_WORDS + 3 + 2 * _BUCKETS,
                          6: _NAME_WORDS + 3 + 2 * _BUCKETS, 7: _NAME_WORDS + 3 + 2 * _BUCKETS + 1,
                          8: _NAME_WORDS + 3 + 2 * _BUCKETS + 1, 9: _NAME_WORDS + 3 + 2 * _BUCKETS + 1}
_SLOT_WORDS_BY_VERSION[10] = _SLOT_WORDS_BY_VERSION[7]
_WAIT_WORDS_BY_VERSION = dict.fromkeys(_LANE_VERSIONS, 1)
_PASS_WORDS_BY_VERSION = {version: 3 + len(WIDTHS) * _BUCKETS + _SLOTS * words for version, words in _SLOT_WORDS_BY_VERSION.items()}
_HOMES = ('changed', 'everything', 'no_session', 'one_session', 'many_one_home2', 'span_home2', 'span_home4')
_HOMES_WORDS_BY_VERSION = {6: len(_HOMES), 7: len(_HOMES), 8: len(_HOMES), 9: len(_HOMES), 10: len(_HOMES)}
_SET_COUNTS = ('shared_waits', 'shared_wait_ns', 'shared_lane_ns', 'page_joined', 'page_fallbacks')
_SET_COUNTS_BY_VERSION = {8: _SET_COUNTS, 9: _SET_COUNTS + ('admit_joined', 'admit_fallbacks')}
_SETS_WORDS_BY_VERSION = {version: 2 * _SET_BUCKETS + len(names) for version, names in _SET_COUNTS_BY_VERSION.items()}
_TRAILER_WORDS_BY_VERSION = {version: 3 + _HOLD_BUCKETS + _SETS_WORDS_BY_VERSION.get(version, 0) for version in _LANE_VERSIONS}


def _record_words(version):
    return (73 + len(_CAUSES_BY_VERSION[version]) + _PASS_WORDS_BY_VERSION.get(version, 0)
            + _HOMES_WORDS_BY_VERSION.get(version, 0) + _TRAILER_WORDS_BY_VERSION.get(version, 0))


_VERSION_BY_WORDS = {_record_words(version) - 1: version for version in _CAUSES_BY_VERSION}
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
    if len(data) < 8:
        raise ValueError('Unexpected size of MySQL connection counters')
    version, = struct.unpack_from('=Q', data)
    if version not in _CAUSES_BY_VERSION:
        raise ValueError('Unsupported MySQL counter version')
    record = struct.Struct(f'={_record_words(version)}Q')
    if len(data) != record.size:
        raise ValueError('Unexpected size of MySQL connection counters')
    return version, record.unpack(data)[1:]


def read_wire(directory, pid):
    path = directory / f'{pid}.mysql'
    if path.exists():
        version, words = _unpack(path.read_bytes())
        if version in _LANE_VERSIONS:
            raise ValueError('MySQL lane counters must be read from per-lane files')
        return words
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
    wire, versions = [], set()
    for lane in range(lanes):
        version, words = _unpack(files[lane].read_bytes())
        if version not in _LANE_VERSIONS:
            raise ValueError('Unexpected MySQL lane counters')
        lane_id, lane_count, *_ = words[-_TRAILER_WORDS_BY_VERSION[version]:]
        if lane_id != lane or lane_count != lanes:
            raise ValueError('Unexpected MySQL lane counters')
        versions.add(version)
        wire.append(words)
    if len(versions) != 1:
        raise ValueError('Unexpected MySQL lane counters')
    return wire


def _lanes(wire):
    return list(wire) if isinstance(wire[0], tuple) else [wire]


def _total(wire, index):
    return sum(lane[index] for lane in _lanes(wire))


def window_intervals(first, second, calls):
    if calls <= 0:
        raise ValueError('Empty steady window')
    wall_ms = (second['at'] - first['at']) * 1000
    mysql_ms = second['wait_ms'] - first['wait_ms']
    round_trips = (_total(second['wire'], 0) - _total(first['wire'], 0)) / calls
    stages = delta(first['stages'], second['stages'])
    if len(_lanes(second['wire'])) == 1:
        query_ms = (_total(second['wire'], 5) - _total(first['wire'], 5)) / 1_000_000
        if not 0 < mysql_ms <= query_ms <= wall_ms:
            raise ValueError(f'Steady window intervals do not nest: mysql {mysql_ms} ms, query {query_ms} ms, wall {wall_ms} ms')
        result = {'wall_ms_per_call': wall_ms / calls, 'in_mysql_ms_per_call': mysql_ms / calls,
                  'in_query_outside_mysql_ms_per_call': (query_ms - mysql_ms) / calls,
                  'between_queries_ms_per_call': (wall_ms - query_ms) / calls,
                  'round_trips_per_call': round_trips}
    else:
        lane_ms = [(end[5] - start[5]) / 1_000_000 for start, end in zip(_lanes(first['wire']), _lanes(second['wire']), strict=True)]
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


def _pass_delta(before, after, round_trips, version):
    slot_words = _SLOT_WORDS_BY_VERSION[version]
    waits = _WAIT_WORDS_BY_VERSION.get(version, 0)
    numbers = [end - start for start, end in zip(before[:3], after[:3], strict=True)]
    start = 3 + len(WIDTHS) * _BUCKETS
    widths = [end - begin for begin, end in zip(before[3:start], after[3:start], strict=True)]
    if min(numbers + widths) < 0:
        raise ValueError('MySQL pass counters reset during benchmark')
    rewinds, rollbacks, passes = numbers
    ready = {name: widths[i * _BUCKETS:(i + 1) * _BUCKETS] for i, name in enumerate(WIDTHS)}
    if any(sum(histogram) != passes for histogram in ready.values()):
        raise ValueError('MySQL ready widths do not reconcile with passes')
    transitions = {}
    for at in range(start, len(after), slot_words):
        old, new = before[at:at + slot_words], after[at:at + slot_words]
        name = _slot_name(new[:_NAME_WORDS])
        if not name:
            continue
        if any(old[:_NAME_WORDS]) and old[:_NAME_WORDS] != new[:_NAME_WORDS]:
            raise ValueError('MySQL transition slots changed during benchmark')
        counted = slot_words - waits
        runs, trips = new[7] - old[7], new[8] - old[8]
        counts = [end - begin for begin, end in zip(old[10:counted], new[10:counted], strict=True)]
        wait_ns = new[-1] - old[-1] if waits else 0
        if min(runs, trips, wait_ns, *counts) < 0:
            raise ValueError('MySQL transition counters reset during benchmark')
        if runs:
            transitions[name] = {'runs': runs, 'trips': trips, 'runs_per_pass': counts[:_BUCKETS]}
            if waits:
                transitions[name]['wait_ms'] = wait_ns / 1_000_000
            if len(counts) > _BUCKETS:
                transitions[name]['members_per_cohort'] = counts[_BUCKETS:]
    if sum(t['trips'] for t in transitions.values()) > round_trips:
        raise ValueError('MySQL transition trips exceed all round trips')
    return {'redos': rewinds, 'group_rollbacks': rollbacks, 'passes': passes, 'ready_per_pass': ready,
            'transitions': transitions}


def _homes_delta(values):
    if min(values) < 0:
        raise ValueError('MySQL home counters reset during benchmark')
    homes = dict(zip(_HOMES, values, strict=True))
    partition = homes['everything'] + homes['no_session'] + homes['one_session'] + homes['many_one_home2'] + homes['span_home2']
    multi = homes['many_one_home2'] + homes['span_home2']
    if homes['changed'] != partition or not homes['span_home2'] <= homes['span_home4'] <= multi:
        raise ValueError('MySQL lane homes do not reconcile with commits')
    return homes


def _trailer_delta(before, after, version):
    _, _, wait_before, *rest_before = before
    _, _, wait_after, *rest_after = after
    holds_before, sets_before = rest_before[:_HOLD_BUCKETS], rest_before[_HOLD_BUCKETS:]
    holds_after, sets_after = rest_after[:_HOLD_BUCKETS], rest_after[_HOLD_BUCKETS:]
    holds = [end - start for start, end in zip(holds_before, holds_after, strict=True)]
    sets = [end - start for start, end in zip(sets_before, sets_after, strict=True)]
    if wait_after < wait_before or min(holds + sets) < 0:
        raise ValueError('MySQL wait counters reset during benchmark')
    result = {'wait_ms': (wait_after - wait_before) / 1_000_000, 'holds': holds}
    if version in _SET_COUNTS_BY_VERSION:
        widths, wall_ns = sets[:_SET_BUCKETS], sets[_SET_BUCKETS:2 * _SET_BUCKETS]
        counts = dict(zip(_SET_COUNTS_BY_VERSION[version], sets[2 * _SET_BUCKETS:], strict=True))
        result['sets'] = {'widths': widths, 'wall_ms': [ns / 1_000_000 for ns in wall_ns], 'shared_waits': counts['shared_waits'],
                          'shared_wait_ms': counts['shared_wait_ns'] / 1_000_000, 'shared_lane_ms': counts['shared_lane_ns'] / 1_000_000,
                          'page_joined': counts['page_joined'], 'page_fallbacks': counts['page_fallbacks']}
        result['sets'] |= {name: counts[name] for name in ('admit_joined', 'admit_fallbacks') if name in counts}
    return result


def _blocks(words, version):
    passes = _PASS_WORDS_BY_VERSION.get(version, 0)
    homes = _HOMES_WORDS_BY_VERSION.get(version, 0)
    trailer = _TRAILER_WORDS_BY_VERSION.get(version, 0)
    end = len(words) - trailer
    return words[:end - homes - passes], words[end - homes - passes:end - homes], words[end - homes:end], words[end:]


def _lane_delta(before, after):
    version = _VERSION_BY_WORDS.get(len(after))
    if version is None or len(before) != len(after):
        raise ValueError('Unexpected size of MySQL connection counters')
    (head_before, head_after), (passes_before, passes_after), (homes_before, homes_after), (trailer_before, trailer_after) = (
        zip(_blocks(before, version), _blocks(after, version)))
    changes = [end - start for start, end in zip(head_before, head_after, strict=True)]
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
    if causes and sum(causes) != confirmed:
        raise ValueError('MySQL commit causes do not reconcile with confirmed commits')
    if sum(size * count for size, count in enumerate(groups)) != opened:
        raise ValueError(f'MySQL opened {opened} calls in committed groups')
    result = {'calls': opened, 'commits': confirmed, 'query_ms': query_ns / 1_000_000, 'round_trips': rounds,
              'sql_bytes': sql_bytes, 'inline_commits': inline, 'calls_per_committed_group': groups[:-1]}
    if causes:
        result['commit_causes'] = dict(zip(_CAUSES_BY_VERSION[version], causes, strict=True))
    if passes_after:
        result |= _pass_delta(passes_before, passes_after, rounds, version)
    if homes_after:
        result['homes'] = _homes_delta([end - start for start, end in zip(homes_before, homes_after, strict=True)])
    if trailer_after:
        result |= _trailer_delta(trailer_before, trailer_after, version)
    return result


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
    before_lanes, after_lanes = _lanes(before), _lanes(after)
    if len(before_lanes) != len(after_lanes):
        raise ValueError('MySQL lanes changed during benchmark')
    lanes = [_lane_delta(start, end) for start, end in zip(before_lanes, after_lanes, strict=True)]
    total = dict(_sum_counts(lanes))
    if min(total['round_trips'], total['sql_bytes'], total['commits'], total['query_ms']) == 0:
        raise ValueError('Missing or reset MySQL counters')
    if total['commits'] != commits:
        raise ValueError(f"MySQL commit counts disagree: confirmed={total['commits']}, digests={commits}")
    if total['calls'] != calls:
        raise ValueError(f"MySQL opened {total['calls']} calls for {calls} model responses")
    if sum(total.get('holds', ())):
        total |= {'hold_p50_us': _hold_us(total['holds'], 50), 'hold_p95_us': _hold_us(total['holds'], 95)}
    if isinstance(after[0], tuple):
        total['lanes'] = lanes
    return total


def percentile(groups, percent):
    rank = (sum(groups) * percent + 99) // 100
    for calls, count in enumerate(groups):
        rank -= count
        if rank <= 0:
            return calls
    raise ValueError('No committed groups')


def _busy(histogram):
    return [0, *histogram[1:]]


def _passes(cost, calls):
    if 'passes' not in cost:
        return {}
    row = {'redos_per_call': round(cost['redos'] / calls, 4),
           'group_rollbacks_per_call': round(cost['group_rollbacks'] / calls, 4),
           'passes_per_call': round(cost['passes'] / calls, 3)}
    for name, histogram in cost['ready_per_pass'].items():
        busy = _busy(histogram)
        row[f'ready_{name}_busy_share'] = round(sum(busy) / cost['passes'], 3) if cost['passes'] else 0
        if sum(busy):
            row[f'ready_{name}_p50'] = percentile(busy[1:], 50) + 1
            row[f'ready_{name}_p95'] = percentile(busy[1:], 95) + 1
    traced = 0
    for name, counts in sorted(cost['transitions'].items(), key=lambda item: -item[1]['trips']):
        traced += counts['trips']
        if counts['runs'] / calls < 0.01:
            continue
        row[f'trips_{name}_per_call'] = round(counts['trips'] / calls, 3)
        row[f'same_pass_{name}_p95'] = percentile(counts['runs_per_pass'][1:], 95) + 1
        cohorts = counts.get('members_per_cohort', [])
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
    causes = cost.get('commit_causes', {})
    if 'pass_idle' in causes:
        causes = causes | {'pass_end': sum(causes[name] for name in _PASS_CAUSES)}
    return {
        **{f'commit_{key}_per_call': round(n / calls, 4) for key, n in causes.items()},
        'round_trips_per_call': round(cost['round_trips'] / calls, 3),
        'sql_bytes_per_call': round(cost['sql_bytes'] / calls, 1),
        'calls_per_pass_p50': percentile(groups, 50),
        'calls_per_pass_p95': percentile(groups, 95),
        'zero_call_commits_per_call': round(groups[0] / calls, 3),
        'inline_commits_per_call': round(cost['inline_commits'] / calls, 3),
        **{f'{key}_per_call': round(value / calls, 4) for key, value in cost.items()
           if key.startswith(('stage_', 'protocol_'))},
        **_passes(cost, calls),
        **_homes(cost, calls),
        **_waits(cost, calls),
        **_lanes_per_call(cost, calls),
    }
