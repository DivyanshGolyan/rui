"""Audit superseded Linux linked outputs in the pinned Zig cache.

Preserve manifest inputs, current installed executables and unknown outputs.
Historical CLI-own manifests can outlive the Git revision they compile; remove
those proven owners before their obsolete executable directories. The compiler
owns discovered-hash calculation (zig cache-cat). Other namespaces, C objects,
libraries and generated inputs remain untouched.

When setup marked the restored manifests (--mark), main's publisher keeps only
the linked outputs its own compilation read: every executable or shared
library whose local owners all stayed unread is removed with those owners, so
the snapshot that PRs restore holds one generation instead of every revision
main ever built.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess


HEX = re.compile(r"[a-f0-9]{32}\Z")
OUTPUT = re.compile(r'^\s*\.discovered_hash = "([a-f0-9]{32})",?$', re.M)
INPUT = re.compile(r'^\s*\.input_hash = "([a-f0-9]{32})",?$', re.M)
REFERENCE = re.compile(r"(?:^|/)o/([a-f0-9]{32})(?:/|$)")
PRODUCTS = frozenset(("rui-release-safe-check", "rui-release-small-check",
                      "rui-debug-check", "rui-upgrade-release-fixture", "rui-pr-check"))
ELF = struct.Struct("<16sHHIQQQIHHHHHH")
HEADER = struct.Struct("<QQq16sB")
# Access time given to every restored manifest before compilation (1970-01-02).
# Zig reads a manifest whenever its step checks for a hit; Linux moves an atime
# older than a day on the next read under relatime and strictatime alike.
UNREAD_NS = 86_400 * 10**9
MARK = "rui-cache-mark.json"
COMPACTED_PREFIX = re.compile(
    r"rui-build-(?:v4-Linux-X64-[^-]+-[^-]+-compiled|(?P<unit>v5-Linux-X64-[^-]+-[^-]+-compiled-unit))\."
)


class SnapshotError(ValueError):
    """An unrecognized cache cannot justify removal."""


def records(raw):
    if not raw or raw[-1:] != b"\0":
        raise SnapshotError("manifest has no final sentinel")
    offset = 0
    paths = []
    while offset < len(raw) - 1:
        if offset + HEADER.size >= len(raw) - 1:
            raise SnapshotError("truncated manifest record")
        *_, flags = HEADER.unpack_from(raw, offset)
        end = raw.find(b"\0", offset + HEADER.size)
        if end <= offset + HEADER.size or end >= len(raw) - 1 or flags >> 2 > 4:
            raise SnapshotError("unknown manifest path or prefix")
        paths.append(os.fsdecode(raw[offset + HEADER.size:end]))
        offset = end + 1
    if offset != len(raw) - 1:
        raise SnapshotError("manifest has trailing data")
    return paths


def real_namespace(directory):
    directory = Path(directory).absolute()
    if any(part.is_symlink() for part in (directory, *directory.parents)):
        raise SnapshotError(f"symlinked namespace: {directory}")
    if not directory.is_dir():
        raise SnapshotError(f"missing directory: {directory}")


def cache_namespaces(roots):
    for root in roots:
        for directory in (root, root / "h", root / "o"):
            real_namespace(directory)


def manifests(roots):
    files = []
    paths = []
    unfinalized = []
    contents = {}
    listings = {}
    cache_namespaces(roots)
    for root in roots:
        directory = root / "h"
        if not directory.is_dir():
            raise SnapshotError(f"missing manifest directory: {directory}")
        listings[directory] = set(directory.iterdir())
        for path in sorted(listings[directory]):
            if path.name == "timestamp":
                continue
            if not HEX.fullmatch(path.name) or not path.is_file() or path.is_symlink():
                raise SnapshotError(f"unknown manifest entry: {path}")
            raw = path.read_bytes()
            contents[path] = raw
            # Cache.Manifest.checkLocked treats size zero as never finalized,
            # not a complete hit. Keep the placeholder, but it owns no inputs
            # or outputs. Nonempty malformed streams still block the audit.
            if not raw:
                unfinalized.append(str(path))
                continue
            try:
                paths.extend(records(raw))
            except SnapshotError as error:
                raise SnapshotError(f"{path}: {error}") from error
            files.append(path)
    if not files:
        raise SnapshotError("no complete manifests")
    hashes = set()
    owners = {}
    for start in range(0, len(files), 128):
        batch = files[start:start + 128]
        decoded = subprocess.check_output(["zig", "cache-cat", *map(str, batch)], text=True,
                                          encoding="utf-8", errors="surrogateescape")
        outputs, inputs = OUTPUT.findall(decoded), INPUT.findall(decoded)
        if len(outputs) != len(batch) or inputs != [path.name for path in batch]:
            raise SnapshotError("unexpected cache-cat output")
        hashes.update(outputs)
        for path, output in zip(batch, outputs, strict=True):
            owners.setdefault(output, []).append(dict(path=str(path), sha256=hashlib.sha256(contents[path]).hexdigest()))
    for directory, listing in listings.items():
        if set(directory.iterdir()) != listing:
            raise SnapshotError("manifest inventory changed during audit")
    if any(path.read_bytes() != raw for path, raw in contents.items()):
        raise SnapshotError("manifest changed during audit")
    bases = [*roots, Path.cwd(), Path.cwd() / "screen-emulator"]
    compiler = shutil.which("zig")
    if compiler:
        bases.append(Path(compiler).resolve().parent / "lib")
    references = set()
    for path in set(paths):
        candidates = [Path(path)] if Path(path).is_absolute() else [base / path for base in bases]
        spellings = {path, os.path.normpath(path)}
        for candidate in candidates:
            try:
                spellings.add(str(candidate.resolve()))
            except (OSError, RuntimeError) as error:
                raise SnapshotError(f"cannot resolve manifest input: {path}") from error
        for spelling in spellings:
            references.update(REFERENCE.findall(spelling))
            if spelling == "o" or spelling.endswith("/o"):
                raise SnapshotError("manifest references a whole output namespace")
    return hashes, references, owners, len(files), len(paths), unfinalized


def obsolete_cli(directory, products=PRODUCTS):
    entries = list(directory.iterdir())
    names = {path.name for path in entries}
    matches = names & products
    if len(matches) != 1:
        return False
    product = matches.pop()
    if names - {product, product + "_zcu.o"}:
        return False
    for path in entries:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode):
            return False
    return native_cli(directory / product)


def linked_output(directory):
    entries = list(directory.iterdir())
    names = {path.name for path in entries}
    linked = False
    for path in entries:
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            target = os.readlink(path)
            if "/" in target or target not in names:
                return False
        elif not stat.S_ISREG(info.st_mode):
            return False
        elif native_cli(path):
            linked = True
        elif not path.name.endswith("_zcu.o"):
            return False
    return linked


def reads_move_atime(before_ns, after_ns):
    return after_ns > before_ns


def unread_names(record, atimes):
    if not isinstance(record, dict) or record.get("atime") is not True:
        return None
    return {name for name, atime in atimes.items() if atime == UNREAD_NS}


def mark(local, record):
    local = Path(local).absolute()
    real_namespace(local)
    probe = local / "rui-atime-probe"
    probe.write_bytes(b"probe")
    try:
        os.utime(probe, ns=(UNREAD_NS, probe.stat().st_mtime_ns))
        probe.read_bytes()
        moved = reads_move_atime(UNREAD_NS, probe.stat().st_atime_ns)
    finally:
        probe.unlink()
    marked = 0
    if moved and (local / "h").exists():
        real_namespace(local / "h")
        for path in (local / "h").iterdir():
            if HEX.fullmatch(path.name) and not path.is_symlink() and path.is_file():
                os.utime(path, ns=(UNREAD_NS, path.stat().st_mtime_ns), follow_symlinks=False)
                marked += 1
    report = dict(atime=moved, marked=marked)
    if moved:
        Path(record).write_text(json.dumps(report))
    return report


def unread_manifests(local, record):
    try:
        decoded = json.loads(Path(record).read_text())
    except (OSError, ValueError):
        decoded = None
    if unread_names(decoded, {}) is None:
        return None
    directory = Path(local) / "h"
    real_namespace(directory)
    return unread_names(decoded, {path.name: path.stat().st_atime_ns for path in directory.iterdir()
                                  if HEX.fullmatch(path.name) and not path.is_symlink()})


def native_cli(executable):
    if executable.is_symlink() or not executable.is_file():
        return False
    if not executable.stat().st_mode & 0o111:
        return False
    with executable.open("rb") as stream:
        header = stream.read(ELF.size)
    if len(header) != ELF.size:
        return False
    ident, kind, machine, version, _, phoff, _, _, ehsize, phsize, phnum, *_ = ELF.unpack(header)
    return (ident[:7] == b"\x7fELF\x02\x01\x01" and kind in (2, 3)
            and machine == 62 and version == 1 and ehsize == ELF.size
            and phoff >= ELF.size and phsize == 56 and phnum > 0
            and phoff + phsize * phnum <= executable.stat().st_size)


def file_digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def protected_outputs(local, prefixes, manifest_roots, *, external_release=False):
    current = {}
    for prefix in prefixes:
        real_namespace(prefix)
        for name in PRODUCTS:
            executable = Path(prefix) / name
            if executable.is_symlink():
                raise SnapshotError(f"symlinked current CLI: {executable}")
            if executable.exists():
                if not native_cli(executable):
                    raise SnapshotError(f"unknown current CLI: {executable}")
                current.setdefault(name, set()).add((executable.stat().st_size, file_digest(executable)))
    required = {"rui-debug-check"}
    if not external_release:
        required.update(("rui-release-safe-check", "rui-release-small-check"))
    if missing := required - current.keys():
        raise SnapshotError(f"current LLVM producer is missing required outputs: {', '.join(sorted(missing))}")
    covered = {name: set() for name in current}
    protected = set()
    for directory in (local / "o").iterdir():
        if directory.is_symlink() or not directory.is_dir() or not HEX.fullmatch(directory.name):
            continue
        for name, expected in current.items():
            executable = directory / name
            if not executable.is_symlink() and executable.is_file():
                size = executable.stat().st_size
                if any(size == item[0] for item in expected):
                    identity = (size, file_digest(executable))
                    if identity in expected:
                        if directory.name not in manifest_roots:
                            raise SnapshotError(f"current CLI is absent from manifest roots: {executable}")
                        protected.add(directory.name)
                        covered[name].add(identity)
    if covered != current:
        raise SnapshotError("current installed CLI has no matching cache provenance")
    return protected, set(current)


def protected_units(local, prefix, manifest_roots):
    # Installed unit names include the source root. The compiler cache uses
    # the unadorned test binary names, so use the actual executable identity.
    real_namespace(prefix)
    installed = {path for path in prefix.iterdir() if path.name != "ci-cpu.json"}
    if not installed or any(not native_cli(path) for path in installed):
        raise SnapshotError("unit producer is missing its native executable inventory")
    expected = {(path.stat().st_size, file_digest(path)) for path in installed}
    sizes = {size for size, _ in expected}
    protected = set()
    covered = set()
    products = set()
    for directory in (local / "o").iterdir():
        if not HEX.fullmatch(directory.name) or directory.is_symlink() or not directory.is_dir():
            continue
        for path in directory.iterdir():
            if not path.is_file() or path.is_symlink() or path.stat().st_size not in sizes or not native_cli(path):
                continue
            identity = (path.stat().st_size, file_digest(path))
            if identity in expected:
                if directory.name not in manifest_roots:
                    raise SnapshotError("current unit output is absent from manifest roots")
                protected.add(directory.name)
                covered.add(identity)
                products.add(path.name)
    if covered != expected:
        raise SnapshotError("current unit executable has no matching cache provenance")
    return protected, products


def audit(local, global_cache, *, prefixes=(), unread=None, external_release=False, units=False):
    roots = [Path(local), Path(global_cache)]
    if unread is not None and not prefixes:
        raise SnapshotError("read liveness needs the current producer outputs")
    outputs, references, owners, manifest_count, input_count, unfinalized = manifests(roots)
    live = outputs | references
    if units:
        if len(prefixes) != 1 or unread is None:
            raise SnapshotError("unit compaction requires its current outputs and a usable read mark")
        protected, products = protected_units(roots[0], Path(prefixes[0]), live)
    else:
        protected, products = (protected_outputs(roots[0], prefixes, live, external_release=external_release)
                               if prefixes else (set(), PRODUCTS))
    cli_live = references | protected if prefixes else live
    report = dict(manifests=manifest_count, inputs=input_count, unfinalized_manifests=unfinalized,
                  unread_manifests=None if unread is None else len(unread), retained_hashes=len(live),
                  protected_hashes=sorted(protected), eligible_products=sorted(products),
                  removable_bytes=0, removable=[], retained_cli=[], retained_read=[], unknown=[])
    for directory in sorted((roots[0] / "o").iterdir()):
        if not HEX.fullmatch(directory.name) or directory.is_symlink() or not directory.is_dir():
            report["unknown"].append(str(directory))
        elif directory.name in cli_live:
            if obsolete_cli(directory, products):
                report["retained_cli"].append(str(directory))
            if directory.name in protected and unread is not None and all(
                    Path(owner["path"]).name in unread for owner in owners.get(directory.name, [])):
                raise SnapshotError(f"the mark missed the producer's current output: {directory}")
        elif obsolete_cli(directory, products) if unread is None or units else linked_output(directory):
            all_owners = owners.get(directory.name, [])
            local_owners = [owner for owner in all_owners
                            if Path(owner["path"]).parent == roots[0] / "h"]
            if prefixes and not local_owners:
                report["unknown"].append(str(directory))
                continue
            if unread is not None and (len(local_owners) != len(all_owners) or any(
                    Path(owner["path"]).name not in unread for owner in local_owners)):
                report["retained_read"].append(str(directory))
                continue
            size = sum(path.stat().st_size for path in directory.iterdir())
            report["removable"].append(dict(path=str(directory), bytes=size, manifests=local_owners))
            report["removable_bytes"] += size
        else:
            report["unknown"].append(str(directory))
    return report


def invalidate_manifest_owners(report, local):
    local = Path(local).absolute()
    cache_namespaces([local])
    manifests_to_remove = {}
    for item in report["removable"]:
        directory = Path(item["path"]).absolute()
        if (directory.parent != local / "o" or not HEX.fullmatch(directory.name)
                or directory.is_symlink() or not linked_output(directory)):
            raise SnapshotError("candidate directory changed before invalidation")
        if not item["manifests"]:
            raise SnapshotError("candidate has no proven local manifest owner")
        for owner in item["manifests"]:
            path = Path(owner["path"]).absolute()
            if (path.parent != local / "h" or not HEX.fullmatch(path.name)
                    or path.is_symlink() or file_digest(path) != owner["sha256"]):
                raise SnapshotError("owning manifest changed before invalidation")
            manifests_to_remove[path] = owner["sha256"]
    for path in manifests_to_remove:
        path.unlink()
    return len(manifests_to_remove)


def compact(local, global_cache, *, prefixes, unread=None, external_release=False, units=False):
    if not prefixes:
        raise SnapshotError("compaction requires current installed producer outputs")
    report = audit(local, global_cache, prefixes=prefixes, unread=unread, external_release=external_release, units=units)
    report["invalidated_manifests"] = invalidate_manifest_owners(report, local)
    for item in report["removable"]:
        shutil.rmtree(item["path"])
    return report


def publication_inputs(env):
    if (env.get("GITHUB_REF") != "refs/heads/main" or env.get("GITHUB_EVENT_NAME") not in ("push", "workflow_dispatch", "workflow_call", "schedule")
            or env.get("RUNNER_OS") != "Linux" or env.get("RUNNER_ARCH") != "X64"):
        raise SnapshotError("only the native Linux x86_64 main publisher compacts")
    if env.get("SETUP_OUTCOME") != "success" or env.get("WORK_OUTCOME") != "success":
        raise SnapshotError("setup and complete compilation must succeed")
    key = env.get("RUI_CACHE_BUILD_KEY", "")
    prefix = COMPACTED_PREFIX.match(key)
    if (not prefix or not re.fullmatch(
            r"rui-build-v[45]-Linux-X64-0\.17\.1-[a-f0-9]{64}-compiled(?:-unit)?\.[a-f0-9]{64}-[a-f0-9]{64}", key)):
        raise SnapshotError("no missing exact compacted Linux publication key")
    units = prefix.group("unit") is not None
    import build_artifact
    temporary = Path(env["RUNNER_TEMP"])
    receipt = json.loads((temporary / "rui-compiled" / "compiled.json").read_text())
    if not isinstance(receipt, dict):
        raise SnapshotError("producer receipt must be an object")
    inputs = receipt.get("inputs")
    parts = ("unit",) if units else ("all", "rest")
    if (not isinstance(inputs, dict) or inputs.get("format") != 5 or inputs.get("pr_ci") is not False
            or inputs.get("part") not in parts):
        raise SnapshotError("producer receipt does not describe the complete partition")
    targets = inputs.get("targets")
    if (not isinstance(targets, list) or any(not isinstance(target, str) for target in targets)
            or not {"check", "check-full"}.intersection(targets)):
        raise SnapshotError("producer did not compile the full gate")
    external_release = inputs.get("external_release") is True
    if (receipt.get("source_sha") != build_artifact.git("rev-parse", "HEAD")
            or str(receipt.get("run_id")) != env.get("GITHUB_RUN_ID")
            or str(receipt.get("run_attempt")) != env.get("GITHUB_RUN_ATTEMPT")
            or inputs != build_artifact.identity(targets, inputs["part"], external_release=external_release)):
        raise SnapshotError("producer receipt is stale or differs from this compilation")
    if subprocess.check_output(["zig", "version"], text=True).strip() != "0.17.1":
        raise SnapshotError("manifest format is qualified only for Zig 0.17.1")
    return temporary / "rui-compiled-build" / "bin", external_release, units


def publication_report(env, key, local, global_cache, *, prefixes=()):
    original = env.get("RUI_CACHE_BUILD_KEY", "")
    if not any(COMPACTED_PREFIX.match(value) for value in (original, key)):
        return dict(key=key)
    if key != original:
        raise SnapshotError("Linux compiled partial publication requires successful complete compaction")
    temporary = env.get("RUNNER_TEMP")
    unread = unread_manifests(local, Path(temporary) / MARK) if temporary else None
    prefix, external_release, units = publication_inputs(env)
    if prefixes and list(prefixes) != [prefix]:
        raise SnapshotError("publisher uses only its current producer prefix")
    report = compact(local, global_cache, prefixes=[prefix], unread=unread, external_release=external_release, units=units)
    report["key"] = key
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--local", type=Path, default=Path(".zig-cache"))
    parser.add_argument("--global-cache", type=Path, default=Path.home() / ".cache/zig")
    parser.add_argument("--protect-prefix", type=Path, action="append", default=[])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--prune", action="store_true")
    mode.add_argument("--mark", action="store_true", help="after restat, before compilation: mark manifests unread")
    mode.add_argument("--publication-key", help="prepare this candidate or return an empty save key")
    args = parser.parse_args()
    try:
        if args.mark:
            report = mark(args.local, Path(os.environ["RUNNER_TEMP"]) / MARK)
        elif args.publication_key is not None:
            report = publication_report(os.environ, args.publication_key, args.local, args.global_cache,
                                        prefixes=args.protect_prefix)
        elif args.prune:
            prefix, external_release, units = publication_inputs(os.environ)
            if args.protect_prefix and args.protect_prefix != [prefix]:
                raise SnapshotError("publisher uses only its current producer prefix")
            unread = unread_manifests(args.local, Path(os.environ["RUNNER_TEMP"]) / MARK) if units else None
            report = compact(args.local, args.global_cache, prefixes=[prefix], unread=unread,
                             external_release=external_release, units=units)
        else:
            report = audit(args.local, args.global_cache, prefixes=args.protect_prefix)
    except (SnapshotError, OSError, KeyError, json.JSONDecodeError, subprocess.CalledProcessError) as error:
        report = dict(skipped=str(error), removable=[], removable_bytes=0)
        if args.publication_key is not None:
            report["key"] = ""
    print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    main()
