import subprocess


class GitError(subprocess.CalledProcessError):
    def __str__(self):
        detail = (self.stderr or "").strip()
        return f"{super().__str__()}\n{detail}" if detail else super().__str__()


def _run(args, *, cwd, stderr=subprocess.PIPE, env=None):
    result = subprocess.run(["git", *args], cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=stderr, text=True)
    if result.returncode:
        raise GitError(result.returncode, result.args, result.stdout, result.stderr)
    return result


def git(*args, cwd=None, strip=True, stderr=subprocess.PIPE, env=None):
    output = _run(args, cwd=cwd, stderr=stderr, env=env).stdout
    return output.strip() if strip else output


def is_clean(root, paths):
    status = _run(("status", "--porcelain", "--untracked-files=all", "--", *paths), cwd=root)
    if status.stderr:
        raise subprocess.SubprocessError(f"Git status may be incomplete: {status.stderr.strip()}")
    return status.stdout == ""
