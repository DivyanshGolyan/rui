"""Same-run compiled-output handoff, never a test-acceptance receipt."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

import git_command
import release_under_test
import rsql_table


RELEASE_EXECUTABLE = "rui-release-under-test"


class Mismatch(ValueError):
    """The verified producer differs from this worker; rebuild, never execute it."""


def digest(path):
    with open(path, "rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def executable_identity(path):
    return [digest(path), stat.S_IMODE(path.stat().st_mode)]


def git(*args):
    return git_command.git(*args, stderr=None)


def api(path, *, timeout=90):
    return json.loads(subprocess.check_output(["gh", "api", path], stderr=subprocess.PIPE, timeout=timeout))


def roots():
    return {"binaries": Path(".zig-cache/o/ci-compiled").resolve(),
            "packages": Path("zig-pkg").resolve()}


def pr_ci():
    event = os.environ.get("GITHUB_EVENT_NAME")
    focused = event == "workflow_dispatch" and os.environ.get("RUI_FOCUSED_DIAGNOSTIC") == "true"
    return ((event == "pull_request" or focused) and platform.system() == "Linux" and platform.machine() == "x86_64")


def identity(targets, part, external_release=False):
    inputs = dict(format=5, pr_ci=pr_ci(), tree=git("rev-parse", "HEAD^{tree}"), targets=targets, part=part,
                  system=platform.system(), machine=platform.machine(), compiler=digest(shutil.which("zig")))
    if external_release and part != "unit":
        inputs["external_release"] = True
    return inputs


def runner():
    return [os.environ.get("ImageOS"), os.environ.get("ImageVersion")]


def compile_options(targets, part="all", *, jobs=None, pr_mode=False):
    mode = ["-Dpr-ci=true"] if pr_mode else []
    if jobs is None and platform.system() == "Linux" and platform.machine() == "x86_64":
        jobs = 8
    if jobs is not None:
        mode.append(f"-j{jobs}")
    if observer := os.environ.get("RUI_CI_SCREEN_OBSERVER"):
        mode.append(f"-Dci-screen-observer={observer}")
    return [*mode, "-Dci-targets=" + ",".join(targets), "-Dci-part=" + part]


def compile_command(targets, part="all", *, jobs=None, pr_mode=False):
    return ["zig", "build", "ci-build", *compile_options(targets, part, jobs=jobs, pr_mode=pr_mode)]


@contextmanager
def competing_process(command, **options):
    with subprocess.Popen(command, start_new_session=True, **options) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def install_release_actor(executable, binaries, linux):
    if linux:
        debug = release_under_test.LINUX_DEBUG_FILE
        shutil.copy2(executable.with_name(debug), binaries / debug)
    staged = binaries.parent / "staged-release"
    shutil.copy2(executable, staged)
    staged.replace(binaries / RELEASE_EXECUTABLE)


def compile_or_reuse_linux(command, prefix, sha):
    """Let a verified same-run upload replace the fallback while it is still compiling."""
    binaries = prefix / "bin"
    with tempfile.TemporaryDirectory(prefix="rui-late-release-", dir=prefix) as directory:
        temporary = Path(directory)
        local = temporary / "local"
        fallback_command = list(command)
        fallback_command[fallback_command.index("--prefix") + 1] = str(local)
        fetch_command = [sys.executable, "-B", release_under_test.__file__, "", sha,
                         str(temporary / "release"), "--wait-for-linux-actor"]
        with competing_process(fallback_command) as fallback:
            with competing_process(fetch_command, stdout=subprocess.PIPE, text=True) as fetch:
                while fetch.poll() is None and fallback.poll() is None:
                    try:
                        fallback.wait(timeout=0.2)
                    except subprocess.TimeoutExpired:
                        pass
                if fetch.poll() == 0:
                    try:
                        install_release_actor(Path(fetch.stdout.read().strip()), binaries, linux=True)
                    except OSError as error:
                        print(f"::warning::Cannot install the late release executable: {error}", flush=True)
                    else:
                        print("Using the same-run release executable uploaded during fallback compilation", flush=True)
                        return binaries
            if (status := fallback.wait()) != 0:
                raise subprocess.CalledProcessError(status, fallback_command)
        original = binaries.rename(temporary / "original-bin")
        try:
            (local / "bin").rename(binaries)
        except OSError:
            original.rename(binaries)
            raise
    return binaries


def build(targets, part="all", *, release_executable=False, external_release=False):
    prefix = Path(os.environ["RUNNER_TEMP"]) / "rui-compiled-build"
    if prefix.exists():
        shutil.rmtree(prefix)
    command = [*compile_command(targets, part, pr_mode=pr_ci()), "--prefix", str(prefix), "--summary", "all"]
    binaries = prefix / "bin"
    if external_release:
        subprocess.run([*command, f"-Drui-under-test={binaries / RELEASE_EXECUTABLE}"], check=True)
        return binaries
    if release_executable:
        target = release_under_test.PLATFORMS[(platform.system(), platform.machine())]
        linux = target == "linux-x86_64"
        sha = git("rev-parse", "HEAD")
        installed = binaries / RELEASE_EXECUTABLE
        debug = binaries / release_under_test.LINUX_DEBUG_FILE
        subprocess.run([*command, f"-Drui-under-test={installed}"], check=True)
        try:
            with tempfile.TemporaryDirectory(prefix="rui-ci-release-") as directory:
                executable = release_under_test.fetch(os.environ["GITHUB_RUN_ID"], os.environ["GITHUB_REPOSITORY"],
                                                      target, None, sha, Path(directory),
                                                      opportunistic=linux)
                if linux:
                    release_under_test.linux_debug_file(executable)
                install_release_actor(executable, binaries, linux)
            print("Using the same-run release executable for ReleaseSafe checks", flush=True)
            return binaries
        except (OSError, SystemExit, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
            if linux:
                debug.unlink(missing_ok=True)
            print(f"::warning::Release executable unavailable ({error}); compiling it locally", flush=True)
            if linux:
                return compile_or_reuse_linux(command, prefix, sha)
    subprocess.run(command, check=True)
    return binaries


def linked_package_file(root, link):
    package_root = (root / link.relative_to(root).parts[0]).resolve()
    target = link.resolve()
    if not target.is_relative_to(package_root) or target.is_symlink() or not target.is_file():
        raise ValueError(f"Unexpected build symlink: {link.relative_to(root)}")
    return target


def package(targets, destination, binaries=None, part="all", *, external_release=False):
    destination.mkdir(parents=True, exist_ok=True)
    archive = destination / "compiled.tar.gz"
    inputs = identity(targets, part, external_release)
    executables = {}
    sources = roots()
    if binaries is not None:
        sources["binaries"] = binaries
    if part == "unit":
        del sources["packages"]
    with tarfile.open(archive, "w:gz", compresslevel=1) as output:
        for label, root in sources.items():
            for directory, children, files in os.walk(root, followlinks=False):
                children.sort()
                for child in children[:]:
                    if (Path(directory) / child).is_symlink():
                        raise ValueError(f"Unexpected build symlink: {child}")
                for filename in sorted(files):
                    source = Path(directory) / filename
                    name = str(PurePosixPath(label, source.relative_to(root)))
                    if label == "packages" and source.is_symlink():
                        source = linked_package_file(root, source)
                    info = source.lstat()
                    if not stat.S_ISREG(info.st_mode):
                        raise ValueError(f"Unexpected build file: {name}")
                    elif info.st_mode & 0o111:
                        executables[name] = [digest(source), stat.S_IMODE(info.st_mode)]
                    member = output.gettarinfo(source, arcname=name)
                    with source.open('rb') as stream:
                        output.addfile(member, stream)
    receipt = dict(inputs=inputs, runner=runner(),
                   source_sha=git("rev-parse", "HEAD"),
                   run_id=int(os.environ["GITHUB_RUN_ID"]),
                   run_attempt=int(os.environ["GITHUB_RUN_ATTEMPT"]),
                   archive=digest(archive), executables=executables)
    (destination / "compiled.json").write_text(json.dumps(receipt, sort_keys=True))
    print(f"Compiled, not tested, on runner image {runner()}: {archive.stat().st_size} compressed bytes; "
          f"{len(executables)} executable files")


def verify_compiled_origin(receipt, attempts):
    if ((receipt["run_id"], receipt["source_sha"]) != (int(os.environ["GITHUB_RUN_ID"]), git("rev-parse", "HEAD"))
            or receipt["run_attempt"] not in attempts):
        raise Mismatch("Compiled origin differs: run, attempt or source SHA")


def verify_compiled_identity(receipt, inputs, *, partial=False):
    recorded = receipt["inputs"]
    keys = inputs.keys() if partial else recorded.keys() | inputs.keys()
    if changed := sorted(key for key in keys if key not in recorded or key not in inputs or recorded[key] != inputs[key]):
        raise Mismatch("Compiled identity differs: " + ", ".join(changed))


def verify_compiled_digest(archive, receipt):
    if digest(archive) != receipt["archive"]:
        raise ValueError("Compiled archive digest mismatch")


def unpack(archive, receipt, targets, *, external_release=False):
    verify_compiled_origin(receipt, range(1, int(os.environ["GITHUB_RUN_ATTEMPT"]) + 1))
    verify_compiled_identity(receipt, identity(targets, receipt["inputs"].get("part"), external_release))
    verify_compiled_digest(archive, receipt)
    destinations = roots()
    if receipt["inputs"]["part"] == "unit":
        del destinations["packages"]
    present = {PurePosixPath(label, path.relative_to(root))
               for label, root in destinations.items() for path in root.rglob("*") if path.is_file()}
    directories = {parent for path in present for parent in path.parents}
    # Stage while validating the stream. Failed archives leave the verified
    # destination and any other split producer untouched.
    with tempfile.TemporaryDirectory(prefix="rui-compiled-", dir=destinations["binaries"].parent) as scratch:
        staged = []
        with tarfile.open(archive, "r:gz") as source:
            for member in source:
                path = PurePosixPath(member.name)
                if (path.is_absolute() or ".." in path.parts or len(path.parts) < 2
                        or path.parts[0] not in destinations or path in present):
                    raise ValueError("Unsafe compiled path")
                if not member.isfile():
                    raise ValueError("Unsafe compiled file")
                if path in directories or any(parent in present for parent in path.parents):
                    raise ValueError("Compiled file used as parent")
                destination = destinations[path.parts[0]].joinpath(*path.parts[1:])
                if destination.exists() or destination.is_symlink():
                    raise ValueError("Unsafe compiled path")
                present.add(path)
                directories.update(path.parents)
                output = Path(scratch).joinpath(*path.parts)
                output.parent.mkdir(parents=True, exist_ok=True)
                with source.extractfile(member) as incoming, output.open("wb") as outgoing:
                    shutil.copyfileobj(incoming, outgoing)
                output.chmod(member.mode & 0o777)
                staged.append((path, output))
        for path, output in staged:
            destination = destinations[path.parts[0]].joinpath(*path.parts[1:])
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(output, destination)


def clear(*, unit_only=False):
    for label, root in roots().items():
        if unit_only and label == "packages":
            continue
        if root.is_symlink():
            raise ValueError("Compiled root is a symlink")
        if root.exists():
            shutil.rmtree(root)
        root.mkdir(parents=True)


def verify(receipts, *, unit_only=False):
    parts = sorted(receipt["inputs"].get("part") for receipt in receipts)
    valid_parts = (["unit"],) if unit_only else (["all"], ["rest", "unit"])
    if parts not in valid_parts:
        raise ValueError(f"Compiled parts do not cover the selection: {parts}")
    expected = {}
    for receipt in receipts:
        if expected.keys() & receipt["executables"].keys():
            raise ValueError("Compiled parts overlap")
        expected.update(receipt["executables"])
    actual = {}
    for label, root in roots().items():
        if unit_only and label == "packages":
            continue
        for directory, _, files in os.walk(root, followlinks=False):
            for name in files:
                path = Path(directory) / name
                if not path.is_symlink() and path.stat().st_mode & 0o111:
                    actual[str(PurePosixPath(label, path.relative_to(root)))] = executable_identity(path)
    if not actual or actual != expected:
        raise ValueError("Compiled executable identity mismatch")


def download_artifact(path, destination, *, opportunistic=False):
    attempts, seconds = (1, 20) if opportunistic else (2, 90)
    for attempt in range(attempts):
        try:
            with destination.open("wb") as output:
                subprocess.run([
                    "curl", "--disable", "--fail", "--silent", "--show-error", "--location",
                    "--proto", "=https", "--proto-redir", "=https",
                    "--connect-timeout", "10", "--speed-limit", "1024", "--speed-time", "15",
                    "--max-time", str(seconds), "--header", "@-",
                    "--write-out", "%{stderr}Compiled artifact download: HTTP %{http_code}, "
                    "%{size_download} bytes in %{time_total}s\n",
                    f"{os.environ.get('GITHUB_API_URL', 'https://api.github.com')}/{path}",
                ], input=f"Authorization: Bearer {os.environ['GH_TOKEN']}\n", text=True,
                    stdout=output, check=True, timeout=seconds + 10)
            return
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            if attempt + 1 == attempts:
                raise
            print(f"::warning::Compiled artifact download failed ({error}); retrying once.", flush=True)


@contextmanager
def verified_zip(artifact_id, *, name=None):
    repository = os.environ["GITHUB_REPOSITORY"]
    artifact = api(f"repos/{repository}/actions/artifacts/{artifact_id}")
    if artifact["expired"] or artifact["workflow_run"]["id"] != int(os.environ["GITHUB_RUN_ID"]):
        raise ValueError("Foreign or expired artifact")
    if name is not None and artifact["name"] != name:
        raise ValueError("Unexpected Actions artifact name")
    with tempfile.TemporaryDirectory() as directory:
        download = Path(directory) / "artifact.zip"
        download_artifact(f"repos/{repository}/actions/artifacts/{artifact_id}/zip", download)
        if artifact.get("digest") != "sha256:" + digest(download):
            raise ValueError("GitHub artifact digest mismatch")
        with zipfile.ZipFile(download) as zipped:
            yield zipped, Path(directory)


@contextmanager
def compiled_archive(artifact_id, *, name=None):
    with verified_zip(artifact_id, name=name) as (zipped, directory):
        if sorted(zipped.namelist()) != ["compiled.json", "compiled.tar.gz"]:
            raise ValueError("Unexpected compiled artifact inventory")
        if zipped.getinfo("compiled.json").file_size > 1024 * 1024:
            raise ValueError("Oversized compiled receipt")
        receipt = json.loads(zipped.read("compiled.json"))
        print(f"Runner images: producer {receipt.get('runner')}, this worker {runner()}", flush=True)
        archive = directory / "compiled.tar.gz"
        with zipped.open("compiled.tar.gz") as incoming, archive.open("wb") as outgoing:
            shutil.copyfileobj(incoming, outgoing)
        yield archive, receipt


def fetch(artifact_id, targets, *, external_release=False):
    with compiled_archive(artifact_id) as (archive, receipt):
        unpack(archive, receipt, targets, external_release=external_release)
    return receipt


def restore_compiled_executable(artifact_id, name, attempt, member, destination):
    """Restore one named executable on the same platform without the other build inputs."""
    with compiled_archive(artifact_id, name=name) as (archive, receipt):
        verify_compiled_origin(receipt, (attempt,))
        verify_compiled_identity(receipt, dict(tree=git("rev-parse", "HEAD^{tree}"), system=platform.system(),
                                               machine=platform.machine()), partial=True)
        verify_compiled_digest(archive, receipt)
        with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
            staged = Path(temporary) / destination.name
            with tarfile.open(archive, "r:gz") as bundle:
                entry, = [entry for entry in bundle if entry.name == member]
                if not entry.isfile():
                    raise ValueError("Unsafe compiled file")
                with bundle.extractfile(entry) as original, staged.open("xb") as output:
                    shutil.copyfileobj(original, output)
                staged.chmod(entry.mode & 0o777)
            if executable_identity(staged) != receipt["executables"][member]:
                raise ValueError("Compiled executable identity mismatch")
            staged.replace(destination)


def fetch_native_release(artifact_id, target, version, destination):
    if not artifact_id.isascii() or not artifact_id.isdecimal():
        raise ValueError("Invalid native release artifact ID")
    linux = target == "linux-x86_64"
    with verified_zip(artifact_id, name=f"rui-{target}") as (zipped, _):
        if version is None:
            matches = [match[1] for entry in zipped.namelist()
                       if (match := re.fullmatch(r"rui-(0\.\d+\.\d+)-" + re.escape(target) + r"\.tar\.gz", entry))]
            if len(matches) != 1:
                raise ValueError(f"Expected one release archive for {target}")
            version = matches[0]
        name = f"rui-{version}-{target}"
        archives = [f"{name}.tar.gz"]
        if linux:
            archives.insert(0, f"{name}-debug.tar.gz")
        if sorted(zipped.namelist()) != archives:
            raise ValueError(f"Unexpected {target} release archive inventory")
        for archive in archives:
            with zipped.open(archive) as incoming, (destination / archive).open("xb") as outgoing:
                shutil.copyfileobj(incoming, outgoing)
    executable = release_under_test.extract(target, version, git("rev-parse", "HEAD"), destination)
    if linux:
        release_under_test.linux_debug_file(executable)
    return executable


def remove(root):
    if root.is_symlink():
        root.unlink()
    elif root.exists():
        shutil.rmtree(root)


def compile_here(targets, *, external_release=False, part="all"):
    remove(roots()["binaries"])
    shutil.copytree(build(targets, part, external_release=external_release), roots()["binaries"])


def rebuild(targets, *, external_release=False, part="all"):
    remove(roots()["packages"])
    subprocess.run(["bash", "src/fetch_dependencies.sh"], check=True)
    compile_here(targets, external_release=external_release, part=part)


def restore(artifact_ids, targets, *, release_actor=None, unit_only=False):
    named = ", ".join(artifact_ids)
    try:
        clear(unit_only=unit_only)
        verify([fetch(artifact_id, targets, external_release=release_actor is not None) for artifact_id in artifact_ids],
               unit_only=unit_only)
        if release_actor is not None and (roots()["binaries"] / RELEASE_EXECUTABLE).exists():
            raise ValueError("Fixture artifact already contains a release executable")
        message = f"Using verified producer artifact {named}; compiled only, gate acceptance not yet established"
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError,
            zipfile.BadZipFile, tarfile.TarError) as error:
        kind = "differs from this worker" if isinstance(error, Mismatch) else "was rejected"
        print(f"Producer artifact {named} {kind}: {error}. Its bytes are not executed; "
              "compiling this checkout locally before gates.", flush=True)
        rebuild(["check-full"] if unit_only else targets, external_release=release_actor is not None,
                part="unit" if unit_only else "all")
        message = f"Compiled locally because producer artifact {named} {kind}: {error}"
    if release_actor is not None:
        linux = platform.system() == "Linux"
        install_release_actor(release_actor, roots()["binaries"], linux)
        system = "Linux" if linux else "macOS"
        print(f"Using the verified portable {system} release executable for ReleaseSafe checks ({digest(release_actor)})")
    print(message, flush=True)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            print(message, file=summary)


def refuse_stale_table(root=rsql_table.ROOT):
    if stale := rsql_table.fingerprint_error(root):
        print(f"{stale}; no gates executed.", file=sys.stderr)
        raise SystemExit(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("build", "restore", "compile"),
                        help="build: produce an artifact; restore: use one; compile: build here for this job's own gates")
    parser.add_argument("targets", help="Complete platform selection, JSON array")
    parser.add_argument("--part", choices=("all", "unit", "rest"), default="all")
    parser.add_argument("--artifact-id", action="append", default=[],
                        help="A producer artifact; an empty value (an unsplit build) is ignored")
    parser.add_argument("--release-executable", action="store_true",
                        help="use this Promote run's production executable for ReleaseSafe integration actors")
    parser.add_argument("--external-release", action="store_true", help="build fixtures that require a separately supplied release")
    parser.add_argument("--release-artifact", "--linux-release-artifact", help="immutable artifact ID of the native release")
    parser.add_argument("--release-version", "--linux-release-version", help="version that the native release executable must report")
    parser.add_argument("--unit-only", action="store_true", help="restore only the verified full-execution unit roots")
    args = parser.parse_args()
    target = release_under_test.PLATFORMS.get((platform.system(), platform.machine()))
    if args.release_executable and (args.operation != "build" or args.part == "unit" or not target):
        parser.error("--release-executable requires a native ReleaseSafe producer")
    if args.external_release and (args.operation != "build" or args.part == "unit" or args.release_executable or not target):
        parser.error("--external-release requires a native fixture producer")
    if bool(args.release_artifact) != bool(args.release_version) or (
            args.release_artifact and (args.operation != "restore" or not target)):
        parser.error("Native release artifact and version must be supplied together on restore")
    if args.unit_only and (args.operation != "restore" or args.release_artifact):
        parser.error("--unit-only requires a fixture restore without a release executable")
    targets = json.loads(args.targets)
    if args.operation != "restore":
        refuse_stale_table()
    try:
        if args.operation == "build":
            package(targets, Path(os.environ["RUNNER_TEMP"]) / "rui-compiled",
                    build(targets, args.part, release_executable=args.release_executable,
                          external_release=args.external_release), args.part, external_release=args.external_release)
        elif args.operation == "compile":
            compile_here(targets)
            print("Compiled locally for this job's own gates; compiled only, acceptance not yet established", flush=True)
        else:
            artifact_ids = [artifact_id for artifact_id in args.artifact_id if artifact_id]
            if args.release_artifact:
                with tempfile.TemporaryDirectory(prefix="rui-native-release-") as directory:
                    release_actor = fetch_native_release(args.release_artifact, target, args.release_version, Path(directory))
                    restore(artifact_ids, targets, release_actor=release_actor)
            else:
                restore(artifact_ids, targets, unit_only=args.unit_only)
    except subprocess.CalledProcessError as error:
        print(f"{' '.join(map(str, error.cmd))} failed with exit {error.returncode}; no gates executed.",
              file=sys.stderr)
        raise SystemExit(error.returncode) from error


if __name__ == "__main__":
    main()
