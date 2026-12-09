#!/usr/bin/env python3
"""Seed the stock Zig command driver without taking anything from a project build."""
import argparse
from collections import Counter
from functools import partial
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

from build_artifact import digest
import maintenance_artifact


HASH = r"[0-9a-f]{32}"
ALLOWED = {
    "b": re.compile(rf"b/{HASH}/builtin\.zig"),
    "h": re.compile(rf"h/(?:{HASH}|timestamp)"),
    # The command driver links compiler_rt, a sub-compilation with its own
    # manifest. A manifest without its output is a cache hit for a missing file.
    "o": re.compile(rf"o/{HASH}/(?:maker|libcompiler_rt\.a)"),
}
COUNTS = {"b": 2, "h": 3, "o": 2}
RECEIPT = "stock-maker.json"
PUBLISH_STEP = "Publish pinned stock Zig driver independently of Actions cache"
PUBLISHER_JOBS = ("stock_maker_arm", "runner (mac)", *(f"runner ({slot})" for slot in range(1, 7)))
MAX_CONTENTS = 16 * 1024 * 1024


def maker_files(root, *, isolated=False):
    files = []
    for area, allowed in ALLOWED.items():
        directory = root / area
        if directory.is_symlink():
            raise ValueError(f"Stock Maker cache links outside its {area} directory")
        for path in sorted(directory.rglob("*")):
            relative = path.relative_to(root)
            if path.is_symlink():
                raise ValueError(f"Unexpected stock Maker cache entry: {relative}")
            if path.is_file() and allowed.fullmatch(relative.as_posix()):
                files.append(relative)
            elif not path.is_dir() and not isolated:
                raise ValueError(f"Unexpected stock Maker cache entry: {relative}")
    if Counter(path.parts[0] for path in files) != COUNTS:
        raise ValueError("Stock Maker cache does not contain the expected compiler-only inventory")
    manifests = {path.name for path in files if path.parts[0] == "h" and path.name != "timestamp"}
    if len({path.parts[1] for path in files if path.parts[0] == "o"}) != len(manifests):
        raise ValueError("Stock Maker cache has a manifest without its output")
    if not any(path.name == "maker" and os.access(root / path, os.X_OK) for path in files):
        raise ValueError("Stock Maker cache has no executable command driver")
    return files


def copy_maker(source, destination, *, isolated=False):
    files = maker_files(source, isolated=isolated)
    for relative in files:
        target = destination / relative
        if target.is_file():
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        # Preserve existing Zig cache entries, and publish a complete file at once.
        with tempfile.NamedTemporaryFile(dir=target.parent) as staged:
            shutil.copy2(source / relative, staged.name)
            os.link(staged.name, target)
    print(f"Prepared the stock Zig command driver ({sum((source / name).stat().st_size for name in files)} bytes)")


def seed(bundle, compiler):
    with tempfile.TemporaryDirectory(prefix="rui-stock-maker-") as directory:
        root = Path(directory)
        isolated = root / "global"
        working = root / "work"
        working.mkdir()
        environ = dict(os.environ, ZIG_GLOBAL_CACHE_DIR=str(isolated),
                       ZIG_LOCAL_CACHE_DIR=str(root / "local"), ZIG_LOCAL_PKG_DIR=str(root / "packages"))
        environ.pop("ZIG_DEBUG_CMD", None)
        subprocess.run([str(compiler.resolve()), "fetch", "--help"], cwd=working, env=environ,
                       check=True, stdout=subprocess.DEVNULL)
        copy_maker(isolated, bundle, isolated=True)


def record(bundle, key):
    files = {name.as_posix(): {"digest": digest(bundle / name), "mtime_ns": (bundle / name).stat().st_mtime_ns}
             for name in maker_files(bundle)}
    (bundle / RECEIPT).write_text(json.dumps({"key": key, "files": files}, sort_keys=True))


def unpack(archive, checksum, destination, key):
    if destination.exists() or destination.is_symlink():
        raise ValueError("Stock Maker artifact destination already exists")
    if checksum != "sha256:" + digest(archive):
        raise ValueError("Stock Maker artifact archive digest differs")
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix="rui-maker-inputs-") as directory:
        staged = Path(directory)
        with zipfile.ZipFile(archive) as zipped:
            entries = [item for item in zipped.infolist() if not item.is_dir()]
            if len(entries) != sum(COUNTS.values()) + 1 or sum(item.file_size for item in entries) > MAX_CONTENTS:
                raise ValueError("Unexpected stock Maker artifact inventory or size")
            receipt = json.loads(zipped.read(RECEIPT))
            names = [item.filename for item in entries if item.filename != RECEIPT]
            if receipt["key"] != key or sorted(names) != sorted(receipt["files"]):
                raise ValueError("Stock Maker artifact differs from the pinned tool identity")
            for item in entries:
                if item.filename == RECEIPT:
                    continue
                path = PurePosixPath(item.filename)
                allowed = ALLOWED.get(path.parts[0]) if path.parts else None
                if not allowed or not allowed.fullmatch(item.filename) or stat.S_ISLNK(item.external_attr >> 16):
                    raise ValueError("Unexpected file in stock Maker artifact")
                target = staged.joinpath(*path.parts)
                target.parent.mkdir(parents=True, exist_ok=True)
                with zipped.open(item) as source, target.open("xb") as output:
                    shutil.copyfileobj(source, output)
                recorded = receipt["files"][item.filename]
                if digest(target) != recorded["digest"]:
                    raise ValueError("Stock Maker artifact file digest differs")
                timestamp = recorded["mtime_ns"]
                os.utime(target, ns=(timestamp, timestamp))
                if path.parts[0] == "o":
                    target.chmod(0o700)
        maker_files(staged)
        staged.rename(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("seed", "install", "record", "restore-artifact"))
    parser.add_argument("bundle", type=Path)
    parser.add_argument("input", help="pinned compiler, Zig global cache, or the exact stock Maker key for an artifact")
    args = parser.parse_args()
    if args.mode == "seed":
        seed(args.bundle, Path(args.input))
    elif args.mode == "install":
        copy_maker(args.bundle, Path(args.input))
    elif args.mode == "record":
        record(args.bundle, args.input)
    else:
        try:
            maintenance_artifact.restore(f"ci-{args.input}", args.bundle, max_archive=MAX_CONTENTS,
                                         publisher_jobs=PUBLISHER_JOBS, step_name=PUBLISH_STEP,
                                         unpack=partial(unpack, key=args.input))
        except maintenance_artifact.RESTORE_ERRORS as error:
            print(f"::warning::Stock Maker artifact lookup unavailable ({type(error).__name__}); use the cold compiler.")


if __name__ == "__main__":
    main()
