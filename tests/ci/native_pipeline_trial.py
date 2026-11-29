#!/usr/bin/env python3
"""Replay one native gate while the remaining release actors compile."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path.cwd() / "tests/ci"))
import build_artifact
import release_under_test


EARLY_TARGET = "upgrade-integration"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def elapsed(label, command):
    start = time.monotonic()
    subprocess.run(command, check=True)
    print(f"Native trial {label}: {time.monotonic() - start:.3f}s", flush=True)


def compile_gate(targets, prefix, actor):
    elapsed(f"compile {prefix.name}", ["/usr/bin/time", "-l", *build_artifact.compile_command(targets),
            "--prefix", str(prefix), f"-Drui-under-test={actor}", "--summary", "all"])


def execute_gate(targets, binaries, part):
    elapsed(f"verify {binaries.parent.name}", [sys.executable, "-B", "tests/ci/run_selected.py", json.dumps(targets),
            "--ci-artifacts", str(binaries), "--check-part", part, "--quarantine", "promotion"])


def trial(mode, targets, sha, run, version):
    if sha != build_artifact.git("rev-parse", "HEAD") or targets.count(EARLY_TARGET) != 1 or "check-full" not in targets:
        raise SystemExit("The native replay needs the exact release checkout and one full selection including upgrade-integration")
    with tempfile.TemporaryDirectory(prefix="rui-native-trial-", dir=os.environ["RUNNER_TEMP"]) as directory:
        root = Path(directory)
        release = release_under_test.fetch(run, os.environ["GITHUB_REPOSITORY"], "darwin-arm64", version, sha, root / "release")
        print(f"Native trial source {sha}, Darwin artifact {digest(release)}, version {version}, mode {mode}", flush=True)
        early, full = root / "early", root / "full"
        actors = {}
        for prefix in (early, full):
            binaries = prefix / "bin"
            binaries.mkdir(parents=True)
            actor = binaries / build_artifact.RELEASE_EXECUTABLE
            shutil.copy2(release, actor)
            actors[prefix] = actor
        start = time.monotonic()
        compile_gate([EARLY_TARGET], early, actors[early])
        with ThreadPoolExecutor(max_workers=1) as worker:
            producer = worker.submit(compile_gate, targets, full, actors[full])
            if mode == "serial":
                producer.result()
            execute_gate([EARLY_TARGET], early / "bin", "all")
            producer.result()
        for path in sorted((early / "bin").iterdir()):
            if digest(path) != digest(full / "bin" / path.name):
                raise ValueError(f"The early gate compiled a different actor: {path.name}")
        execute_gate([target for target in targets if target != EARLY_TARGET], full / "bin", "both")
        print(f"Native trial compile and acceptance: {time.monotonic() - start:.3f}s", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("serial", "overlap"))
    parser.add_argument("targets", type=json.loads)
    parser.add_argument("sha")
    parser.add_argument("run")
    parser.add_argument("version")
    args = parser.parse_args()
    trial(args.mode, args.targets, args.sha, args.run, args.version)


if __name__ == "__main__":
    main()
