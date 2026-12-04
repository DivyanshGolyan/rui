"""Compare the Linux caller partition with the exact inputs from a promotion."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(Path.cwd() / "tests/ci"))
import build_artifact as artifacts
import release_under_test

RUN = "47364221682"
SHA = "a777597ccff3835f2ae51c6ede8ac7bf9dc8e0a1"
FIXTURES = [("15857624610", "compiled-linux-1"), ("15859791585", "compiled-linux-unit-1")]
RELEASE = "15860755890"


def restore_original(destination):
    if artifacts.git("rev-parse", "HEAD") != SHA:
        raise ValueError("Expected the original qualification source")
    started = time.monotonic()
    receipts = []
    with tempfile.TemporaryDirectory(prefix="rui-replay-archive-") as temporary:
        temp = Path(temporary)
        for identifier, name in FIXTURES:
            with artifacts.verified_zip(identifier, name=name) as (archive, _):
                if sorted(archive.namelist()) != ["compiled.json", "compiled.tar.gz"]:
                    raise ValueError("Unexpected fixture archive inventory")
                receipt = json.loads(archive.read("compiled.json"))
                targets = receipt["inputs"]["targets"]
                if "check-full" not in targets or (receipts and targets != receipts[0]["inputs"]["targets"]):
                    raise ValueError("Original producer scope does not cover the caller partition")
                fixture_tar = temp / "compiled.tar.gz"
                with archive.open("compiled.tar.gz") as source, fixture_tar.open("wb") as target:
                    shutil.copyfileobj(source, target)
                artifacts.unpack(fixture_tar, receipt, targets, external_release=True)
                fixture_tar.unlink()
                receipts.append(receipt)
    artifacts.verify(receipts)
    print(f"Original fixture acquisition and verification elapsed={time.monotonic() - started:.3f}s", flush=True)

    with artifacts.verified_zip(RELEASE, name="rui-linux-x86_64") as (archive, _):
        version, = [match[1] for name in archive.namelist()
                    if (match := re.fullmatch(r"rui-(0\.\d+\.\d+)-linux-x86_64\.tar\.gz", name))]
        expected = {f"rui-{version}-linux-x86_64{suffix}.tar.gz" for suffix in ("", "-debug")}
        if set(archive.namelist()) != expected:
            raise ValueError("Unexpected native release archive inventory")
        for name in sorted(expected):
            with archive.open(name) as source, (destination / name).open("xb") as target:
                shutil.copyfileobj(source, target)
    release = release_under_test.extract("linux-x86_64", version, SHA, destination)
    release_under_test.linux_debug_file(release)
    artifacts.install_release_actor(release, artifacts.roots()["binaries"], True)
    return release


def command(argv, *, log=None):
    start = time.monotonic()
    if log is None:
        outcome = subprocess.run(argv, check=False)
    else:
        with log.open("w") as output:
            with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                  errors="replace") as process:
                for line in process.stdout:
                    print(line, end="", flush=True)
                    output.write(line)
            outcome = process
    return outcome.returncode, time.monotonic() - start


def case_results(log):
    return sorted((name, verdict, int(status)) for name, verdict, status in re.findall(
        r"^([\w-]+) (passed|failed): exit=(\d+) elapsed=", log.read_text(), re.MULTILINE))


def acquire_control(package_dir):
    print("Original artifact acquisition", flush=True)
    start = time.monotonic()
    # Reuse the production archive verification on the pinned historical run.
    saved = {key: os.environ[key] for key in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")}
    os.environ.update(GITHUB_RUN_ID=RUN, GITHUB_RUN_ATTEMPT="3")
    try:
        artifacts.clear()
        release = restore_original(package_dir)
    finally:
        os.environ.update(saved)
    print(f"Original artifact acquisition elapsed={time.monotonic() - start:.3f}s", flush=True)
    return release


def configured_caller(selector, binary_dir):
    release = binary_dir / artifacts.RELEASE_EXECUTABLE
    options = [f"-Dci-artifacts={binary_dir}", f"-Drui-under-test={release}", "-Dcheck-part=callers"]
    graph = subprocess.check_output(["zig", "build", "check-full", *options, "--print-configuration-path"], text=True).strip()
    plan = [json.loads(line) for line in subprocess.check_output(["zig", "run", str(selector), "--", graph], text=True).splitlines()]
    if len(plan) != 2:
        raise ValueError("Expected formatting and the caller harness")
    expected_paths = set()
    for argv in plan:
        for argument in argv:
            path = Path(argument.split("=", 1)[-1])
            if path.parent == binary_dir:
                expected_paths.add(path.name)
    if release.name not in expected_paths or len(expected_paths) != 11:
        raise ValueError(f"Unexpected caller input inventory: {sorted(expected_paths)}")
    return options, plan, expected_paths


def pack_caller(selector, destination):
    start = time.monotonic()
    binaries = artifacts.roots()["binaries"]
    _, plan, names = configured_caller(selector, binaries)
    names.remove(artifacts.RELEASE_EXECUTABLE)
    destination.mkdir()
    payload = destination / "caller-fixtures.tar.gz"
    with tarfile.open(payload, "w:gz", compresslevel=1) as tar:
        for name in sorted(names):
            tar.add(binaries / name, arcname=name, recursive=False)
    receipt = {"source": SHA, "configuration": plan, "archive": artifacts.digest(payload),
               "compiler": artifacts.digest(shutil.which("zig")),
               "files": {name: [artifacts.digest(binaries / name), (binaries / name).stat().st_mode & 0o777]
                         for name in names}}
    (destination / "caller-receipt.json").write_text(json.dumps(receipt, sort_keys=True))
    print(f"Prepared {payload.stat().st_size} slim fixture bytes in {time.monotonic() - start:.3f}s", flush=True)


def fetch_caller(identifier, binaries, expected):
    required = {"caller-receipt.json", "caller-fixtures.tar.gz"}
    with artifacts.verified_zip(identifier, name="caller-runtime") as (archive, temporary):
        if set(archive.namelist()) != required:
            raise ValueError("Unexpected caller artifact inventory")
        receipt = json.loads(archive.read("caller-receipt.json"))
        if (receipt["source"] != artifacts.git("rev-parse", "HEAD") or
                receipt["compiler"] != artifacts.digest(shutil.which("zig")) or set(receipt["files"]) != expected):
            raise ValueError("Caller artifact identity differs")
        payload = temporary / "caller-fixtures.tar.gz"
        with archive.open("caller-fixtures.tar.gz") as source, payload.open("wb") as output:
            shutil.copyfileobj(source, output)
        if artifacts.digest(payload) != receipt["archive"]:
            raise ValueError("Caller payload hash differs")
        with tarfile.open(payload, "r:gz") as tar:
            members = tar.getmembers()
            if len(members) != len(expected) or {entry.name for entry in members if entry.isfile()} != expected:
                raise ValueError("Caller payload paths differ")
            for entry in members:
                path = binaries / entry.name
                with tar.extractfile(entry) as source, path.open("xb") as output:
                    shutil.copyfileobj(source, output)
                digest, permissions = receipt["files"][entry.name]
                if artifacts.digest(path) != digest or entry.mode & 0o777 != permissions:
                    raise ValueError(f"Caller fixture verification failed for {entry.name}")
                path.chmod(permissions)
    return receipt["configuration"]


def main():
    selector = Path(sys.argv[1]).resolve()
    mode = sys.argv[2] if len(sys.argv) > 2 else "local-pair"
    scratch = Path(os.environ["RUNNER_TEMP"]) / "caller-replay"
    scratch.mkdir()
    package_dir = scratch / "release"
    package_dir.mkdir()
    release_actor = acquire_control(package_dir)
    if mode == "pack":
        pack_caller(selector, scratch / "runtime")
        return

    paths = artifacts.roots()
    binary_dir = paths["binaries"]
    release = binary_dir / artifacts.RELEASE_EXECUTABLE
    prepare_status, configure_time = command(["zig", "build", "--fetch=all"])
    if prepare_status:
        raise SystemExit(prepare_status)
    options, plan, expected_paths = configured_caller(selector, binary_dir)
    debug = release.with_name(release_under_test.LINUX_DEBUG_FILE)
    if debug.is_file():
        expected_paths.add(debug.name)

    original_log = scratch / "original.log"
    original, original_time = command(["zig", "build", "check-full", *options, "--summary", "all"], log=original_log)
    old_binaries = scratch / "original-binaries"
    old_packages = scratch / "original-packages"
    binary_dir.rename(old_binaries)
    paths["packages"].rename(old_packages)
    binary_dir.mkdir()
    try:
        if mode == "transfer-pair":
            start = time.monotonic()
            received_plan = fetch_caller(os.environ["CALLER_ARTIFACT_ID"], binary_dir,
                                         expected_paths - {release.name, debug.name})
            if received_plan != plan:
                raise ValueError("Producer and consumer disagree about caller commands")
            artifacts.install_release_actor(release_actor, binary_dir, True)
            print(f"Slim artifact acquisition elapsed={time.monotonic() - start:.3f}s", flush=True)
        else:
            for name in expected_paths:
                os.link(old_binaries / name, binary_dir / name)
        direct_log = scratch / "direct.log"
        format_status, format_time = command(plan[0])
        if format_status:
            raise SystemExit(format_status)
        direct, direct_time = command(plan[1], log=direct_log)
        cases = case_results(original_log)
        same_cases = bool(cases) and cases == case_results(direct_log)
        print(json.dumps({"setup_config_seconds": configure_time, "original_seconds": original_time,
                          "direct_seconds": direct_time + format_time, "original_exit": original,
                          "direct_exit": direct, "same_case_results": same_cases, "cases": cases}), flush=True)
        if original or direct or not same_cases:
            raise SystemExit(1)
    finally:
        shutil.rmtree(binary_dir)
        old_binaries.rename(binary_dir)
        old_packages.rename(paths["packages"])


if __name__ == "__main__":
    main()
