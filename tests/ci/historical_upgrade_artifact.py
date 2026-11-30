"""Restore the pinned upgrade executable from trusted main cache maintenance."""

import argparse
from datetime import UTC, datetime, timedelta
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import zipfile

import build_artifact
from release_under_test import PLATFORMS


SOURCE = "0e4b2225d106dd63fa9c38801188facb5e9c6335"
COMPILER = "0.17.1"
PUBLISHER = ".github/workflows/cache-maintenance.yml"
MAX_BINARY_BYTES = 128 * 1024 * 1024
RESTORE_ERRORS = (OSError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile)


def trusted_run(run, repository_id, head_sha):
    return (run["path"] == PUBLISHER and run["event"] in ("push", "workflow_dispatch")
            and run["head_branch"] == "main" and run["head_sha"] == head_sha
            and run["repository"]["id"] == run["head_repository"]["id"] == repository_id)


def restore(repository, repository_id, name, directory, minimum_expiry):
    api_root = f"repos/{repository}/actions"
    candidates = build_artifact.api(f"{api_root}/artifacts?name={name}&per_page=10", timeout=10)["artifacts"]
    for artifact in candidates:
        producer = artifact["workflow_run"]
        digest = artifact.get("digest") or ""
        if (artifact["expired"] or datetime.fromisoformat(artifact["expires_at"]) <= minimum_expiry
                or artifact["name"] != name or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest)
                or not 0 < artifact["size_in_bytes"] <= MAX_BINARY_BYTES
                or not producer or producer["head_branch"] != "main"
                or producer["repository_id"] != repository_id or producer["head_repository_id"] != repository_id):
            continue
        run = build_artifact.api(f"{api_root}/runs/{producer['id']}", timeout=10)
        if trusted_run(run, repository_id, producer["head_sha"]):
            try:
                return materialize(f"{api_root}/artifacts/{artifact['id']}/zip", digest, directory)
            except RESTORE_ERRORS as error:
                print(f"::warning::Historical executable artifact {artifact['id']} failed verification "
                      f"({type(error).__name__}).", file=sys.stderr)
    return None


def materialize(api_path, digest, directory):
    directory.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=directory) as staging:
        bundle = Path(staging) / "historical.zip"
        build_artifact.download_artifact(api_path, bundle, opportunistic=True)
        if digest != "sha256:" + build_artifact.digest(bundle):
            raise ValueError("historical executable archive digest mismatch")
        with zipfile.ZipFile(bundle) as zipped:
            if zipped.namelist() != ["rui"] or not 0 < zipped.getinfo("rui").file_size <= MAX_BINARY_BYTES:
                raise ValueError("unexpected historical executable archive inventory")
            binary = Path(staging) / "rui"
            with zipped.open("rui") as incoming, binary.open("xb") as output:
                shutil.copyfileobj(incoming, output)
        binary.chmod(0o700)
        destination = directory / "rui"
        binary.replace(destination)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--min-days", type=int, default=0)
    args = parser.parse_args()
    target = PLATFORMS[(platform.system(), platform.machine())]
    name = f"rui-historical-install-v1-{target}-{COMPILER}-{SOURCE}"
    binary = None
    try:
        binary = restore(os.environ["GITHUB_REPOSITORY"], int(os.environ["GITHUB_REPOSITORY_ID"]), name,
                         args.directory, datetime.now(UTC) + timedelta(days=args.min_days))
    except (*RESTORE_ERRORS, KeyError, TypeError) as error:
        print(f"::warning::Historical executable restore failed ({type(error).__name__}); use pinned source.",
              file=sys.stderr)
    if binary:
        print(f"Verified trusted main historical executable artifact for {target} {SOURCE}.")
    else:
        print(f"No usable historical executable artifact for {target} {SOURCE}.")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"name={name}\nsource={SOURCE}\ncompiler={COMPILER}\nrui={binary or ''}", file=output)


if __name__ == "__main__":
    main()
