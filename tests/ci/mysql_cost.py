import struct


_V2_CAUSES = (
    'standalone', 'unbatched', 'fenced', 'observed_write', 'waiting_writer', 'alone', 'announcement', 'byte_cap',
    'queue_observation', 'settle', 'action_handoff', 'model_handoff', 'pass_end', 'explicit_close', 'retry',
)
_PASS_CAUSES = ('pass_idle', 'pass_cap', 'pass_ending', 'pass_redo')
_V3_CAUSES = tuple('pass_idle' if name == 'pass_end' else name for name in _V2_CAUSES) + _PASS_CAUSES[1:]
_CAUSES_BY_VERSION = {1: (), 2: _V2_CAUSES, 3: _V3_CAUSES}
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


def read_wire(directory, pid):
    data = (directory / f'{pid}.mysql').read_bytes()
    if len(data) < 8:
        raise ValueError('Unexpected size of MySQL connection counters')
    version, = struct.unpack_from('=Q', data)
    if version not in _CAUSES_BY_VERSION:
        raise ValueError('Unsupported MySQL counter version')
    words = 73 + len(_CAUSES_BY_VERSION[version])
    record = struct.Struct(f'={words}Q')
    if len(data) != record.size:
        raise ValueError('Unexpected size of MySQL connection counters')
    return record.unpack(data)[1:]


def wire_delta(before, after, calls, commits):
    changes = [end - start for start, end in zip(before, after, strict=True)]
    rounds, sql_bytes, confirmed, inline, opened, query_ns, *groups = changes[:72]
    causes = changes[72:]
    names = next((keys for keys in _CAUSES_BY_VERSION.values() if len(keys) == len(causes)), None)
    if names is None or (causes and sum(causes) != confirmed):
        raise ValueError('MySQL commit causes do not reconcile with confirmed commits')
    if len(groups) != 66 or min(changes) < 0 or min(rounds, sql_bytes, confirmed, query_ns) == 0:
        raise ValueError('Missing or reset MySQL counters')
    if groups[-1]:
        raise ValueError('More than 64 calls in a single committed group')
    if sum(groups) != confirmed or confirmed != commits or inline > confirmed:
        raise ValueError(f'MySQL commit counts disagree: groups={sum(groups)}, confirmed={confirmed}, digests={commits}')
    if sum(size * count for size, count in enumerate(groups)) != opened or opened != calls:
        raise ValueError(f'MySQL opened {opened} calls for {calls} model responses')
    result = {'query_ms': query_ns / 1_000_000, 'round_trips': rounds, 'sql_bytes': sql_bytes, 'inline_commits': inline,
              'calls_per_committed_group': groups[:-1]}
    if causes:
        result['commit_causes'] = dict(zip(names, causes, strict=True))
    return result


def percentile(groups, percent):
    rank = (sum(groups) * percent + 99) // 100
    for calls, count in enumerate(groups):
        rank -= count
        if rank <= 0:
            return calls
    raise ValueError('No committed groups')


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
    }
