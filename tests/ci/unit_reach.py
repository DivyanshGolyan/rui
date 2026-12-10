#!/usr/bin/env python3
"""The functions each unit and Store test runs, read from the tests themselves.

A `zig build test-native test-store -Dtest-reach=DIR` run leaves one `<root>-<pid>.reach` file per test process
(tests/ci/unit_test_runner.py record_reach): the binary's path, then each test's name and the edge counters it took.
`collect` maps those edges to the Zig functions that hold them, the way tests/ci/fixture_reach.py does for fixtures.
`run` records two legs: "sqlite" runs both roots with no live engine, and "mysql" runs the Store root again with
MySQL configured, where each Store test runs on SQLite and then on MySQL, so it also holds code only MySQL runs.
The map it writes is, per leg, the test names and `{"src/x.zig": {"Type.method": [test index, ...]}}`.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

from fixture_reach import LOCATION, enclosing, functions, pc_table

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
import live_engines

ROOT = Path(__file__).resolve().parents[2]
LEGS = {"sqlite": ("test-native", "test-store"), "mysql": ("test-store",)}


def read_recording(data):
    """(binary path, [(test name, [edge index])]) from one `.reach` file's bytes."""
    position = 0

    def take(size):
        nonlocal position
        if position + size > len(data):
            raise ValueError("truncated test reach record")
        position += size
        return data[position - size:position]

    def number():
        return struct.unpack("<I", take(4))[0]

    binary = take(number()).decode()
    tests = []
    while position < len(data):
        name = take(number()).decode()
        count = number()
        tests.append((name, list(struct.unpack(f"<{count}I", take(4 * count)))))
    return binary, tests


def locate(binary, addresses):
    """{address: (absolute source path, line)} read with addr2line, one answer per address."""
    if not addresses:
        return {}
    answer = subprocess.run(["addr2line", "-e", str(binary)], input="\n".join(map(hex, addresses)),
                            capture_output=True, text=True, check=True).stdout.splitlines()
    if len(answer) != len(addresses):
        raise ValueError(f"addr2line answered {len(answer)} lines for {len(addresses)} addresses")
    return {address: (match[1], int(match[2])) for address, text in zip(addresses, answer)
            if (match := LOCATION.match(text.strip()))}


class Functions:
    """(repository path, function name) of a source line under root/src, or None outside src/*.zig."""

    def __init__(self, root):
        self.root, self.spans, self.known = Path(root).resolve(), {}, {}

    def __call__(self, path, line):
        if (path, line) not in self.known:
            self.known[path, line] = self.find(path, line)
        return self.known[path, line]

    def find(self, path, line):
        try:
            relative = Path(path).resolve().relative_to(self.root).as_posix()
        except ValueError:
            return None
        if not relative.startswith("src/") or not relative.endswith(".zig") or not (self.root / relative).is_file():
            return None
        if relative not in self.spans:
            self.spans[relative] = functions((self.root / relative).read_text())
        return relative, enclosing(self.spans[relative], line) or ""


def collect(directory, root):
    """One leg's map from its recordings: the tests, and for each function the indexes of the tests that ran it."""
    recordings = [read_recording(path.read_bytes()) for path in sorted(Path(directory).glob("*.reach"))]
    names = sorted({name for _, tests in recordings for name, _ in tests})
    index = {name: number for number, name in enumerate(names)}
    function_of = Functions(root)
    reached = {}
    for binary in sorted({binary for binary, _ in recordings}):
        tests = [test for path, recorded in recordings if path == binary for test in recorded]
        table = pc_table(binary)
        edges = sorted({edge for _, taken in tests for edge in taken})
        if edges and edges[-1] >= len(table):
            raise ValueError(f"{binary} has {len(table)} edges; a recording names edge {edges[-1]}")
        located = locate(binary, sorted({table[edge] for edge in edges}))
        owner = {edge: function_of(*located[table[edge]]) for edge in edges if table[edge] in located}
        for name, taken in tests:
            for function in {owner[edge] for edge in taken if owner.get(edge)}:
                reached.setdefault(function, set()).add(index[name])
    functions_map = {}
    for (path, name), tests in sorted(reached.items()):
        functions_map.setdefault(path, {})[name] = sorted(tests)
    return {"tests": names, "functions": functions_map}


def leg_environment(leg, environ):
    """The environment a leg's tests see: SQLite only for "sqlite", MySQL required for "mysql"."""
    mysql = live_engines.ENGINES["mysql"]
    if leg == "mysql":
        if not all(environ.get(name) for name in mysql[:2]):
            raise SystemExit(f"the mysql leg needs {mysql[0]} and {mysql[1]}")
        required = [engine for engine in environ.get(live_engines.REQUIRE, "").split(",") if engine]
        return dict(environ, **{live_engines.REQUIRE: ",".join(sorted({*required, "mysql"}))})
    engines = [engine for engine in environ.get(live_engines.REQUIRE, "").split(",") if engine and engine != "mysql"]
    kept = {name: value for name, value in environ.items() if name not in mysql and name != live_engines.REQUIRE}
    return dict(kept, **{live_engines.REQUIRE: ",".join(engines)}) if engines else kept


def run(directory, root, legs, environ):
    """Runs each leg on the reach build and collects it. A failing test still ran what it ran, so the leg's map
    stands; the leg is listed as failed beside it."""
    recorded = Path(directory) / "reach"
    maps, failed = {}, []
    for leg in legs:
        shutil.rmtree(recorded, ignore_errors=True)
        recorded.mkdir(parents=True)
        print(f"unit-reach: {leg}", file=sys.stderr, flush=True)
        command = ["zig", "build", *LEGS[leg], f"-Dtest-reach={recorded.resolve()}", "--summary", "line"]
        if subprocess.run(command, cwd=root, env=leg_environment(leg, environ)).returncode != 0:
            failed.append(leg)
        maps[leg] = collect(recorded, root)
    commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
    return {"commit": commit, "failed": failed, "legs": maps}


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(ROOT))
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("collect", help="one leg's map from a directory of recordings")
    one.add_argument("directory")
    every = commands.add_parser("run", help="run the unit roots on the reach build and write the map")
    every.add_argument("--directory", required=True, help="scratch directory for recordings")
    every.add_argument("--out", required=True)
    every.add_argument("legs", nargs="*", help=f"legs to record, of {', '.join(LEGS)} (default: every leg)")
    options = parser.parse_args(argv)
    if options.command == "run" and set(options.legs) - set(LEGS):
        parser.error(f"unknown legs: {' '.join(sorted(set(options.legs) - set(LEGS)))}")
    if options.command == "collect":
        sys.stdout.write(json.dumps(collect(options.directory, options.root), sort_keys=True) + "\n")
        return 0
    result = run(options.directory, options.root, options.legs or list(LEGS), os.environ)
    Path(options.out).write_text(json.dumps(result, sort_keys=True, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
