#!/usr/bin/env python3
"""Restore the exact release executable and observer for a named Mac replay."""

import json
import os
from pathlib import Path
import re
import shutil
import sys
import tarfile

import build_artifact as compiled
import release_under_test


TARGET = "darwin-arm64"
OBSERVER = "libghostty-vt.dylib"
RELEASE = re.compile(r"rui-(0\.\d+\.\d+)-darwin-arm64\.tar\.gz")
FIXTURES = re.compile(r"compiled-macos-([1-9]\d*)")


def inputs(run_id, repository, source):
    run_path = f"repos/{repository}/actions/runs/{run_id}"
    run = compiled.api(run_path)
    if (run["path"], run["head_branch"], run["head_sha"], run["head_repository"]["full_name"]) != (
            ".github/workflows/promote.yml", "main", source, repository):
        raise ValueError("Choose a main Promote run for this exact checkout")
    response = compiled.api(f"{run_path}/artifacts?per_page=100")
    if response["total_count"] != len(response["artifacts"]):
        raise ValueError("Incomplete Promote artifact listing")
    available = [artifact for artifact in response["artifacts"] if not artifact["expired"]]
    release, = [artifact for artifact in available if artifact["name"] == f"rui-{TARGET}"]
    observers = [(int(match[1]), artifact) for artifact in available
                 if (match := FIXTURES.fullmatch(artifact["name"]))]
    if not observers:
        raise ValueError("No unexpired Mac fixture artifact in the selected Promote run")
    attempt, observer = max(observers, key=lambda row: row[0])
    if attempt > run["run_attempt"]:
        raise ValueError("Observer is from a later attempt than this Promote run")
    return release, observer, attempt


def restore_observer(artifact, run_id, attempt, source, tree, destination):
    member = f"binaries/{OBSERVER}"
    with compiled.verified_zip(str(artifact["id"]), name=artifact["name"]) as (zipped, temporary):
        if (sorted(zipped.namelist()) != ["compiled.json", "compiled.tar.gz"]
                or zipped.getinfo("compiled.json").file_size > 2**20):
            raise ValueError("Unexpected Mac fixture artifact contents")
        receipt = json.loads(zipped.read("compiled.json"))
        identity = receipt["inputs"]
        if ((receipt["run_id"], receipt["run_attempt"], receipt["source_sha"]) != (int(run_id), attempt, source)
                or (identity["tree"], identity["system"], identity["machine"]) != (tree, "Darwin", "arm64")):
            raise ValueError("Observer origin differs from this checkout")
        path = temporary / "compiled.tar.gz"
        with zipped.open("compiled.tar.gz") as original, path.open("xb") as output:
            shutil.copyfileobj(original, output)
        if compiled.digest(path) != receipt["archive"]:
            raise ValueError("Mac fixture archive digest differs")
        observer = destination / OBSERVER
        with tarfile.open(path, "r:gz") as bundle:
            entry = bundle.getmember(member)
            if not entry.isfile():
                raise ValueError("Invalid observer entry")
            with bundle.extractfile(entry) as original, observer.open("xb") as output:
                shutil.copyfileobj(original, output)
        if compiled.digest(observer) != receipt["executables"][member][0]:
            raise ValueError("Mac observer digest differs")


def restore(run_id, destination):
    if not re.fullmatch(r"[1-9][0-9]*", run_id):
        raise ValueError("The Promote run must be a numeric Actions run ID")
    source, tree = (compiled.git("rev-parse", ref) for ref in ("HEAD", "HEAD^{tree}"))
    repository = os.environ["GITHUB_REPOSITORY"]
    release, observer, attempt = inputs(run_id, repository, source)
    destination.mkdir()
    # The standalone restore uses the producer's run as the existing verifier's boundary.
    os.environ["GITHUB_RUN_ID"] = run_id
    restore_observer(observer, run_id, attempt, source, tree, destination)
    with compiled.verified_zip(str(release["id"]), name=f"rui-{TARGET}") as (zipped, _):
        filename, = zipped.namelist()
        if not (version := RELEASE.fullmatch(filename)):
            raise ValueError("Unexpected Mac release archive name")
        with zipped.open(filename) as original, (destination / filename).open("xb") as output:
            shutil.copyfileobj(original, output)
    executable = release_under_test.extract(TARGET, version[1], source, destination)
    shutil.copy2(executable, destination / "rui")
    print(f"Verified archived release {release['id']} and observer {observer['id']} "
          f"from Promote {run_id}, commit {source}", flush=True)


if __name__ == "__main__":
    restore(sys.argv[1], Path(sys.argv[2]))
