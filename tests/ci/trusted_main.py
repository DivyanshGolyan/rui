import io
from pathlib import Path
import stat
import subprocess

import git_command


def git(root, *args, input=None):
    return subprocess.check_output(["git", "-C", str(root), *args], input=input, stderr=subprocess.PIPE)


def _ref_absent(root, ref):
    loose = Path(root) / git_command.git("rev-parse", "--git-path", ref, cwd=root)
    try:
        if not stat.S_ISDIR(loose.lstat().st_mode):
            return False
    except FileNotFoundError:
        try:
            git_command.git("show-ref", "--exists", ref, cwd=root)
            return False
        except git_command.GitError as error:
            if error.returncode != 129:
                return error.returncode == 2
    try:
        git_command.git("show-ref", "--verify", "--quiet", ref, cwd=root)
    except git_command.GitError as error:
        return error.returncode == 1 and not error.stderr
    return False


def origin_main(root) -> str | None:
    return origin_branch(root, "main")


def origin_branch(root, branch) -> str | None:
    ref = f"refs/remotes/origin/{branch}"
    try:
        return git_command.git("show-ref", "--verify", "--hash", ref, cwd=root)
    except git_command.GitError as failure:
        if failure.returncode != 128:
            raise
        try:
            if _ref_absent(root, ref):
                return None
        except OSError as error:
            raise failure from error
        raise


def merge_base(root, main="origin/main"):
    return git(root, "merge-base", "HEAD", main).decode().strip()


def missing(base, subject):
    return ValueError(f"merge base {base} has no {subject} to compare against; rebase onto current origin/main")


def blob(root, base, path) -> bytes | None:
    entry = git(root, "--literal-pathspecs", "ls-tree", "--full-tree", "-z", base, "--", path).split()
    if entry[1:2] != [b"blob"]:
        return None
    return git(root, "cat-file", "blob", entry[2].decode())


def text(root, base, path) -> str | None:
    data = blob(root, base, path)
    return None if data is None else data.decode()


def sources(root, base, include):
    objects = {}
    for entry in git(root, "ls-tree", "-rz", base).split(b"\0")[:-1]:
        info, name = entry.split(b"\t", 1)
        path = name.decode("utf-8", "surrogateescape")
        if include(path):
            objects[path] = info.split()[2]
    requests = b"".join(oid + b"\n" for oid in objects.values())
    stream = io.BytesIO(git(root, "cat-file", "--batch", input=requests))
    result = {}
    for path, oid in objects.items():
        header = stream.readline().split()
        if len(header) != 3 or header[:2] != [oid, b"blob"]:
            raise ValueError(f"cannot read trusted source {path}: {header!r}")
        result[path] = stream.read(int(header[2])).decode()
        if stream.read(1) != b"\n":
            raise ValueError(f"invalid git batch response for {path}")
    return result
