#!/usr/bin/env python3
"""The functions each fixture runs, read from the fixtures themselves.

A `zig build <fixture> -Dfixture-reach=DIR` run leaves one `<binary>-<pid>.pcs` file per rui process: one
counter byte per instrumented edge, nonzero for each edge it took (src/fixture_reach.zig). `collect` maps those addresses to source
lines with addr2line and the lines to the Zig functions that hold them, giving the fixture's reach:
`{"src/x.zig": ["Type.method", ...]}`, where "" stands for code outside every function. Names, not lines,
so a reach recorded on one commit still applies after unrelated edits move a function. `run` does this for
every fixture PR selection knows and writes the reach map the fixture-reach workflow publishes.
"""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]

DECLARATION = re.compile(r"^( *)(?:pub )?(?:(?:inline|noinline|export|extern) )?fn (\w+)\(")
CONTAINER = re.compile(r"^( *)(?:pub )?const (\w+) = (?:extern |packed )?(?:struct|union|enum|opaque)\b.*\{$")
TEST = re.compile(r'^( *)test (?:"((?:\\.|[^"\\])*)"|(\w+)) \{$')
LOCATION = re.compile(r"^(.*):(\d+)(?: \(discriminator \d+\))?$")


def functions(source):
    """Each function's (first line, last line, qualified name), lines counted from 1. Relies on zig fmt:
    a declaration at indent k ends at the next line at indent k that starts with `}`, and a signature split over
    lines ends at the line at indent k that starts with `)`."""
    spans, open_, pending = [], [], None
    for number, line in enumerate(source.splitlines(), 1):
        indent = len(line) - len(line.lstrip(" "))
        if pending:
            if indent == pending[0] and line.lstrip().startswith(")"):
                if line.rstrip().endswith("{"):
                    open_.append((*pending, "fn"))
                pending = None
            continue
        while open_ and indent <= open_[-1][0] and line.strip() and line.lstrip().startswith("}"):
            depth, start, name, kind = open_.pop()
            if indent == depth:
                if kind == "fn":
                    spans.append((start, number, name))
                break
        if open_ and open_[-1][3] == "fn":
            continue
        prefix = ".".join(name for _, _, name, kind in open_ if kind == "container")
        qualify = (lambda name: f"{prefix}.{name}" if prefix else name)
        if match := DECLARATION.match(line):
            if line.rstrip().endswith("{"):
                open_.append((len(match[1]), number, qualify(match[2]), "fn"))
            elif line.rstrip().endswith("}"):
                spans.append((number, number, qualify(match[2])))
            elif line.rstrip().endswith("("):
                pending = (len(match[1]), number, qualify(match[2]))
        elif match := TEST.match(line):
            open_.append((len(match[1]), number, qualify("test " + (match[2] or match[3])), "fn"))
        elif match := CONTAINER.match(line):
            open_.append((len(match[1]), number, match[2], "container"))
    return sorted(spans)


def enclosing(spans, line):
    """The innermost function holding `line`, or None for a line outside every function."""
    held = [span for span in spans if span[0] <= line <= span[1]]
    return max(held, key=lambda span: span[0])[2] if held else None


def pc_table(binary):
    """The binary's `__sancov_pcs1` section: the address of each edge counter, in counter order."""
    sections = subprocess.run(["readelf", "-S", "-W", str(binary)], capture_output=True, text=True, check=True).stdout
    match = re.search(r"\s__sancov_pcs1\s+PROGBITS\s+[0-9a-f]+\s+([0-9a-f]+)\s+([0-9a-f]+)", sections)
    if match is None:
        raise SystemExit(f"{binary} has no edge pc table; build it with -Dfixture-reach")
    with open(binary, "rb") as file:
        file.seek(int(match[1], 16))
        data = file.read(int(match[2], 16))
    return [int.from_bytes(data[offset:offset + 8], "little") for offset in range(0, len(data), 8)]


def addresses(paths, table):
    """The addresses of the edges any recording took; a recording holds one counter byte per edge."""
    taken = set()
    for path in paths:
        counters = Path(path).read_bytes()
        if len(counters) != len(table):
            raise SystemExit(f"{path} holds {len(counters)} counters; its binary has {len(table)} edges")
        taken.update(index for index, counter in enumerate(counters) if counter)
    return sorted(table[index] for index in taken)


def recordings(directory):
    """{binary name: [.pcs paths]}; src/fixture_reach.zig names each file `<binary>-<pid>.pcs`."""
    found = {}
    for path in sorted(Path(directory).glob("*.pcs")):
        found.setdefault(path.stem.rsplit("-", 1)[0], []).append(path)
    return found


def lines(binary, pcs):
    """{absolute source path: {line}} for the addresses, read with addr2line."""
    if not pcs:
        return {}
    result = subprocess.run(["addr2line", "-e", str(binary)], input="\n".join(map(hex, pcs)),
                            capture_output=True, text=True, check=True)
    found = {}
    for text in result.stdout.splitlines():
        if match := LOCATION.match(text.strip()):
            found.setdefault(match[1], set()).add(int(match[2]))
    return found


def reach(root, located):
    """{repository path: [function names]} for the lines under root/src."""
    root = Path(root).resolve()
    reached, cache = {}, {}
    for path, numbers in located.items():
        try:
            relative = Path(path).resolve().relative_to(root).as_posix()
        except ValueError:
            continue
        if not relative.startswith("src/") or not relative.endswith(".zig") or not (root / relative).is_file():
            continue
        spans = cache.setdefault(relative, functions((root / relative).read_text()))
        names = {enclosing(spans, number) or "" for number in numbers}
        reached[relative] = sorted(names)
    return dict(sorted(reached.items()))


def collect(directory, binaries, root):
    """The reach of one fixture run: every recording read against the binary that wrote it."""
    located = {}
    for name, paths in recordings(directory).items():
        binary = Path(binaries) / name
        for path, numbers in lines(binary, addresses(paths, pc_table(binary))).items():
            located.setdefault(path, set()).update(numbers)
    return reach(root, located)


def run(targets, directory, root):
    """Builds the reach binaries, then runs each fixture alone and collects what it ran. A failing fixture
    still ran what it ran, so its reach counts; the failure is listed beside it."""
    directory, recorded = Path(directory), Path(directory) / "pcs"
    zig = ["zig", "build", f"-Dfixture-reach={recorded}"]
    subprocess.run([*zig, "fixture-reach-binaries", "--prefix", str(directory / "bin")], cwd=root, check=True)
    fixtures, failed = {}, []
    for target in targets:
        shutil.rmtree(recorded, ignore_errors=True)
        recorded.mkdir(mode=0o1777, parents=True)
        recorded.chmod(0o1777)
        print(f"fixture-reach: {target}", file=sys.stderr, flush=True)
        if subprocess.run([*zig, target], cwd=root).returncode != 0:
            failed.append(target)
        fixtures[target] = collect(recorded, directory / "bin" / "bin", root)
    commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
    return {"commit": commit, "failed": failed, "fixtures": fixtures}


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(ROOT))
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("collect", help="the reach of one fixture run's recordings")
    one.add_argument("--binaries", required=True, help="the directory holding the reach builds that wrote them")
    one.add_argument("directory")
    every = commands.add_parser("run", help="run fixtures on the reach build and write the reach map")
    every.add_argument("--directory", required=True, help="absolute scratch directory for binaries and recordings")
    every.add_argument("--out", required=True)
    every.add_argument("targets", nargs="*", help="fixtures to run (default: every fixture PR selection knows)")
    options = parser.parse_args(argv)
    if options.command == "collect":
        result = collect(options.directory, options.binaries, options.root)
    else:
        from select_tests import FIXTURES
        result = run(options.targets or sorted(FIXTURES), options.directory, options.root)
    text = json.dumps(result, indent=1, sort_keys=True) + "\n"
    if options.command == "run":
        Path(options.out).write_text(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
