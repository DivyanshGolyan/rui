import argparse
import os
import signal
import sys
from pathlib import Path

from bench import box, climb, report, run


def setting(text):
    key, equals, value = text.partition('=')
    if not equals or not key:
        raise argparse.ArgumentTypeError(f'{text!r} is not key=value')
    return key, str(Path(value).resolve()) if os.sep in value and Path(value).exists() else value


TIMES = ('settle', 'window', 'min_calls', 'max_window')


def levels(text):
    try:
        return [int(word) for word in text.split(',')]
    except ValueError:
        raise argparse.ArgumentTypeError(f'{text!r} is not a list of agent counts')


def server_size(text):
    gib = int(text)
    if gib < 1:
        raise argparse.ArgumentTypeError('memory must be a positive number of GiB')
    return box.Size(gib)


def parser():
    top = argparse.ArgumentParser(prog='python3 -m bench')
    commands = top.add_subparsers(dest='command', required=True)
    one = commands.add_parser('run', help='run the given levels once')
    one.add_argument('--levels', type=levels, required=True)
    one.add_argument('--seed', default=climb.SEEDS[0])
    finding = commands.add_parser('find', help='grow by half to find the breaking point')
    confirming = commands.add_parser('confirm', help='grow by 5%% below the breaking point with one seed')
    confirming.add_argument('--seed', required=True, choices=climb.SEEDS)
    every = commands.add_parser('climb', help='find, then confirm with every seed')
    for command in (finding, every):
        command.add_argument('--start', type=int, default=climb.START)
        command.add_argument('--max', type=int, default=climb.MAX)
    for command in (one, finding, confirming, every):
        command.add_argument('--harness', required=True)
        command.add_argument('--box', required=True, choices=box.KINDS)
        command.add_argument('--out', required=True, type=Path)
        command.add_argument('--set', action='append', type=setting, default=[], metavar='key=value')
        command.add_argument('--state-root', type=Path)
        command.add_argument('--bin-dir', type=Path)
        command.add_argument('--keep', action='store_true', help='keep state, work and plan')
        for name in TIMES:
            command.add_argument(f"--{name.replace('_', '-')}", type=int, help=argparse.SUPPRESS)
    score = commands.add_parser('score', help='print the levels and score under a directory')
    score.add_argument('directory', type=Path)
    for command in (one, finding, confirming, every, score):
        command.add_argument('--memory-gib', type=server_size, dest='size', metavar='N', default=box.DEFAULT_SIZE,
                             help=f'server memory in GiB (default {box.DEFAULT_SIZE.memory_gib})')
    return top


def stop(signum, frame):
    raise KeyboardInterrupt


def main(argv=None):
    args = parser().parse_args(argv)
    signal.signal(signal.SIGTERM, stop)
    try:
        if args.command == 'score':
            print('\n'.join(report.summary(args.directory, args.size)))
            return 0
        times = {name: getattr(args, name) for name in TIMES if getattr(args, name) is not None}
        options = dict(settings=dict(args.set), state_root=args.state_root, bin_dir=args.bin_dir, keep=args.keep,
                       timing=times, size=args.size)
        if args.command == 'run':
            manifest = run.load_manifest(args.harness, options['settings'])
            result = run.run(args.harness, args.levels, args.seed, args.box, args.out,
                             say=lambda level: print(report.level_line(
                                 manifest['name'], args.seed, level, args.size, manifest['embedded']), flush=True),
                             **options)
            print(report.run_line(result, args.size))
            return {'pass': 0, 'fail': 1, 'invalid': 3}[result['outcome']]
        say = lambda line: print(line, flush=True)
        if args.command == 'find':
            report.find(args.harness, args.box, args.out, args.start, args.max, say=say, **options)
            seeds = [climb.FIND_SEED]
        elif args.command == 'confirm':
            report.confirm(args.harness, args.box, args.out, args.seed, say=say, **options)
            seeds = [args.seed]
        else:
            report.climb_all(args.harness, args.box, args.out, args.start, args.max, say=say, **options)
            seeds = [climb.FIND_SEED, *climb.SEEDS]
        done = report.results(args.out, size=args.size)
        print(report.summary(args.out, args.size)[-1])
        return 0 if all(climb.finished(done, seed) for seed in seeds) else 3
    except (run.UsageError, ValueError) as error:
        print(f'bench: {error}', file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        return 130


if __name__ == '__main__':
    sys.exit(main())
