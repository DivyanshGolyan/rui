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
    one.add_argument('--hold', action='store_true', help='measure each level for 15 minutes')
    finding = commands.add_parser('find', help='find the breaking point with short levels')
    holding = commands.add_parser('hold', help='do the next 15-minute hold')
    every = commands.add_parser('climb', help='find, then hold until the score is known')
    for command in (finding, every):
        search = command.add_mutually_exclusive_group()
        search.add_argument('--start', type=int, help=f'first count (default {climb.START})')
        search.add_argument('--previous', type=int, nargs=2, metavar=('PASS', 'FAIL'),
                            help='search near the previous score and break at this memory size')
    for command in (one, finding, holding, every):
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
    for command in (finding, holding, every, score):
        command.add_argument('--max', type=int, default=climb.MAX)
    for command in (one, finding, holding, every, score):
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
            print('\n'.join(report.summary(args.directory, args.size, args.max)))
            return 0
        times = {name: getattr(args, name) for name in TIMES if getattr(args, name) is not None}
        options = dict(settings=dict(args.set), state_root=args.state_root, bin_dir=args.bin_dir, keep=args.keep,
                       timing=times, size=args.size)
        say = lambda line: print(line, flush=True)
        if args.command == 'run':
            result = report.run_levels(args.harness, args.seed, args.levels, args.box, args.out, say, hold=args.hold,
                                       **options)
            return {'pass': 0, 'fail': 1, 'invalid': 3}[result['outcome']]
        if args.command in ('find', 'climb'):
            start = climb.START if args.start is None else args.start
            options['previous'] = args.previous
        if args.command == 'find':
            report.find(args.harness, args.box, args.out, start, args.max, say=say, **options)
            finished = bool(climb.finished_find(report.results(args.out, size=args.size)))
        elif args.command == 'hold':
            before = len(report.results(args.out, size=args.size))
            score = report.hold(args.harness, args.box, args.out, args.max, say=say, **options)
            ran = report.results(args.out, size=args.size)[before:]
            if not ran:
                say(score['reason'] if score['score'] is None else 'nothing left to hold')
            finished = ran[-1]['outcome'] != 'invalid' if ran else score['score'] is not None
        else:
            score = report.climb_all(args.harness, args.box, args.out, start, args.max, say=say, **options)
            finished = score['score'] is not None
        print(report.summary(args.out, args.size, args.max)[-1])
        return 0 if finished else 3
    except (run.UsageError, ValueError) as error:
        print(f'bench: {error}', file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        return 130


if __name__ == '__main__':
    sys.exit(main())
