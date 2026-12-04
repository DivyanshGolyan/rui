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
import store_shards

RUN = "47364221682"
SHA = "a777597ccff3835f2ae51c6ede8ac7bf9dc8e0a1"
FIXTURES = [("15857624610", "compiled-linux-1"), ("15859791585", "compiled-linux-unit-1")]
RELEASE = "15860755890"


def restore_original(destination):
    if artifacts.git("rev-parse", "HEAD") != SHA:
        raise ValueError("Expected the original qualification source")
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
    release = release_original(destination)
    artifacts.install_release_actor(release, artifacts.roots()["binaries"], True)


def release_original(destination):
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


def original_artifact(operation, package_dir):
    print("Original artifact acquisition", flush=True)
    start = time.monotonic()
    # Reuse the production archive verification on the pinned historical run.
    saved = {key: os.environ[key] for key in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")}
    os.environ.update(GITHUB_RUN_ID=RUN, GITHUB_RUN_ATTEMPT="3")
    try:
        result = operation(package_dir)
    finally:
        os.environ.update(saved)
    print(f"Original artifact acquisition elapsed={time.monotonic() - start:.3f}s", flush=True)
    return result


def configured_plan(selector, binary_dir, part):
    release = binary_dir / artifacts.RELEASE_EXECUTABLE
    options = [f"-Dci-artifacts={binary_dir}", f"-Drui-under-test={release}", f"-Dcheck-part={part}"]
    if part == "execution":
        options.append("-Dfull-execution=processes")
    graph = subprocess.check_output(["zig", "build", "check-full", *options, "--print-configuration-path"], text=True).strip()
    plan = [json.loads(line) for line in subprocess.check_output(["zig", "run", str(selector), "--", graph], text=True).splitlines()]
    steps, units, inputs = {"callers": (2, 0, 11), "execution": (4, 1, 13)}[part]
    if len(plan) != steps or sum(step["test_protocol"] for step in plan) != units:
        raise ValueError(f"Unexpected {part} steps")
    expected_paths = set()
    for step in plan:
        for argument in step["argv"]:
            path = Path(argument.split("=", 1)[-1])
            if path.parent == binary_dir:
                expected_paths.add(path.name)
    if release.name not in expected_paths or len(expected_paths) != inputs:
        raise ValueError(f"Unexpected {part} input inventory: {sorted(expected_paths)}")
    return options, plan, expected_paths


def execute_plan(plan, direct_log):
    direct_time = 0
    direct = 0
    unit_results = []
    for index, step in enumerate(plan):
        argv = step["argv"]
        if step["test_protocol"]:
            result = store_shards.execute(argv[0], argv[1:], os.environ.copy(), 300,
                                          "execution OS unit tests", test_timeout=300)
            store_shards.report(result)
            unit_results = result.tests
            direct |= result.status
            direct_time += result.seconds
        else:
            status, elapsed = command(argv, log=direct_log if index == len(plan) - 1 else None)
            direct |= status
            direct_time += elapsed
    return direct, direct_time, unit_results


def main():
    selector = Path(sys.argv[1]).resolve()
    scratch = Path(os.environ["RUNNER_TEMP"]) / "caller-replay"
    scratch.mkdir()
    package_dir = scratch / "release"
    package_dir.mkdir()
    artifacts.clear()
    original_artifact(restore_original, package_dir)
    paths = artifacts.roots()
    binary_dir = paths["binaries"]
    prepare_status, configure_time = command(["zig", "build", "--fetch=all"])
    if prepare_status:
        raise SystemExit(prepare_status)
    options, plan, expected_paths = configured_plan(selector, binary_dir, "execution")
    release = binary_dir / artifacts.RELEASE_EXECUTABLE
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
        for name in expected_paths:
            os.link(old_binaries / name, binary_dir / name)
        thin_archive = scratch / "caller-fixtures.tar.gz"
        with tarfile.open(thin_archive, "w:gz", compresslevel=1) as tar:
            for name in sorted(expected_paths - {release.name, debug.name}):
                tar.add(binary_dir / name, arcname=name, recursive=False)
        print(f"Slim fixture archive (measured locally): {thin_archive.stat().st_size} bytes", flush=True)
        direct_log = scratch / "direct.log"
        direct, direct_time, unit_results = execute_plan(plan, direct_log)
        cases = case_results(original_log)
        same_cases = bool(cases) and cases == case_results(direct_log)
        counts = re.search(r"(\d+)/(\d+) tests passed", original_log.read_text())
        same_units = counts is not None and tuple(map(int, counts.groups())) == (
            sum(state == "OK" for _, _, state in unit_results), len(unit_results))
        print(json.dumps({"setup_config_seconds": configure_time, "original_seconds": original_time,
                          "direct_seconds": direct_time, "original_exit": original,
                          "direct_exit": direct, "same_case_results": same_cases, "cases": cases,
                          "same_unit_results": same_units, "unit_results": unit_results}), flush=True)
        if original or direct or not same_cases or not same_units:
            raise SystemExit(1)
    finally:
        shutil.rmtree(binary_dir)
        old_binaries.rename(binary_dir)
        old_packages.rename(paths["packages"])


if __name__ == "__main__":
    main()
