"""Bind the diagnostic Host object to the compiler's tracked source inputs."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from time import monotonic
from cache_snapshot import manifests, records

ROOT = Path.cwd().resolve()
TOOLCHAIN = Path(shutil.which("zig")).resolve()

def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()

def key():
    return {
        "compiler": sha256(TOOLCHAIN),
        "runner-image": os.environ["ImageVersion"],
        "target": "linux-x86_64-native-baseline-ReleaseSafe",
    }

def compile_inputs(object_path):
    cache = ROOT / ".zig-cache"
    _, _, owners, _, _, _ = manifests([cache])
    owner, = owners[object_path.parent.name]
    tracked = set(subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0"))
    inputs = set()
    for raw in records(Path(owner["path"]).read_bytes()):
        path = (ROOT / raw).resolve()
        if path.is_relative_to(ROOT) and str(path.relative_to(ROOT)) in tracked:
            inputs.add(str(path.relative_to(ROOT)))
    inputs.update(file for file in tracked if file.startswith(("build/", ".github/actions/setup/", "src/build_")))
    inputs.update(("build.zig", "build.zig.zon"))
    assert {"src/server.zig", "src/host_serve_object.zig", "src/host_serve_runtime.zig"} <= inputs
    assert "src/Overview.zig" not in inputs
    return {path: sha256(ROOT / path) for path in sorted(inputs)}

def pack(object_path, directory):
    directory.mkdir()
    output = directory / "rui-pr-host.o.zst"
    with output.open("wb") as stream:
        subprocess.run(["zstd", "-1", "-q", "-c", object_path], stdout=stream, check=True)
    manifest = {"toolchain": key(), "inputs": compile_inputs(object_path), "object": sha256(object_path)}
    (directory / "provenance.json").write_text(json.dumps(manifest, indent=2))
    print(f'verified Host seed {output.stat().st_size} bytes and {len(manifest["inputs"])} source inputs', flush=True)

def restore(directory):
    manifest = json.loads((directory / "provenance.json").read_text())
    if key() != manifest["toolchain"]:
        raise SystemExit("Verified Host input changed: compiler or runner image")
    for name, digest in manifest["inputs"].items():
        if not (ROOT / name).is_file() or sha256(ROOT / name) != digest:
            raise SystemExit(f"Verified Host input changed: {name}")
    output = directory / "rui-pr-host.o"
    with output.open("wb") as stream:
        subprocess.run(["zstd", "-q", "-d", "-c", directory / "rui-pr-host.o.zst"], stdout=stream, check=True)
    assert sha256(output) == manifest["object"]
    print(output)

start = monotonic()
if sys.argv[1] == "pack":
    pack(Path(sys.argv[2]).resolve(), Path(sys.argv[3]))
else:
    restore(Path(sys.argv[2]))
print(f"elapsed Host object {sys.argv[1]} and validation {monotonic()-start:.2f} s", file=sys.stderr)
