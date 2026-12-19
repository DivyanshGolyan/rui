#!/usr/bin/env python3
"""The functions each unit and Store test runs, read from the tests themselves.

A `zig build test-native test-store -Dtest-reach=DIR` run leaves one `<root>-<pid>.reach` file per test process
(tests/ci/unit_test_runner.py record_reach): the binary's path, then each test's name and the edge counters it took.
`collect` maps those edges to the Zig functions that hold them, the way tests/ci/fixture_reach.py does for fixtures.
`run` records two legs: "sqlite" runs both roots with no live engine, and "mysql" runs the Store root again with
MySQL configured, where each Store test runs on SQLite and then on MySQL, so it also holds code only MySQL runs.
The map it writes is, per leg, the test names and `{"src/x.zig": {"Type.method": [test index, ...]}}`.

`touched` reads the diff against main, finds the edited functions, and runs every test that ran one of them:
on SQLite, and the Store tests among them again on MySQL when a local MySQL answers. A function the map has never
seen (new since the nightly map) runs the tests in its own file and in the files that import it.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

import fixture_reach
import unit_test_metadata
from fixture_reach import LOCATION, OUTSIDE, changed_functions, enclosing, functions, pc_table

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
import live_engines

ROOT = Path(__file__).resolve().parents[2]
LEGS = {"sqlite": ("test-native", "test-store"), "mysql": ("test-store",)}
ROOTS = {"test-native": ("unit-native", "native"), "test-store": ("unit-store", "run")}


def read_recording(data):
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
    if not addresses:
        return {}
    answer = subprocess.run(["addr2line", "-e", str(binary)], input="\n".join(map(hex, addresses)),
                            capture_output=True, text=True, check=True).stdout.splitlines()
    if len(answer) != len(addresses):
        raise ValueError(f"addr2line answered {len(answer)} lines for {len(addresses)} addresses")
    return {address: (match[1], int(match[2])) for address, text in zip(addresses, answer)
            if (match := LOCATION.match(text.strip()))}


class Functions:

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


def invert(recordings, owners):
    names = sorted({name for _, tests in recordings for name, _ in tests})
    index = {name: number for number, name in enumerate(names)}
    reached = {}
    for binary, tests in recordings:
        for name, taken in tests:
            for function in {owners[binary][edge] for edge in taken if edge in owners[binary]}:
                reached.setdefault(function, set()).add(index[name])
    functions_map = {}
    for (path, name), tests in sorted(reached.items()):
        functions_map.setdefault(path, {})[name] = sorted(tests)
    return {"tests": names, "functions": functions_map}


def edge_owners(binary, edges, function_of):
    table = pc_table(binary)
    if edges and max(edges) >= len(table):
        raise ValueError(f"{binary} has {len(table)} edges; a recording names edge {max(edges)}")
    located = locate(binary, sorted({table[edge] for edge in edges}))
    owners = {edge: function_of(*located[table[edge]]) for edge in edges if table[edge] in located}
    return {edge: owner for edge, owner in owners.items() if owner}


def collect(directory, root):
    recordings = [read_recording(path.read_bytes()) for path in sorted(Path(directory).glob("*.reach"))]
    function_of = Functions(root)
    owners = {binary: edge_owners(binary, sorted({edge for path, tests in recordings if path == binary
                                                  for _, taken in tests for edge in taken}), function_of)
              for binary in {binary for binary, _ in recordings}}
    return invert(recordings, owners)


def leg_environment(leg, environ):
    mysql = live_engines.ENGINES["mysql"]
    if leg == "mysql":
        if not all(environ.get(name) for name in mysql[:2]):
            raise SystemExit(f"the mysql leg needs {mysql[0]} and {mysql[1]}")
        required = [engine for engine in environ.get(live_engines.REQUIRE, "").split(",") if engine]
        return dict(environ, **{live_engines.REQUIRE: ",".join(sorted({*required, "mysql"}))})
    engines = [engine for engine in environ.get(live_engines.REQUIRE, "").split(",") if engine and engine != "mysql"]
    kept = {name: value for name, value in environ.items() if name not in mysql and name != live_engines.REQUIRE}
    return dict(kept, **{live_engines.REQUIRE: ",".join(engines)}) if engines else kept


def install(prefix, root, *extra):
    subprocess.run(["zig", "build", "unit-binaries", "--prefix", str(prefix), *extra, "--summary", "line"],
                   cwd=root, check=True)
    return Path(prefix) / "bin"


def root_command(binaries, target, root):
    binary, mode = ROOTS[target]
    return [sys.executable, "-B", str(Path(root) / "tests/ci/store_shards.py"), mode, str(binaries / binary)]


def run_root(binaries, target, environ, root):
    command = root_command(binaries, target, root)
    return subprocess.run(command, cwd=root, env=dict(environ, RUI_TEST_EXACT_INACTIVITY="0")).returncode


def inventory_digest(names):
    return hashlib.sha256(json.dumps(sorted(names)).encode()).hexdigest()


def run(directory, root, legs, environ):
    recorded = Path(directory).resolve() / "reach"
    binaries = install(Path(directory) / "binaries", root, "-j1", f"-Dtest-reach={recorded}")
    maps, failed = {}, []
    for leg in legs:
        shutil.rmtree(recorded, ignore_errors=True)
        recorded.mkdir(parents=True)
        print(f"unit-reach: {leg}", file=sys.stderr, flush=True)
        if any([run_root(binaries, target, leg_environment(leg, environ), root) for target in LEGS[leg]]):
            failed.append(leg)
        maps[leg] = collect(recorded, root)
        inventory = {name for target in LEGS[leg]
                     for name in unit_test_metadata.query(binaries / ROOTS[target][0], environ=leg_environment(leg, environ))}
        maps[leg]["inventory"] = inventory_digest(inventory)
        maps[leg]["unrecorded"] = sorted(inventory - set(maps[leg]["tests"]))
    commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
    return {"commit": commit, "failed": failed, "legs": maps}


TEST_BLOCK = re.compile(r"^((?:\w+\.)*)test (.*)$")
MAP = "unit-reach.json"


ZIG_ESCAPE = re.compile(r"\\(?:x([0-9a-fA-F]{2})|u\{([0-9a-fA-F]+)\}|(.))")
ZIG_SIMPLE = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", "'": "'", '"': '"'}


def zig_string(literal):
    decoded, position = bytearray(), 0
    for match in ZIG_ESCAPE.finditer(literal):
        decoded += literal[position:match.start()].encode()
        byte, code, simple = match.groups()
        decoded += bytes([int(byte, 16)]) if byte else chr(int(code, 16)).encode() if code else ZIG_SIMPLE[simple].encode()
        position = match.end()
    return (decoded + literal[position:].encode()).decode("utf-8", "surrogateescape")


def test_name(path, function):
    containers, name = TEST_BLOCK.match(function).groups()
    return f"{path.removeprefix('src/').removesuffix('.zig').replace('/', '.')}.{containers}test.{zig_string(name)}"


def select(changes, reach, importers):
    legs = {leg: (recorded["tests"], recorded["functions"]) for leg, recorded in reach["legs"].items()}
    unrecorded = {leg: set(recorded.get("unrecorded", ())) for leg, recorded in reach["legs"].items()}
    chosen = {leg: set() for leg in ("sqlite", "mysql")}
    edited, new_tests = set(), set()

    def ran(leg, path, names):
        tests, files = legs[leg]
        held = files.get(path, {})
        return {tests[index] for name in names for index in held.get(name, ())}

    def every(leg, path):
        return set(legs[leg][1].get(path, {}))

    def tests_in(leg, path):
        return {name for name in every(leg, path) if TEST_BLOCK.match(name)}

    def reaching(leg, path, seen):
        if path in seen:
            return set()
        seen.add(path)
        if every(leg, path):
            return ran(leg, path, every(leg, path))
        return {test for owner in sorted(importers.get(path, ())) for test in reaching(leg, owner, seen)}

    for path, (before, after, mapped) in sorted(changes.items()):
        if not path.endswith(".zig"):
            for leg in legs:
                chosen[leg] |= reaching(leg, path, set())
            continue
        if not path.startswith("src/"):
            continue
        names = changed_functions(before, after)
        current = {name for _, _, name in functions(after or "")}
        added = current - {name for _, _, name in functions(before or "")}
        fresh = (added | names) & (current - {name for _, _, name in functions(mapped or "")})
        for test in sorted(name for name in fresh if TEST_BLOCK.match(name)):
            new_tests.add(test_name(path, test))
        fallback = any(not TEST_BLOCK.match(name) for name in fresh)
        for leg in legs:
            chosen[leg] |= reaching(leg, path, set()) if OUTSIDE in names else ran(leg, path, names)
            if fallback:
                for owner in [path, *sorted(importers.get(path, ()))]:
                    chosen[leg] |= ran(leg, owner, tests_in(leg, owner))
        edited |= {(path, name) for name in names - fresh if name != OUTSIDE and not TEST_BLOCK.match(name)}
        for leg in legs:
            chosen[leg] |= unrecorded[leg]
    if "mysql" not in legs:
        chosen["mysql"] |= {name for name in chosen["sqlite"] if name.startswith("store.")}
    chosen["sqlite"] |= new_tests | chosen["mysql"]
    chosen["mysql"] |= {name for name in new_tests if name.startswith("store.")}
    complete = not any(unrecorded.values())
    untested = sorted((path, name) for path, name in edited
                      if complete and not any(ran(leg, path, [name]) for leg in legs))
    return {"sqlite": sorted(chosen["sqlite"]), "mysql": sorted(chosen["mysql"]), "untested": untested}


def importers_of(graph):
    found = {}
    for source, imported in graph.every.items():
        for path in imported:
            found.setdefault(path, set()).add(source)
    return found


def git(*arguments, root=ROOT):
    return subprocess.run(["git", *arguments], cwd=root, capture_output=True, text=True, check=True).stdout


def text_at(commit, path, root):
    shown = subprocess.run(["git", "show", f"{commit}:{path}"], cwd=root, capture_output=True, text=True)
    return shown.stdout if shown.returncode == 0 else None


def working_changes(base, mapped, root=ROOT):
    if subprocess.run(["git", "cat-file", "-e", f"{mapped}^{{commit}}"], cwd=root, capture_output=True).returncode:
        subprocess.run(["git", "fetch", "-q", "origin", mapped], cwd=root, capture_output=True)
    changes = {}
    for path in git("diff", "--no-renames", "--name-only", base, root=root).splitlines():
        if not path.endswith(".zig"):
            changes[path] = (None, None, None)
            continue
        current = Path(root) / path
        changes[path] = (text_at(base, path, root), current.read_text() if current.is_file() else None,
                         text_at(mapped, path, root))
    return changes


def roots(names):
    return [target for target, wanted in (("test-native", any(not name.startswith("store.") for name in names)),
                                          ("test-store", any(name.startswith("store.") for name in names))) if wanted]


def names_file(names):
    encoded = [name.encode("utf-8", "surrogateescape") for name in names]
    return b"".join(struct.pack("<I", len(name)) + name for name in encoded)


def run_named(binaries, names, environ, root):
    with tempfile.NamedTemporaryFile("wb", prefix="rui-touched-", suffix=".names") as listed:
        listed.write(names_file(names))
        listed.flush()
        for target in roots(names):
            if status := run_root(binaries, target, dict(environ, RUI_UNIT_NAMES=listed.name), root):
                return status
    return 0


def touched(base, environ, root=ROOT):
    from prepush import mysql_reachable
    from select_tests import tree_graph
    reach = fixture_reach.load(member=MAP)
    if reach is fixture_reach.UNKNOWN:
        print(f"unit-reach: no {MAP} from main's fixture-reach run (gh could not fetch it); run `zig build test`",
              file=sys.stderr)
        return 1
    chosen = select(working_changes(base, reach["commit"], root), reach, importers_of(tree_graph()))
    for path, name in chosen["untested"]:
        print(f"unit-reach: no unit or Store test runs {path} {name or '(top level)'}", file=sys.stderr)
    print(f"unit-reach: map of {reach['commit'][:12]}; {len(chosen['sqlite'])} tests on SQLite, "
          f"{len(chosen['mysql'])} Store tests on MySQL", flush=True)
    if not chosen["sqlite"]:
        return 0
    with tempfile.TemporaryDirectory(prefix="rui-unit-binaries-") as prefix:
        binaries = install(prefix, root)
        if status := run_named(binaries, chosen["sqlite"], leg_environment("sqlite", environ), root):
            return status
        if not chosen["mysql"]:
            return 0
        if not mysql_reachable(environ):
            print(f"unit-reach: no MySQL answers at {live_engines.MYSQL_SOCKET}, so CI runs the "
                  f"{len(chosen['mysql'])} Store tests that need it", file=sys.stderr)
            return 0
        return run_named(binaries, chosen["mysql"], leg_environment("mysql", environ), root)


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
    change = commands.add_parser("touched", help="run the tests that ran a function this change edits")
    change.add_argument("--base", help="commit to diff the working tree against (default: merge base with origin/main)")
    options = parser.parse_args(argv)
    if options.command == "touched":
        base = options.base or git("merge-base", "HEAD", "origin/main", root=options.root).strip()
        return touched(base, os.environ, options.root)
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
