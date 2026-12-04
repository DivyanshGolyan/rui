#!/usr/bin/env python3
"""Record and verify the Linux transport libraries used by a fresh product build."""

import argparse
import hashlib
import json
from pathlib import Path
import platform
import re
import shutil
import tempfile

from build_artifact import digest


ROOT = Path(__file__).resolve().parents[2]
LIBRARIES = ("libcrypto.a", "libssl.a", "libnghttp2.a")
HEADERS = {"openssl": ("ssl.h", "configuration.h"), "nghttp2": ("nghttp2.h", "nghttp2ver.h")}
RECEIPT = "transport.json"
NATIVE_TARGETS = {("Linux", "x86_64"): "x86_64-linux", ("Linux", "aarch64"): "aarch64-linux"}


def identity(compiler, tools):
    target = NATIVE_TARGETS.get((platform.system(), platform.machine()))
    if target is None:
        raise ValueError("This transport bundle requires its native Linux release build tools")
    manifest = (ROOT / "build.zig.zon").read_text()
    pins = {}
    for package in HEADERS:
        entries = re.findall(rf'^\s*\.{package} = \.\{{\s*\.url = "[^"]+",\s*\.hash = "([^"]+)"', manifest, re.M)
        if len(entries) != 1:
            raise ValueError(f"Expected one pinned transport package: {package}")
        pins[package] = entries[0]
    return {"format": 1, "target": target, "compiler": digest(compiler), "tools": digest(tools),
            "packages": pins, "recipe": {name: digest(ROOT / "src" / name)
                                          for name in ("build_transport.sh", "build_transport_common.sh")}}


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", type=Path, required=True)
    parser.add_argument("--tools", type=Path, required=True)
    subcommands = parser.add_subparsers(dest="command", required=True)
    subcommands.add_parser("key")
    producer = subcommands.add_parser("pack")
    producer.add_argument("source", type=Path)
    producer.add_argument("bundle", type=Path)
    consumer = subcommands.add_parser("verify")
    consumer.add_argument("bundle", type=Path)
    arguments = parser.parse_args()
    try:
        binding = identity(arguments.compiler, arguments.tools)
        if arguments.command == "key":
            print(hashlib.sha256(json.dumps(binding, sort_keys=True).encode()).hexdigest())
        elif arguments.command == "pack":
            pack(arguments.source, arguments.bundle, binding)
        else:
            verify(arguments.bundle, binding)
    except (KeyError, OSError, ValueError) as error:
        raise SystemExit(f"Transport bundle: {error}") from error


if __name__ == "__main__":
    main()
