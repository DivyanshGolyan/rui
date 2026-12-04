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


def main():
    selector = Path(sys.argv[1]).resolve()
    scratch = Path(os.environ["RUNNER_TEMP"]) / "caller-replay"
    scratch.mkdir()
    package_dir = scratch / "release"
    package_dir.mkdir()
    print("Original artifact acquisition", flush=True)
    start = time.monotonic()
    # Reuse the production archive verification on the pinned historical run.
    saved = {key: os.environ[key] for key in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")}
    os.environ.update(GITHUB_RUN_ID=RUN, GITHUB_RUN_ATTEMPT="3")
    try:
        artifacts.clear()
        restore_original(package_dir)
    finally:
        os.environ.update(saved)
    print(f"Original artifact acquisition elapsed={time.monotonic() - start:.3f}s", flush=True)

    paths = artifacts.roots()
    binary_dir = paths["binaries"]
    release = binary_dir / artifacts.RELEASE_EXECUTABLE
    prepare_status, configure_time = command(["zig", "build", "--fetch=all"])
    if prepare_status:
        raise SystemExit(prepare_status)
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
