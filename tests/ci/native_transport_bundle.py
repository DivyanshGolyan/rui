#!/usr/bin/env python3
"""Record and verify the Linux transport libraries used by a fresh product build."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

from build_artifact import api, digest, download_artifact
from historical_upgrade_artifact import trusted_run


ROOT = Path(__file__).resolve().parents[2]
LIBRARIES = ("libcrypto.a", "libssl.a", "libnghttp2.a")
HEADERS = {"openssl": ("ssl.h", "configuration.h"), "nghttp2": ("nghttp2.h", "nghttp2ver.h")}
RECEIPT = "transport.json"
PUBLISH_STEP = "Publish pinned Linux transport independently of Actions cache"
MAX_ARCHIVE = 32 * 1024 * 1024
MAX_CONTENTS = 128 * 1024 * 1024
RESTORE_ERRORS = (OSError, KeyError, TypeError, ValueError, RuntimeError, subprocess.SubprocessError, zipfile.BadZipFile)


def identity(compiler, tools):
    if (platform.system(), platform.machine()) != ("Linux", "x86_64"):
        raise ValueError("This transport bundle requires its native Linux x86_64 build tools")
    manifest = (ROOT / "build.zig.zon").read_text()
    pins = {}
    for package in HEADERS:
        entries = re.findall(rf'^\s*\.{package} = \.\{{\s*\.url = "[^"]+",\s*\.hash = "([^"]+)"', manifest, re.M)
        if len(entries) != 1:
            raise ValueError(f"Expected one pinned transport package: {package}")
        pins[package] = entries[0]
    return {"format": 1, "target": "x86_64-linux", "compiler": digest(compiler), "tools": digest(tools),
            "packages": pins, "recipe": {name: digest(ROOT / "src" / name)
                                          for name in ("build_transport.sh", "build_transport_common.sh")}}


def key_digest(binding):
    return hashlib.sha256(json.dumps(binding, sort_keys=True).encode()).hexdigest()


def bundle_names(binding):
    key = f"rui-linux-transport-v1-{key_digest(binding)}"
    return {"key": key, "artifact-name": f"ci-{key}"}


def files(root):
    names = [Path("lib", name) for name in LIBRARIES]
    for package, required in HEADERS.items():
        relative = Path("include", package)
        directory = root / relative
        if directory.is_symlink() or (root / "include").is_symlink() or (root / "lib").is_symlink():
            raise ValueError(f"Unexpected symbolic link in transport inputs: {directory}")
        headers = sorted(path.name for path in directory.iterdir())
        if not all(name in headers for name in required) or any(Path(name).suffix != ".h" for name in headers):
            raise ValueError(f"Unexpected transport header inventory: {directory}")
        names.extend(relative / name for name in headers)
    for name in names:
        artifact = root / name
        if artifact.is_symlink() or not artifact.is_file():
            raise ValueError(f"Unexpected transport file: {artifact}")
    return names


def inventory(root, names):
    return {name.as_posix(): digest(root / name) for name in names}


def pack(source, destination, binding):
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"Transport destination already exists: {destination}")
    names = files(source)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix="rui-transport-bundle-") as temporary:
        staged = Path(temporary)
        for name in names:
            target = staged / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source / name, target)
        (staged / RECEIPT).write_text(json.dumps({"inputs": binding, "files": inventory(staged, names)}, sort_keys=True))
        staged.rename(destination)


def verify(bundle, binding):
    if bundle.is_symlink():
        raise ValueError("The transport bundle is a symbolic link")
    receipt_file = bundle / RECEIPT
    if receipt_file.is_symlink() or not receipt_file.is_file() or receipt_file.stat().st_size > 1024 * 1024:
        raise ValueError("Missing or invalid transport receipt")
    receipt = json.loads(receipt_file.read_text())
    if receipt["inputs"] != binding:
        raise ValueError("Transport bundle inputs differ from this build")
    names = files(bundle)
    expected = {Path(RECEIPT), *names, *(parent for name in names for parent in name.parents if parent.parts)}
    actual = {path.relative_to(bundle) for path in bundle.rglob("*")}
    if actual != expected or receipt["files"] != inventory(bundle, names):
        raise ValueError("Transport bundle contents differ from its receipt")


def unpack(archive, expected_digest, destination, binding):
    if destination.exists() or destination.is_symlink():
        raise ValueError("Transport artifact destination already exists")
    if expected_digest != "sha256:" + digest(archive):
        raise ValueError("Transport artifact archive digest differs")
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix="rui-transport-inputs-") as directory:
        staged = Path(directory)
        with zipfile.ZipFile(archive) as bundle:
            if sum(item.file_size for item in bundle.infolist()) > MAX_CONTENTS:
                raise ValueError("Transport artifact exceeds its unpacked size limit")
            for item in bundle.infolist():
                name = item.filename
                if item.is_dir() and name in ("include/", "include/openssl/", "include/nghttp2/", "lib/"):
                    continue
                path = PurePosixPath(name)
                if (stat.S_ISLNK(item.external_attr >> 16)
                        or not (name == RECEIPT or name in (f"lib/{lib}" for lib in LIBRARIES)
                                or re.fullmatch(r"include/(?:openssl|nghttp2)/[A-Za-z0-9_.+-]+\.h", name))):
                    raise ValueError("Unexpected path in transport artifact")
                target = staged.joinpath(*path.parts)
                target.parent.mkdir(parents=True, exist_ok=True)
                with bundle.open(item) as source, target.open("xb") as output:
                    shutil.copyfileobj(source, output)
        verify(staged, binding)
        staged.rename(destination)


def published_by_linux_baseline(jobs, created):
    return any(job["name"] == "baseline (ubuntu-24.04, x86_64)" and job["conclusion"] == "success"
               and any(step["name"] == PUBLISH_STEP and step["conclusion"] == "success"
                       and step["started_at"] <= created <= step["completed_at"] for step in job["steps"])
               for job in jobs)


def restore_artifact(destination, binding):
    name = bundle_names(binding)["artifact-name"]
    repository = os.environ["GITHUB_REPOSITORY"]
    repo_id = int(os.environ["GITHUB_REPOSITORY_ID"])
    root = f"repos/{repository}/actions"
    artifacts = api(f"{root}/artifacts?name={name}&per_page=4", timeout=5)["artifacts"]
    for artifact in artifacts:
        workflow = artifact.get("workflow_run")
        checksum = artifact.get("digest") or ""
        if (artifact["name"] != name or artifact["expired"] or not 0 < artifact["size_in_bytes"] <= MAX_ARCHIVE
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", checksum) or not workflow
                or workflow["head_branch"] != "main" or workflow["repository_id"] != repo_id
                or workflow["head_repository_id"] != repo_id or workflow["id"] == int(os.environ["GITHUB_RUN_ID"])):
            continue
        run_id = workflow["id"]
        run = api(f"{root}/runs/{run_id}", timeout=5)
        if run["status"] != "completed" or not trusted_run(run, repo_id, workflow["head_sha"]):
            continue
        jobs = api(f"{root}/runs/{run_id}/jobs?per_page=100", timeout=5)["jobs"]
        if not published_by_linux_baseline(jobs, artifact["created_at"]):
            continue
        try:
            with tempfile.TemporaryDirectory(dir=destination.parent, prefix="rui-transport-download-") as directory:
                archive = Path(directory) / "inputs.zip"
                download_artifact(f"{root}/artifacts/{artifact['id']}/zip", archive, opportunistic=True)
                unpack(archive, checksum, destination, binding)
            print(f"Verified pinned transport artifact {artifact['id']} from main maintenance run {run_id}.")
            return
        except RESTORE_ERRORS as error:
            print(f"::warning::Pinned transport artifact {artifact['id']} unavailable ({type(error).__name__}).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", type=Path, required=True)
    parser.add_argument("--tools", type=Path, required=True)
    subcommands = parser.add_subparsers(dest="command", required=True)
    subcommands.add_parser("key")
    subcommands.add_parser("names")
    producer = subcommands.add_parser("pack")
    producer.add_argument("source", type=Path)
    producer.add_argument("bundle", type=Path)
    consumer = subcommands.add_parser("verify")
    consumer.add_argument("bundle", type=Path)
    fallback = subcommands.add_parser("restore-artifact")
    fallback.add_argument("bundle", type=Path)
    arguments = parser.parse_args()
    try:
        binding = identity(arguments.compiler, arguments.tools)
        if arguments.command == "key":
            print(key_digest(binding))
        elif arguments.command == "names":
            for field, name in bundle_names(binding).items():
                print(f"{field}={name}")
        elif arguments.command == "pack":
            pack(arguments.source, arguments.bundle, binding)
        elif arguments.command == "verify":
            verify(arguments.bundle, binding)
        else:
            try:
                restore_artifact(arguments.bundle, binding)
            except RESTORE_ERRORS as error:
                print(f"::warning::Pinned transport artifact lookup unavailable ({type(error).__name__}); use the cold build.")
    except (KeyError, OSError, ValueError) as error:
        raise SystemExit(f"Transport bundle: {error}") from error


if __name__ == "__main__":
    main()
