import json
from pathlib import Path

from bench import box, climb, run


def results(directory):
    paths = sorted(Path(directory).rglob('result.json'), key=lambda path: path.stat().st_mtime_ns)
    found = []
    for path in paths:
        result = json.loads(path.read_text())
        if result.get('format') != run.RESULT_FORMAT:
            raise run.UsageError(f'{path} was written by another version of the benchmark; use a fresh --out')
        found.append(result)
    return found


def free_directory(parent, name):
    number = 1
    while (path := parent / f'{name}-{number}').exists():
        number += 1
    return path


def size_of(result):
    return box.Size(result['size']['vcpus'])


def held(directory, harness, box_kind, size):
    done = results(directory)
    mine = (harness, box_kind, size.vcpus)
    other = {(one['harness'], one['box']['kind'], one['size']['vcpus']) for one in done} - {mine}
    if other:
        raise run.UsageError(f'{directory} holds results of {sorted(other)}')
    return done


def run_levels(harness, seed, levels, box_kind, size, directory, say=print, **options):
    name = run.load_manifest(harness)['name']
    out = free_directory(directory, seed)
    result = run.run(harness, levels, seed, box_kind, size, out,
                     say=lambda level: say(level_line(name, size, seed, level)), **options)
    say(run_line(result))
    return result


def climbed(harness, box_kind, size, directory, choose, once=False, say=print, **options):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, exist_ok=True)
    options['bin_dir'] = options.get('bin_dir') or directory / 'bin'
    name = run.load_manifest(harness)['name']
    while move := choose(held(directory, name, box_kind, size)):
        result = run_levels(harness, *move, box_kind, size, directory, say, **options)
        never_ready = result['exited_before_ready'] and result['outcome'] == 'invalid'
        if once or never_ready:
            break
    done = results(directory)
    score = {'harness': name, 'size': size.record(), **climb.score(done), 'official': all(one['official'] for one in done)}
    (directory / 'score.json').write_text(json.dumps(score, indent=1) + '\n')
    return score


def find(harness, box_kind, size, directory, start=climb.START, top=climb.MAX, **options):
    def choose(done):
        levels = climb.next_find(done, start, top)
        return levels and (climb.FIND_SEED, levels)
    return climbed(harness, box_kind, size, directory, choose, once=True, **options)


def confirm(harness, box_kind, size, directory, seed, **options):
    def choose(done):
        try:
            levels = climb.next_confirm(done, seed)
        except ValueError as error:
            raise run.UsageError(f'{directory}: {error}')
        return levels and (seed, levels)
    return climbed(harness, box_kind, size, directory, choose, once=True, **options)


def climb_all(harness, box_kind, size, directory, start=climb.START, top=climb.MAX, **options):
    return climbed(harness, box_kind, size, directory, lambda done: climb.next_run(done, start, top), **options)


def level_line(harness, size, seed, level):
    words = [f"{harness} size={size.label} seed={seed} level={level['level']} agents={level['agents']} {level['outcome'].upper()}"]
    if level.get('share') is not None:
        words.append(f"calls={level['share']:.1%} of ideal")
    if delay := level.get('delay_s'):
        words.append('delay_p50/p95/p99=' + '/'.join(f"{delay[q] * 1000:.0f}" for q in ('p50', 'p95', 'p99')) + 'ms')
    if memory := level.get('memory'):
        sizes = (('harness', memory['harness_bytes']), ('commands', memory['own_bytes_by_group']['commands']['peak_bytes']),
                 ('total_with_file_cache', memory['peak_bytes']))
        words += [f'{name}={size / (1 << 20):.0f}MiB' for name, size in sizes]
    if cpu := level.get('cpu_ms_per_call'):
        words.append(f"cpu={cpu['total']:.1f}ms/call")
    if level['reasons']:
        words.append(f"reason: {level['reasons'][0]}")
    return ' '.join(words)


def run_line(result):
    words = [f"{result['harness']} size={size_of(result).label} seed={result['seed']} {result['outcome'].upper()} passed={result['passed']}"]
    if result['broke_at'] is not None:
        words.append(f"broke_at={result['broke_at']} rule={result['broke_rule']}")
    if result['reasons']:
        words.append(f"reason: {result['reasons'][0]}")
    if not result['files_checked']:
        words.append('files not checked')
    if not result['official']:
        words.append('(unofficial)')
    return ' '.join(words)


def changes(sensitivity):
    return ' '.join(f"{rule}@{value}={'pass' if passed else 'fail'}"
                    for rule, by_value in sensitivity.items() for value, passed in by_value.items())


def summary(directory):
    lines = []
    done = results(directory)
    if len(sizes := {size_of(one) for one in done}) > 1:
        raise run.UsageError(f'{directory} holds results of sizes {sorted(size.label for size in sizes)}')
    for result in done:
        for level in result['levels']:
            lines.append(level_line(result['harness'], size_of(result), result['seed'], level))
            if sensitivity := level.get('sensitivity'):
                lines.append(f'  {changes(sensitivity)}')
        lines.append(run_line(result))
    if done:
        score = climb.score(done)
        lines.append(f"{done[0]['harness']} size={size_of(done[0]).label} score={score['score']}" +
                     (f" broke_at={score['broke_at']} rule={score['broke_rule']}" if score['score'] is not None
                      else f" ({score['reason']})"))
    return lines
