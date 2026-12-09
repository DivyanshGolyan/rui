#!/usr/bin/env python3
"""Fetch this promotion run's release executable for the native platform.

Promote's Release build uploads one archive per platform (release-build.yml).
The upgrade check and renderer contracts test that executable instead of
compiling their own ReleaseSafe rui, so the promotion tests the bytes it
publishes. Prints only the executable's path, after checking its release identity;
every diagnostic goes to stderr, and any failure exits non-zero.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import time
import zlib

STDERR = 2
PLATFORMS = {("Linux", "x86_64"): "linux-x86_64", ("Darwin", "arm64"): "darwin-arm64"}


RETRY_DELAYS = (10, 30)
LINUX_DEBUG_FILE = "rui.debug"


def download(run_id, repository, name, destination, sleep=time.sleep, *, opportunistic=False):
    for delay in (None,) if opportunistic else (*RETRY_DELAYS, None):
        result = subprocess.run(["gh", "run", "download", run_id, "--repo", repository, "--name", name,
                                 "--dir", str(destination)], check=False, stdout=STDERR,
                                timeout=30 if opportunistic else None)
        if result.returncode == 0:
            return
        if delay is None:
            raise SystemExit(f"could not download artifact {name}")
        print(f"::warning::Artifact download failed; retrying in {delay}s", file=sys.stderr, flush=True)
        sleep(delay)


def fetch(run_id, repository, target, version, sha, destination, sleep=time.sleep, *, opportunistic=False):
    destination.mkdir(parents=True, exist_ok=True)
    download(run_id, repository, f"rui-{target}", destination, sleep, opportunistic=opportunistic)
    if version is None:
        # Selected can compile its other actors beside Release build without
        # waiting for the version output. The executable must still report HEAD.
        versions = [match[1] for path in destination.iterdir()
                    if (match := re.fullmatch(r"rui-(0\.\d+\.\d+)-" + re.escape(target) + r"\.tar\.gz", path.name))]
        if len(versions) != 1:
            raise SystemExit(f"expected one release archive for {target}")
        version = versions[0]
    return extract(target, version, sha, destination)


def extract(target, version, sha, destination):
    name = f"rui-{version}-{target}"
    extracted = subprocess.run(["tar", "-xzf", str(destination / f"{name}.tar.gz"), "-C", str(destination)],
                               check=False, stdout=STDERR)
    if extracted.returncode != 0:
        raise SystemExit(f"could not extract {name}.tar.gz")
    executable = (destination / name / "bin/rui").resolve()
    reported = subprocess.run([str(executable), "--version"], check=True, capture_output=True, text=True,
                              timeout=10).stdout
    if reported != f"rui {version} ({sha})\n":
        raise SystemExit(f"{executable} reports {reported!r}, not release {version} at {sha}")
    return executable


def linux_debug_file(executable):
    """Extract the exact GNU debuglink companion and check its embedded CRC."""
    name = executable.parent.parent.name
    directory = executable.parent.parent.parent
    debug = executable.with_name(LINUX_DEBUG_FILE)
    with tarfile.open(directory / f"{name}-debug.tar.gz", "r|gz") as archive:
        for member in archive:
            if member.name != f"{name}/bin/{LINUX_DEBUG_FILE}":
                continue
            if not member.isfile() or debug.exists():
                raise ValueError("Invalid Linux release debug archive")
            with archive.extractfile(member) as source, debug.open("xb") as output:
                shutil.copyfileobj(source, output)
    if not debug.is_file():
        raise ValueError("Missing Linux release debug companion")
    section = directory / "gnu-debuglink"
    subprocess.run(["objcopy", "--dump-section", f".gnu_debuglink={section}", str(executable),
                    str(directory / "objcopy-output")], check=True, timeout=10)
    checksum = 0
    with debug.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum = zlib.crc32(chunk, checksum)
    debug_name = LINUX_DEBUG_FILE.encode() + b"\x00"
    padding = b"\x00" * (-len(debug_name) % 4)
    if section.read_bytes() != debug_name + padding + checksum.to_bytes(4, "little"):
        raise ValueError("Linux release debug companion does not match its executable")
    return debug


def wait_for_linux_actor(run_id, repository, sha, destination, sleep=time.sleep):
    target = "linux-x86_64"
    endpoint = f"repos/{repository}/actions/runs/{run_id}/artifacts?name=rui-{target}&per_page=1"
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        try:
            output = subprocess.check_output(["gh", "api", endpoint], stderr=subprocess.DEVNULL, timeout=5)
            available = any(not artifact["expired"] for artifact in json.loads(output)["artifacts"])
        except (KeyError, ValueError, subprocess.SubprocessError):
            available = False
        if available:
            executable = fetch(run_id, repository, target, None, sha, destination, opportunistic=True)
            linux_debug_file(executable)
            return executable
        # GitHub's artifact endpoint exposes readiness by polling.
        sleep(min(8, max(0, deadline - time.monotonic())))
    raise SystemExit("the same-run Linux release archive did not arrive before the reuse deadline")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("sha")
    parser.add_argument("destination", type=Path)
    parser.add_argument("--wait-for-linux-actor", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    target = PLATFORMS.get((platform.system(), platform.machine()))
    if target is None:
        raise SystemExit(f"no release archive for {platform.system()} {platform.machine()}")
    if args.wait_for_linux_actor:
        if target != "linux-x86_64":
            parser.error("the fallback compile race is only used by the Linux x86_64 producer")
        print(wait_for_linux_actor(os.environ["GITHUB_RUN_ID"], os.environ["GITHUB_REPOSITORY"],
                                   args.sha, args.destination))
        return 0
    print(fetch(os.environ["GITHUB_RUN_ID"], os.environ["GITHUB_REPOSITORY"], target, args.version, args.sha,
                args.destination))
    return 0


if __name__ == "__main__":
    sys.exit(main())
