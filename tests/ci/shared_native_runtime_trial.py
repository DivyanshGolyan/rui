"""Exercise both native Linux process partitions with one verified runtime artifact."""
import json
import os
from pathlib import Path
import platform
import shutil
import sys
import tarfile
import time

import caller_replay_trial as trial

artifacts = trial.artifacts
PARTS = {
    "callers": ("activity admission-debug canonical-failure conversation-page host-allocator host-launch "
                "host-process host-status host-stop human-cli human-cli-renderer model-picker model-picker-failure "
                "model-picker-signin pause-socket preference-policy request-wait session-list settings terminal-restoration").split(),
    "execution": ("admission bash bash-environment bash-lifecycle bash-owner bash-recovery codex control "
                  "descriptor-capacity dispatch peer read-image").split(),
}
ARCHIVE = "fixtures.tar.gz"
RECEIPT = "runtime.json"


def identity():
    return {"source": artifacts.git("rev-parse", "HEAD"), "compiler": artifacts.digest(shutil.which("zig")),
            "system": platform.system(), "architecture": platform.machine()}


def relocate(plan, fixtures, compiler, *, encode):
    replacements = ((str(fixtures) + "/", "@fixtures@/"), (compiler, "@compiler@"))
    for step in plan:
        for i, arg in enumerate(step["argv"]):
            for concrete, portable in replacements:
                origin, destination = (concrete, portable) if encode else (portable, concrete)
                arg = arg.replace(origin, destination)
            step["argv"][i] = arg


def publish(selector, scratch):
    release = scratch / "release"
    release.mkdir()
    artifacts.clear()
    trial.original_artifact(trial.restore_original, release)
    start = time.monotonic()
    binaries = artifacts.roots()["binaries"]
    partitions = {}
    files = set()
    for part in PARTS:
        _, plan, used = trial.configured_plan(selector, binaries, part)
        relocate(plan, binaries, shutil.which("zig"), encode=True)
        partitions[part] = plan
        files.update(used)
    files.remove(artifacts.RELEASE_EXECUTABLE)
    if len(files) != 12:
        raise ValueError(f"Unexpected shared fixture inputs: {sorted(files)}")
    bundle = scratch / "bundle"
    bundle.mkdir()
    archive = bundle / ARCHIVE
    with tarfile.open(archive, "w:gz", compresslevel=1) as tar:
        for name in sorted(files):
            tar.add(binaries / name, arcname=name, recursive=False)
    receipt = {"identity": identity(), "archive": artifacts.digest(archive), "partitions": partitions,
               "files": {name: [artifacts.digest(binaries / name), (binaries / name).stat().st_mode & 0o777]
                         for name in files}}
    (bundle / RECEIPT).write_text(json.dumps(receipt, sort_keys=True))
    print(f"Packed {len(files)} fixtures for {list(PARTS)}, {archive.stat().st_size} bytes in {time.monotonic() - start:.3f}s")


def fetch(identifier, binaries, part):
    with artifacts.verified_zip(identifier, name="shared-native-runtime") as (archive, temporary):
        if set(archive.namelist()) != {ARCHIVE, RECEIPT}:
            raise ValueError("Unexpected runtime artifact inventory")
        receipt = json.loads(archive.read(RECEIPT))
        files = receipt["files"]
        if (receipt["identity"] != identity() or set(receipt["partitions"]) != set(PARTS) or
                len(files) != 12 or any(not name.isascii() or not name.replace("-", "").replace(".", "").isalnum()
                                        for name in files)):
            raise ValueError("Unexpected runtime receipt identity or paths")
        payload = temporary / ARCHIVE
        with archive.open(ARCHIVE) as source, payload.open("wb") as output:
            shutil.copyfileobj(source, output)
        if artifacts.digest(payload) != receipt["archive"]:
            raise ValueError("Runtime payload hash differs")
        with tarfile.open(payload, "r:gz") as tar:
            members = tar.getmembers()
            if len(members) != len(files) or {entry.name for entry in members if entry.isfile()} != set(files):
                raise ValueError("Runtime payload paths differ")
            for entry in members:
                path = binaries / entry.name
                with tar.extractfile(entry) as source, path.open("xb") as output:
                    shutil.copyfileobj(source, output)
                digest, mode = files[entry.name]
                if artifacts.digest(path) != digest or entry.mode & 0o777 != mode:
                    raise ValueError(f"Runtime fixture digest or mode differs for {entry.name}")
                path.chmod(mode)
    plan = receipt["partitions"][part]
    relocate(plan, binaries, shutil.which("zig"), encode=False)
    return plan


def consume(scratch, part):
    if (Path.cwd() / "zig-pkg").exists():
        raise ValueError("A standalone runtime worker should start without compiler packages")
    begin = time.monotonic()
    binaries = scratch / "bin"
    binaries.mkdir()
    plan = fetch(os.environ["NATIVE_RUNTIME_ARTIFACT"], binaries, part)
    print(f"Runtime bundle acquired and verified in {time.monotonic() - begin:.3f}s", flush=True)
    release_dir = scratch / "release"
    release_dir.mkdir()
    release = trial.original_artifact(trial.release_original, release_dir)
    artifacts.install_release_actor(release, binaries, True)
    log = scratch / "standalone.log"
    status, seconds, units = trial.execute_plan(plan, log)
    cases = trial.case_results(log)
    expected_cases = sorted((name, "passed", 0) for name in PARTS[part])
    print(json.dumps({"part": part, "seconds": seconds, "exit": status, "cases": cases, "units": units}), flush=True)
    expected_units = 6 if part == "execution" else 0
    if status or cases != expected_cases or len(units) != expected_units or any(unit[2] != "OK" for unit in units):
        raise SystemExit(1)
    if (Path.cwd() / "zig-pkg").exists():
        raise ValueError("The standalone runtime worker materialized compiler packages")


def main():
    scratch = Path(os.environ["RUNNER_TEMP"]) / "shared-runtime"
    scratch.mkdir()
    task, argument = sys.argv[1:]
    if task == "pack":
        publish(Path(argument).resolve(), scratch)
    elif task == "consume" and argument in PARTS:
        consume(scratch, argument)
    else:
        raise ValueError("Expected pack with a plan reader or consume with a native partition")


if __name__ == "__main__":
    main()
