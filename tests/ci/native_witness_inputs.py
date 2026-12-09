#!/usr/bin/env python3
"""Restore the exact release executable and any required observer for a named Mac replay."""

import argparse
import os
from pathlib import Path
import re
import shutil

import build_artifact as compiled


TARGET = "darwin-arm64"
OBSERVER = "libghostty-vt.dylib"
FIXTURES = re.compile(r"compiled-macos-([1-9]\d*)")


def verify_promotion(run, repository, source):
    if (run["path"], run["head_branch"], run["head_sha"], run["head_repository"]["full_name"]) != (
            ".github/workflows/promote.yml", "main", source, repository):
        raise ValueError("Choose a main Promote run for this exact checkout")


def select_artifacts(response, run_attempt, *, observer_required=True):
    if response["total_count"] != len(response["artifacts"]):
        raise ValueError("Incomplete Promote artifact listing")
    available = [artifact for artifact in response["artifacts"] if not artifact["expired"]]
    release, = [artifact for artifact in available if artifact["name"] == f"rui-{TARGET}"]
    if not observer_required:
        return release, None, None
    observers = [(int(match[1]), artifact) for artifact in available
                 if (match := FIXTURES.fullmatch(artifact["name"]))]
    if not observers:
        raise ValueError("No unexpired Mac fixture artifact in the selected Promote run")
    attempt, observer = max(observers, key=lambda row: row[0])
    if attempt > run_attempt:
        raise ValueError("Observer is from a later attempt than this Promote run")
    return release, observer, attempt


def restore(run_id, destination, *, observer_required=True):
    if not re.fullmatch(r"[1-9][0-9]*", run_id):
        raise ValueError("The Promote run must be a numeric Actions run ID")
    source = compiled.git("rev-parse", "HEAD")
    repository = os.environ["GITHUB_REPOSITORY"]
    run_path = f"repos/{repository}/actions/runs/{run_id}"
    run = compiled.api(run_path)
    verify_promotion(run, repository, source)
    release, observer, attempt = select_artifacts(compiled.api(f"{run_path}/artifacts?per_page=100"), run["run_attempt"],
                                                 observer_required=observer_required)
    destination.mkdir()
    # The standalone restore uses the producer's run as the existing verifier's boundary.
    os.environ["GITHUB_RUN_ID"] = run_id
    if observer is not None:
        compiled.restore_compiled_executable(str(observer["id"]), observer["name"], attempt,
                                              f"binaries/{OBSERVER}", destination / OBSERVER)
    executable = compiled.fetch_native_release(str(release["id"]), TARGET, None, destination)
    shutil.copy2(executable, destination / "rui")
    observer_receipt = f" and observer {observer['id']}" if observer is not None else ""
    print(f"Verified archived release {release['id']}{observer_receipt} "
          f"from Promote {run_id}, commit {source}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_id")
    parser.add_argument("destination", type=Path)
    parser.add_argument("--witness", choices=("configure-current", "configure-receipt", "dispatch-retention"),
                        default="configure-current")
    args = parser.parse_args()
    restore(args.run_id, args.destination, observer_required=args.witness != "dispatch-retention")
