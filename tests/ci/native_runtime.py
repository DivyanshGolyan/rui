#!/usr/bin/env python3
"""Publish and execute the two Linux check-full process graphs from one fixture bundle."""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile

import build_artifact as compiled
from select_tests import execution_batches

TARGETS = ["check-full"]
PARTS = ("callers", "processes")
PLAN = "native-runtime.json"
ARCHIVE = "native-runtime.tar.gz"
FIXTURES = "@RUI_CI_FIXTURES@/"
ZIG = "@RUI_CI_ZIG@"


def identity():
    return dict(inputs=compiled.identity(TARGETS, "runtime", external_release=True),
                source=compiled.git("rev-parse", "HEAD"), run_id=int(os.environ["GITHUB_RUN_ID"]))


def fixture_name(value):
    return re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", value) is not None


def plan_files(plan, part):
    runs, tests = {"callers": (2, 0), "processes": (4, 1)}[part]
    if len(plan) != runs or sum(step["test_protocol"] for step in plan) != tests:
        raise ValueError(f"Unexpected {part} graph shape")
    visited = set()
    names = set()
    for step in plan:
        if step["id"] in visited or set(step["dependencies"]) - visited:
            raise ValueError(f"Invalid {part} dependencies")
        visited.add(step["id"])
        for arg in step["argv"]:
            if FIXTURES in arg:
                name = arg.split(FIXTURES, 1)[1]
                if not fixture_name(name):
                    raise ValueError(f"Invalid fixture name {name!r}")
                names.add(name)
    if compiled.RELEASE_EXECUTABLE not in names:
        raise ValueError(f"Missing release actor in {part}")
    names.remove(compiled.RELEASE_EXECUTABLE)
    return names


def export_plans(binaries):
    zig = shutil.which("zig")
    with tempfile.TemporaryDirectory(prefix="rui-runtime-plan-") as directory:
        placeholder = Path(directory)
        shutil.copyfile(binaries / "ci-runtime-cpu.json", placeholder / "ci-cpu.json")
        reader = placeholder / "read-plan"
        subprocess.run([zig, "build-exe", "tests/ci/native_runtime_plan.zig", "-ODebug", "-fno-llvm", "-fstrip",
                        f"-femit-bin={reader}"], check=True)
        plans = {}
        for part in PARTS:
            [batch] = execution_batches(TARGETS, part)
            graph = subprocess.check_output([zig, "build", *batch, f"-Dci-artifacts={placeholder}",
                                             f"-Drui-under-test={placeholder / compiled.RELEASE_EXECUTABLE}",
                                             "--print-configuration-path"], text=True).strip()
            raw = subprocess.check_output([str(reader), graph], text=True)
            plan = [json.loads(line) for line in raw.splitlines()]
            for step in plan:
                step["argv"] = [arg.replace(f"{placeholder}/", FIXTURES).replace(zig, ZIG) for arg in step["argv"]]
            plans[part] = plan
        return plans


def pack(binaries, destination):
    start = time.monotonic()
    pack_bundle(binaries, destination, export_plans(binaries), identity())
    print(f"Packed shared native fixtures: {(destination / ARCHIVE).stat().st_size} bytes; "
          f"{time.monotonic() - start:.3f}s", flush=True)


def pack_bundle(binaries, destination, plans, binding):
    fixtures = set().union(*(plan_files(plans[part], part) for part in PARTS))
    with tempfile.TemporaryDirectory(prefix="rui-runtime-bundle-", dir=destination.parent) as temporary:
        staged = Path(temporary)
        archive = staged / ARCHIVE
        entries = {}
        with tarfile.open(archive, "w:gz", compresslevel=1) as payload:
            for name in sorted(fixtures):
                path = binaries / name
                if path.is_symlink() or not path.is_file():
                    raise ValueError(f"Unexpected compiled fixture {name}")
                entries[name] = [compiled.digest(path), path.stat().st_mode & 0o777]
                payload.add(path, arcname=name, recursive=False)
        (staged / PLAN).write_text(json.dumps(dict(identity=binding, archive=compiled.digest(archive),
                                                   plans=plans, files=entries), sort_keys=True))
        staged.rename(destination)


def unpack(zipped, scratch, binaries, binding):
    if sorted(zipped.namelist()) != sorted((PLAN, ARCHIVE)) or zipped.getinfo(PLAN).file_size > 1024 * 1024:
        raise ValueError("Unexpected native runtime artifact inventory")
    receipt = json.loads(zipped.read(PLAN))
    if receipt["identity"] != binding or set(receipt["plans"]) != set(PARTS):
        raise ValueError("Native runtime artifact identity differs")
    names = set().union(*(plan_files(receipt["plans"][part], part) for part in PARTS))
    if names != set(receipt["files"]):
        raise ValueError("Native runtime artifact omits or adds fixtures")
    archive = scratch / ARCHIVE
    with zipped.open(ARCHIVE) as source, archive.open("xb") as out:
        shutil.copyfileobj(source, out)
    if compiled.digest(archive) != receipt["archive"]:
        raise ValueError("Native runtime archive hash differs")
    with tarfile.open(archive, "r|gz") as payload:
        remaining = names.copy()
        for entry in payload:
            if entry.name not in remaining or not entry.isfile():
                raise ValueError("Unsafe or duplicate native runtime artifact file")
            path = binaries / entry.name
            mode = entry.mode & 0o777
            with payload.extractfile(entry) as source, path.open("xb") as out:
                shutil.copyfileobj(source, out)
            if [compiled.digest(path), mode] != receipt["files"][entry.name]:
                raise ValueError(f"Native fixture identity differs for {entry.name}")
            path.chmod(mode)
            remaining.remove(entry.name)
        if remaining:
            raise ValueError("Missing native runtime artifact files")
    (binaries / PLAN).write_text(json.dumps(receipt["plans"], sort_keys=True))


def restore(artifact_id, release_id, version, destination=None):
    start = time.monotonic()
    binaries = destination or compiled.roots()["binaries"]
    binaries.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="rui-runtime-restore-", dir=binaries.parent) as temporary:
        staged = Path(temporary)
        output = staged / "bin"
        output.mkdir()
        with compiled.verified_zip(artifact_id) as (zipped, _):
            unpack(zipped, staged, output, identity())
        release = compiled.fetch_native_release(release_id, "linux-x86_64", version, staged)
        compiled.install_release_actor(release, output, True)
        compiled.remove(binaries)
        output.rename(binaries)
    print(f"Verified runtime fixtures and native release in {time.monotonic() - start:.3f}s", flush=True)


def run(plan_file, part):
    plan = json.loads(plan_file.read_text())[part]
    plan_files(plan, part)
    binaries = plan_file.parent.resolve()
    zig = shutil.which("zig")
    statuses = {}
    failed = 0
    skipped = 0
    for step in plan:
        if any(statuses[dependency] for dependency in step["dependencies"]):
            print("Native runtime skipped a command whose prerequisite failed.", flush=True)
            statuses[step["id"]] = 1
            skipped += 1
            continue
        argv = [arg.replace(FIXTURES, f"{binaries}/").replace(ZIG, zig) for arg in step["argv"]]
        if step["test_protocol"]:
            # Only a worker executing Zig tests needs the fixture libraries.
            import store_shards

            result = store_shards.execute(argv[0], argv[1:], os.environ.copy(), 2100,
                                          Path(argv[0]).name, test_timeout=300)
            store_shards.report(result)
            status = result.status
        else:
            status = subprocess.run(argv, check=False).returncode
        if status:
            failed += 1
            # Match the build runner's command and leaf-failure records consumed by
            # quarantine.listed and report_issue.failure_causes.
            how = f"exited with code {status}" if status > 0 else f"terminated with signal {signal.Signals(-status).name}"
            print(f"error: process {how}\nfailed command: {shlex.join(argv)}", file=sys.stderr, flush=True)
        statuses[step["id"]] = status
    if failed:
        print(f"Build Summary: {len(plan) - failed - skipped}/{len(plan)} steps succeeded ({failed} failed)",
              file=sys.stderr, flush=True)
    return next((status if status > 0 else 128 - status for status in statuses.values() if status), 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    operations = parser.add_subparsers(dest="operation", required=True)
    pack_command = operations.add_parser("pack")
    pack_command.add_argument("binaries", type=Path)
    pack_command.add_argument("destination", type=Path)
    restore_command = operations.add_parser("restore")
    restore_command.add_argument("artifact_id")
    restore_command.add_argument("release_id")
    restore_command.add_argument("version")
    restore_command.add_argument("--destination", type=Path)
    run_command = operations.add_parser("run")
    run_command.add_argument("plan", type=Path)
    run_command.add_argument("part", choices=PARTS)
    args = parser.parse_args()
    try:
        if args.operation == "pack":
            pack(args.binaries, args.destination)
        elif args.operation == "restore":
            restore(args.artifact_id, args.release_id, args.version, args.destination)
        else:
            raise SystemExit(run(args.plan, args.part))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError,
            zipfile.BadZipFile, tarfile.TarError) as error:
        print(f"Native runtime {args.operation}: {error}", file=sys.stderr)
        raise SystemExit(1) from error


if __name__ == "__main__":
    main()
