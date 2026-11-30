#!/usr/bin/env python3
"""Seed the stock Zig command driver without taking anything from a project build."""
import argparse
from collections import Counter
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


HASH = r"[0-9a-f]{32}"
ALLOWED = {
    "b": re.compile(rf"b/{HASH}/builtin\.zig"),
    "h": re.compile(rf"h/(?:{HASH}|timestamp)"),
    "o": re.compile(rf"o/{HASH}/maker"),
}
COUNTS = {"b": 2, "h": 3, "o": 1}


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
    if not os.access(root / files[-1], os.X_OK):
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("seed", "install"))
    parser.add_argument("bundle", type=Path)
    parser.add_argument("destination", type=Path, help="pinned compiler for seed, Zig global cache for install")
    args = parser.parse_args()
    if args.mode == "seed":
        seed(args.bundle, args.destination)
    else:
        copy_maker(args.bundle, args.destination)


if __name__ == "__main__":
    main()
