import json
from pathlib import Path

from bench import box, climb, run


def results(directory, expected=None, size=box.DEFAULT_SIZE):
    paths = sorted(Path(directory).rglob('result.json'), key=lambda path: path.stat().st_mtime_ns)
    found = []
    for path in paths:
        result = json.loads(path.read_text())
        if result.get('format') != run.RESULT_FORMAT:
            raise run.UsageError(f'{path} was written by another version of the benchmark; use a fresh --out')
        if result.get('size') != size.record:
            raise run.UsageError(f'{path} does not match the server size {size.label}; use a fresh --out')
        found.append(result)
    held = {(one['harness'], one['box']['kind']) for one in found}
    if len(held | ({expected} - {None})) > 1:
        raise run.UsageError(f'{directory} holds results of {sorted(held)}')
    return found


def free_directory(parent, name):
    number = 1
    while (path := parent / f'{name}-{number}').exists():
        number += 1
    return path


def run_levels(harness, seed, levels, box_kind, out, say=print, size=box.DEFAULT_SIZE, **options):
    manifest = run.load_manifest(harness)
    last_line = None

    def progress(level):
        nonlocal last_line
        line = level_line(manifest['name'], seed, level, size, manifest['embedded'])
        if line != last_line:
            say(line)
            last_line = line

    result = run.run(harness, levels, seed, box_kind, out, say=progress, size=size, **options)
    say(run_line(result, size))
    return result


def climbed(harness, box_kind, directory, choose, top, once=False, say=print, size=box.DEFAULT_SIZE, **options):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, exist_ok=True)
    options['bin_dir'] = options.get('bin_dir') or directory / 'bin'
    name = run.load_manifest(harness)['name']
    mine = (name, box_kind)
    while move := choose(results(directory, mine, size)):
        seed, levels, hold = move
        out = free_directory(directory, seed)
        result = run_levels(harness, seed, levels, box_kind, out, say, size, hold=hold, **options)
        never_ready = result['exited_before_ready'] and result['outcome'] == 'invalid'
        if once or never_ready:
            break
    done = results(directory, mine, size)
    score = {'harness': name, 'size': size.record, **climb.score(done, top), 'official': all(one['official'] for one in done)}
    (directory / 'score.json').write_text(json.dumps(score, indent=1) + '\n')
    return score


def find(harness, box_kind, directory, start=climb.START, top=climb.MAX, previous=None, **options):
    def choose(done):
        levels = climb.next_find(done, start, top, previous)
        return levels and (climb.FIND_SEED, levels, False)
    return climbed(harness, box_kind, directory, choose, top, once=True, **options)


def hold(harness, box_kind, directory, top=climb.MAX, **options):
    def choose(done):
        try:
            move = climb.next_hold(done, top)
        except ValueError as error:
            raise run.UsageError(f'{directory}: {error}')
        return move and (move[0], [move[1]], True)
    return climbed(harness, box_kind, directory, choose, top, once=True, **options)


def climb_all(harness, box_kind, directory, start=climb.START, top=climb.MAX, previous=None, **options):
    return climbed(harness, box_kind, directory, lambda done: climb.next_run(done, start, top, previous), top, **options)


def shown_share(calls, ideal):
    return f'{calls * 1000 // ideal / 10:.1f}%'


def use_by_part(level, size, embedded):
    memory, cpu = level.get('memory'), level.get('vcpus_by_group')
    if not memory:
        return []
    held = {name: group['peak_bytes'] for name, group in memory['own_bytes_by_group'].items()}
    commands = ('commands', ('commands',), held['commands'])
    if embedded:
        parts = (('harness+client', ('adapter', 'harness'), memory['harness_bytes']), commands)
    else:
        parts = (('harness', ('harness',), memory['harness_bytes']), commands, ('client', ('adapter',), held['adapter']))
    words = [f"{label}_cpu={sum(cpu[name] for name in names):.3f}/{box.VCPUS}vCPUs"
             for label, names, _ in parts] if cpu else []
    return words + [f"{label}_memory={peak / (1 << 20):.0f}MiB/{size.memory_gib}GiB" for label, _, peak in parts]


def level_line(harness, seed, level, size, embedded):
    words = [f"{harness} size={size.label} seed={seed} level={level['level']} agents={level['agents']} {level['outcome'].upper()}"]
    if level.get('share') is not None:
        words.append(f"calls={shown_share(level['calls'], level['ideal_calls'])} of ideal")
    if level.get('window_s') is not None:
        words.append(f"measured={level['window_s']:.0f}s")
    if delay := level.get('delay_s'):
        words.append('delay_p50/p95/p99=' + '/'.join(f"{delay[q] * 1000:.0f}" for q in ('p50', 'p95', 'p99')) + 'ms')
    words += use_by_part(level, size, embedded)
    if cpu := level.get('cpu_ms_per_call'):
        words.append(f"total_cpu_per_call={cpu['total']:.1f}ms")
    if memory := level.get('memory'):
        words.append(f"total_with_file_cache={memory['peak_bytes'] / (1 << 20):.0f}MiB")
    if level.get('disk_write_bytes_per_s') is not None:
        words.append(f"disk_writes={level['disk_write_bytes_per_s']:.0f}B/s")
    if level['reasons']:
        words.append(f"reason: {level['reasons'][0]}")
    return ' '.join(words)


def run_line(result, size):
    words = [f"{result['harness']} size={size.label} seed={result['seed']} {result['outcome'].upper()} passed={result['passed']}"]
    if result['broke_at'] is not None:
        words.append(f"broke_at={result['broke_at']} rule={result['broke_rule']}")
    if result['reasons']:
        words.append(f"reason: {result['reasons'][0]}")
    if errors := result.get('cleanup_errors'):
        words.append('cleanup failed: ' + '; '.join(errors))
    if not result['files_checked']:
        words.append('files not checked')
    if not result['official']:
        words.append('(unofficial)')
    return ' '.join(words)


def changes(sensitivity):
    return ' '.join(f"{rule}@{value}={'pass' if passed else 'fail'}"
                    for rule, by_value in sensitivity.items() for value, passed in by_value.items())


def summary(directory, size=box.DEFAULT_SIZE, top=climb.MAX):
    lines = []
    done = results(directory, size=size)
    for result in done:
        for level in result['levels']:
            lines.append(level_line(result['harness'], result['seed'], level, size, result['embedded']))
            if sensitivity := level.get('sensitivity'):
                lines.append(f'  {changes(sensitivity)}')
        lines.append(run_line(result, size))
    if done:
        score = climb.score(done, top)
        lines.append(f"{done[0]['harness']} size={size.label} score={score['score']}" +
                     (f" broke_at={score['broke_at']} rule={score['broke_rule']}" if score['score'] is not None
                      else f" ({score['reason']})"))
    return lines
