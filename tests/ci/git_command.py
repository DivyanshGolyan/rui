"""The one way CI scripts run git for its output."""
import subprocess


class GitError(subprocess.CalledProcessError):
    """A failed git command whose message carries git's own standard error,
    so a traceback in a CI log says why git refused."""

    def __str__(self):
        detail = (self.stderr or "").strip()
        return f"{super().__str__()}\n{detail}" if detail else super().__str__()


def git(*args, cwd=None, strip=True, stderr=subprocess.PIPE, env=None):
    """Git's standard output for `args`, run in `cwd` with environment `env`
    (the process's own when None); stripped unless `strip` is false. A failure
    raises GitError, a CalledProcessError. Its standard error is captured and
    shown in the error's message, or with `stderr=None` passes through to this
    process's."""
    result = subprocess.run(["git", *args], cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=stderr, text=True)
    if result.returncode:
        raise GitError(result.returncode, result.args, result.stdout, result.stderr)
    return result.stdout.strip() if strip else result.stdout
