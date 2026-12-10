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
import difflib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import zipfile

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


OUTSIDE = ""


def changed_functions(before, after):
    """The names of the functions a change edits; OUTSIDE when it edits code outside every function. A
    function only added changes nothing until a caller changes, so it is left out."""
    old, new = (before or "").splitlines(), (after or "").splitlines()
    old_spans, new_spans = functions(before or ""), functions(after or "")
    old_names = {name for _, _, name in old_spans}
    changed = set()

    def code(line):
        return line.strip() and not line.strip().startswith("//")

    matcher = difflib.SequenceMatcher(None, old, new, autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            continue
        for number in range(i1, i2):
            if code(old[number]):
                changed.add(enclosing(old_spans, number + 1) or OUTSIDE)
        for number in range(j1, j2):
            if code(new[number]):
                name = enclosing(new_spans, number + 1)
                if name is None:
                    changed.add(OUTSIDE)
                elif name in old_names:
                    changed.add(name)
    return changed


def needs(paths, contents, reach):
    """One set per edited function some fixture ran: the fixtures that ran it, from `reach`'s map, for changed
    src/*.zig files whose before and after text `contents` holds. A change outside every function needs one
    fixture that ran anything in the file."""
    found = []
    for path in paths:
        if not (path.startswith("src/") and path.endswith(".zig")) or path not in contents:
            continue
        changed = changed_functions(*contents[path])
        ran = {fixture: set(files.get(path, ())) for fixture, files in reach["fixtures"].items()}
        for name in sorted(changed):
            runners = frozenset(fixture for fixture, names in ran.items() if names and (name == OUTSIDE or name in names))
            if runners:
                found.append(runners)
    return found


def cover(needs, chosen, reach):
    """The fewest more fixtures that, with `chosen`, run every needed function: Promote runs the rest, so a PR
    proves only that its edited code runs. Ties go to the fixture that runs least, the most specific one."""
    size = {fixture: sum(map(len, files.values())) for fixture, files in (reach["fixtures"] or {}).items()}
    open_needs, picked = [need for need in needs if need and not need & set(chosen)], set()
    while open_needs:
        best = max(sorted(set().union(*open_needs)), key=lambda fixture: (sum(fixture in need for need in open_needs), -size.get(fixture, 0)))
        picked.add(best)
        open_needs = [need for need in open_needs if best not in need]
    return picked


def fetch(repository, out, member="fixture-reach.json"):
    """Downloads `member` of main's newest fixture-reach artifact; False when there is none to read."""
    found = json.loads(subprocess.run(
        ["gh", "api", f"repos/{repository}/actions/workflows/fixture-reach.yml/runs?branch=main&status=success&per_page=1"],
        capture_output=True, text=True, check=True).stdout)["workflow_runs"]
    if not found:
        return False
    artifacts = json.loads(subprocess.run(
        ["gh", "api", f"repos/{repository}/actions/runs/{found[0]['id']}/artifacts"],
        capture_output=True, text=True, check=True).stdout)["artifacts"]
    named = [artifact for artifact in artifacts if artifact["name"] == "fixture-reach" and not artifact["expired"]]
    if not named:
        return False
    archive = subprocess.run(["gh", "api", f"repos/{repository}/actions/artifacts/{named[0]['id']}/zip"],
                             capture_output=True, check=True).stdout
    with zipfile.ZipFile(io.BytesIO(archive)) as unpacked:
        if member not in unpacked.namelist():
            return False
        Path(out).write_bytes(unpacked.read(member))
    return True


UNKNOWN = {"fixtures": None}
CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "rui"
CACHE_SECONDS = 24 * 3600


def load(path=None, repository="DivyanshGolyan/rui", member="fixture-reach.json"):
    """Main's reach map, for every reader of which fixture runs a source: the file at `path` (CI fetched it),
    else a copy fetched at most a day ago into the user's cache. UNKNOWN when there is none: readers then
    treat every fixture as running every source. `member` names the unit test map instead (tests/ci/unit_reach.py)."""
    if path is not None:
        return json.loads(Path(path).read_text()) if Path(path).is_file() else UNKNOWN
    cached = CACHE / member
    if not cached.is_file() or time.time() - cached.stat().st_mtime > CACHE_SECONDS:
        try:
            CACHE.mkdir(parents=True, exist_ok=True)
            if not fetch(repository, cached, member):
                return UNKNOWN
        except (OSError, subprocess.CalledProcessError, KeyError, ValueError, zipfile.BadZipFile):
            return UNKNOWN
    return json.loads(cached.read_text())


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(ROOT))
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("collect", help="the reach of one fixture run's recordings")
    one.add_argument("--binaries", required=True, help="the directory holding the reach builds that wrote them")
    one.add_argument("directory")
    latest = commands.add_parser("fetch", help="download main's newest reach map; exits 0 without one")
    latest.add_argument("--repository", required=True)
    latest.add_argument("--out", required=True)
    every = commands.add_parser("run", help="run fixtures on the reach build and write the reach map")
    every.add_argument("--directory", required=True, help="absolute scratch directory for binaries and recordings")
    every.add_argument("--out", required=True)
    every.add_argument("targets", nargs="*", help="fixtures to run (default: every fixture PR selection knows)")
    options = parser.parse_args(argv)
    if options.command == "fetch":
        if not fetch(options.repository, options.out):
            print("fixture-reach: main has no reach map yet; selection runs every fixture for a Zig source edit", file=sys.stderr)
        return 0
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
