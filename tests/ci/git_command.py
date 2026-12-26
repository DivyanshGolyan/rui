import subprocess


class GitError(subprocess.CalledProcessError):
    def __str__(self):
        detail = (self.stderr or "").strip()
        return f"{super().__str__()}\n{detail}" if detail else super().__str__()


def git(*args, cwd=None, strip=True, stderr=subprocess.PIPE, env=None):
    result = subprocess.run(["git", *args], cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=stderr, text=True)
    if result.returncode:
        raise GitError(result.returncode, result.args, result.stdout, result.stderr)
    return result.stdout.strip() if strip else result.stdout


def is_clean(root, paths):
    return git("status", "--porcelain", "--untracked-files=all", "--", *paths, cwd=root, strip=False) == ""
