from collections import defaultdict
from itertools import pairwise

from mixed_workload import distribution


OFFERS = ('bash_direct', 'bash_not_single', 'bash_launch_closed', 'bash_fault', 'bash_no_credit',
          'bash_preparation_busy', 'bash_cover_failed', 'bash_offer_declined')
PHASES = ('model_settlement_committed', 'bash_prepare_start', 'bash_prepared',
          'bash_durable', 'bash_handoff_committed', 'bash_exit_observed',
          'bash_retired', 'bash_result_returned')
GAPS = ('flush_to_settlement', 'settlement_to_prepare_start', 'preparation',
        'prepared_to_durable', 'durable_to_handoff', 'handoff_to_exit_observed',
        'exit_observed_to_retirement', 'retirement_to_result', 'result_to_next_request')
GROUP_FIELDS = ('group_open_ns', 'ticket_asked_ns', 'commit_requested_ns', 'commit_sent_ns',
                'commit_reply_ns', 'commit_ack_ns', 'other_query_ns', 'other_queries')
GROUP_WAIT = ('parked_to_request', 'request_to_send', 'send_to_reply', 'reply_to_ack', 'ack_to_ready')
GROUP_INTERVALS = ('open_to_ask', 'ask_to_request', *GROUP_WAIT[1:])
REMOVED = 'provider_completion_removed'
ADVANCE = ('preparation_advance_started', 'preparation_advance_completed')
PAGE = ('model_page_start', 'model_page_end')
MODEL = ('model_admitted', 'preparation_started', 'preparation_completed', 'model_preparation_released')
MODEL_PHASES = (*MODEL, *ADVANCE, *PAGE, 'model_auth_start', 'model_parked', 'model_durable')
ADMISSION = ('result_to_store_request', 'store_queue', 'store_held', 'store_return_to_admission', 'admission_to_request')


def _distribution(values):
    return distribution(values) | {'mean': sum(values) / len(values)} if values else {'n': 0}


def _read(events, operations):
    traces = defaultdict(dict)
    depths = {}
    admissions = {}
    lost = False
    for event in events:
        try:
            phase = event['rui_test_phase']
            lost |= event.get('trace_lost') is True
            if phase not in (*PHASES, *OFFERS, 'bash_parked', 'bash_ticket_ready', REMOVED, *MODEL_PHASES):
                continue
            op = int(event['operation'])
            if op not in operations:
                continue
            at = int(event['at_ns'])
            if at < 0:
                continue
            if phase == 'model_admitted':
                admission = tuple(int(event[k]) for k in ('requested_ns', 'acquired_ns', 'released_ns')) + (at,)
                admissions[op] = None if op in admissions else admission
            if phase in ADVANCE or phase in PAGE:
                traces[op].setdefault(phase, []).append(at)
                continue
            if phase == REMOVED:
                depth = int(event['queued_after'])
                if depth < 0:
                    continue
                depths[op] = depth
        except (KeyError, TypeError, ValueError, OverflowError):
            continue
        trace = traces[op]
        if phase == 'bash_ticket_ready' and any(k in event for k in GROUP_FIELDS):
            trace['group'] = tuple(event.get(k) for k in GROUP_FIELDS)
        trace[phase] = None if phase in trace else at
    return traces, depths, admissions, lost


def _ready(trace):
    if 'bash_parked' not in trace:
        return trace.get('bash_durable') if 'bash_ticket_ready' not in trace else None
    ready = trace.get('bash_ticket_ready')
    parked = trace['bash_parked']
    prepared = trace.get('bash_prepared')
    if None in (ready, parked, prepared) or ready < prepared:
        return None
    return max(parked, ready)


def _timings(calls):
    counts = dict(expected=len(calls), valid=0, missing=0, out_of_order=0,
                  duplicates=0, flush_overlaps=0, parked=0)
    samples = {name: [] for name in (*GAPS, 'parked')}
    samples.update(parked_to_ready=[], ready_to_observed=[], slot=[], flush_to_removal=[], removal_to_settlement=[])
    samples.update({name: [] for name in (*ADMISSION, 'result_to_admission')})
    for sent, received, trace, admission in calls:
        if received is None or any(name not in trace for name in PHASES):
            counts['missing'] += 1
            continue
        if any(at is None for name, at in trace.items() if name in PHASES or name == 'bash_parked'):
            counts['duplicates'] += 1
            continue
        times = [trace[name] for name in PHASES]
        times.append(round(received * 1e9))
        parked = trace.get('bash_parked')
        if times != sorted(times) or (parked is not None and not trace['bash_prepared'] <= parked <= trace['bash_durable']):
            counts['out_of_order'] += 1
            continue
        if sent > times[0]:
            counts['flush_overlaps'] += 1
            continue
        counts['valid'] += 1
        samples['slot'].append((trace['bash_handoff_committed'] - trace['bash_prepare_start']) / 1e6)
        if admission is not None:
            steps = [trace['bash_result_returned'], *admission, times[-1]]
            if steps == sorted(steps):
                samples['result_to_admission'].append((admission[-1] - steps[0]) / 1e6)
                for name, (start, end) in zip(ADMISSION, pairwise(steps), strict=True):
                    samples[name].append((end - start) / 1e6)
        removed = trace.get(REMOVED)
        if removed is not None and sent <= removed <= times[0]:
            samples['flush_to_removal'].append((removed - sent) / 1e6)
            samples['removal_to_settlement'].append((times[0] - removed) / 1e6)
        if parked is not None:
            counts['parked'] += 1
            ready = _ready(trace)
            if ready is not None and ready <= trace['bash_durable']:
                samples['parked_to_ready'].append((ready - parked) / 1e6)
                samples['ready_to_observed'].append((trace['bash_durable'] - ready) / 1e6)
            samples['parked'].append((trace['bash_durable'] - parked) / 1e6)
        for name, (start, end) in zip(GAPS, pairwise([sent, *times]), strict=True):
            samples[name].append((end - start) / 1e6)
    return counts | {'ms': {name: _distribution(values) for name, values in samples.items()}}


def _intervals(trace, phases, lo, hi):
    starts, stops = (trace.get(phase, []) for phase in phases)
    if len(starts) != len(stops):
        return None
    pairs = list(zip(starts, stops))
    for start, end in pairs:
        if not lo <= start <= end <= hi:
            return None
        lo = end
    return pairs


def _model(traces, begin, end):
    samples = {key: [] for key in ('occupied', 'setup', 'between_advances', 'advance_outside_page',
                                   'page_read', 'prepared_to_release', 'auth_to_release', 'provider_parked')}
    expected = valid = 0
    for trace in traces:
        start, ready, prepared, released = (trace.get(phase) for phase in MODEL)
        if start is None or not begin <= start < end:
            continue
        expected += 1
        if None in (ready, prepared, released) or not start <= ready <= prepared <= released:
            continue
        advances = _intervals(trace, ADVANCE, ready, prepared)
        pages = _intervals(trace, PAGE, ready, prepared)
        if not advances or pages is None or any(not any(a <= x <= y <= b for a, b in advances) for x, y in pages):
            continue
        valid += 1
        active = sum(b - a for a, b in advances)
        reads = sum(b - a for a, b in pages)
        samples['occupied'].append(released - start)
        samples['setup'].append(ready - start)
        samples['between_advances'].append(prepared - ready - active)
        samples['advance_outside_page'].append(active - reads)
        samples['page_read'].append(reads)
        samples['prepared_to_release'].append(released - prepared)
        auth = trace.get('model_auth_start')
        if auth is not None and prepared <= auth <= released:
            samples['auth_to_release'].append(released - auth)
        parked, durable = trace.get('model_parked'), trace.get('model_durable')
        if parked is not None and durable is not None and released <= parked <= durable:
            samples['provider_parked'].append(durable - parked)
    return dict(expected=expected, valid=valid,
                ms={key: _distribution([v / 1e6 for v in values]) for key, values in samples.items()},
                slot=_slot(traces, begin, end, 'model_admitted', 'model_preparation_released'))


def _slot(traces, begin, end, first, last):
    intervals = []
    incomplete = 0
    for trace in traces:
        start = trace.get(first)
        stop = trace.get(last)
        if start is None or stop is None or start > stop:
            incomplete += 1
        elif start < end and stop > begin:
            intervals.append((max(begin, start), min(end, stop)))
    occupied = overlaps = 0
    cursor = begin
    for start, stop in sorted(intervals):
        overlaps += start < cursor
        occupied += max(0, stop - max(start, cursor))
        cursor = max(cursor, stop)
    fraction = occupied / (end - begin)
    return dict(intervals=len(intervals), incomplete=incomplete, overlaps=overlaps,
                observed_fraction=fraction, fraction=None if incomplete else fraction,
                mean_busy=sum(stop - start for start, stop in intervals) / (end - begin))


def _group_intervals(trace, samples, queries):
    fields = trace['group']
    if not all(isinstance(v, str) and v.isascii() and v.isdecimal() and len(v) <= 20 for v in fields):
        return None
    *marks, other_ns, count = map(int, fields)
    marks.append(trace['bash_ticket_ready'])
    parked = trace['bash_parked']
    opened, asked, requested = marks[:3]
    if not opened or asked > parked or marks != sorted(marks) or other_ns > requested - asked:
        return None
    for name, (left, right) in zip(GROUP_INTERVALS, pairwise(marks), strict=True):
        samples[name].append((right - left) / 1e6)
    samples['other_query'].append(other_ns / 1e6)
    queries.append(count)
    return pairwise([parked, *(max(parked, mark) for mark in marks[2:])])


def _selection(traces, begin, end):
    waits = defaultdict(list)
    changes = defaultdict(lambda: [0] * (4 + len(GROUP_WAIT)))
    samples = {name: [] for name in (*GROUP_INTERVALS, 'other_query')}
    queries = []
    expected = 0
    for trace in traces:
        offers = trace.keys() & set(OFFERS)
        if len(offers) != 1:
            return None
        reason = offers.pop()
        settled, start, durable, stop = (trace.get(k) for k in (
            'model_settlement_committed', 'bash_prepare_start', 'bash_durable', 'bash_handoff_committed'))
        parked = trace.get('bash_parked', durable)
        ready = _ready(trace)
        times = [trace[reason], settled, start, trace.get('bash_prepared'), parked, ready, durable, stop]
        if None in times or times != sorted(times):
            return None
        if begin <= settled < end:
            waits[reason].append((start - settled) / 1e6)
        intervals = [(settled, start), (start, stop), (parked, durable), (ready, durable)]
        if 'bash_parked' in trace:
            expected += 1
            if 'group' in trace:
                stages = _group_intervals(trace, samples, queries)
                if stages is None:
                    return None
                intervals.extend(stages)
        for i, (left, right) in enumerate(intervals):
            if left < end and right > begin:
                changes[max(left, begin)][i] += 1
                changes[min(right, end)][i] -= 1
    pending = busy = parked = total = held = paused = observed = published = peak = 0
    cursor = begin
    active = [0] * len(GROUP_WAIT)
    weighted = [0] * len(GROUP_WAIT)
    for at, (delta, slots, parks, releases, *stages) in sorted(changes.items()):
        area = pending * (at - cursor)
        share = area / busy if busy else 0
        for i, change in enumerate(stages):
            weighted[i] += share * active[i]
            active[i] += change
        total += area
        held += area if busy else 0
        paused += share * parked
        observed += share * published
        published += releases
        pending += delta
        busy += slots
        parked += parks
        if not 0 <= published <= parked <= busy:
            return None
        peak = max(peak, pending)
        cursor = at
    group = dict(expected=expected, valid=len(queries), other_queries=_distribution(queries),
                 ms={name: _distribution(values) for name, values in samples.items()},
                 pending_seconds={name: value / 1e9 for name, value in zip(GROUP_WAIT, weighted, strict=True)})
    return dict(group=group, settled_wait_ms={k: _distribution(v) for k, v in waits.items()},
                parked_seconds=dict(before_ready=(paused - observed) / 1e9, after_ready=observed / 1e9),
                mean_pending=total / (end - begin), peak_pending=peak,
                pending_seconds=dict(parked=paused / 1e9, other_busy=(held - paused) / 1e9,
                                     unoccupied=(total - held) / 1e9))


def summarize(events, window, response_ids):
    begin, end = round(window.begin * 1e9), round(window.end * 1e9)
    traces, depths, admissions, lost = _read(events, set(response_ids.values()))
    groups = {'bash': [], 'bash_wait': []}
    slot_ops = {response_ids[rid] for rid in window.all_bash}
    for rid, (kind, sent, _) in window.flushed.items():
        if kind in groups:
            op = response_ids[rid]
            slot_ops.add(op)
            successor, received = window.followups.get(rid, (None, None))
            admission = admissions.get(response_ids.get(successor))
            groups[kind].append((round(sent * 1e9), received, traces[op], admission))
    queue = [depth for op, depth in depths.items()
             if (at := traces[op][REMOVED]) is not None and begin <= at < end]
    return {**{kind: _timings(calls) for kind, calls in groups.items()},
            'slot': _slot((traces[op] for op in slot_ops), begin, end, 'bash_prepare_start', 'bash_handoff_committed'),
            'model': _model([traces[op] for op in response_ids.values()], begin, end),
            'selection': _selection((traces[op] for op in slot_ops), begin, end),
            'trace_lost': lost,
            'queue_expected_all': len(response_ids),
            'queue_valid_all': sum(traces[op][REMOVED] is not None for op in depths),
            'queued_after': _distribution(queue)}


def checked(events, window, operations, *, require_group=False):
    result = summarize(events, window, operations)
    if result['trace_lost'] or result['queue_valid_all'] != len(operations):
        raise ValueError('Incomplete completion observations')
    if result['selection'] is None:
        raise ValueError('Incomplete Bash selection observations')
    coverage = result['selection']['group']
    if (require_group or coverage['valid']) and coverage['valid'] != coverage['expected']:
        raise ValueError('Incomplete Bash group observations')
    model = result['model']
    if (result['slot']['fraction'] is None or model['slot']['fraction'] is None
            or not model['valid'] or model['valid'] != model['expected']):
        raise ValueError(f"Incomplete preparation observations: Bash slot {result['slot']['incomplete']} incomplete, "
                         f"model slot {model['slot']['incomplete']} incomplete, model {model['valid']} of {model['expected']} valid")
    for kind in ('bash', 'bash_wait'):
        group = result[kind]
        if group['valid'] != group['expected'] or group['ms']['result_to_admission']['n'] != group['expected']:
            raise ValueError(f'Incomplete {kind} follow-up observations')
    return result
