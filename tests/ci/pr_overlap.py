#!/usr/bin/env python3
"""List open PRs sharing files with the committed branch before opening a PR,
and those whose added lines use a name the branch renames or removes."""
import argparse
from pathlib import PurePosixPath
import re
import subprocess
import sys

import trusted_main
from conflict_alert import github, pages
from git_command import git

DECLARATIONS = {
    ".zig": re.compile(r'^(?:\s*pub\s+)?(?:(?:inline|noinline|export|extern(?:\s+"[^"]*")?)\s+)?'
                       r'(?:fn|const|(?:threadlocal\s+)?var)\s+([A-Za-z_]\w*)'),
    ".py": re.compile(r"^(?:(?:async\s+)?def|class)\s+([A-Za-z_]\w*)"),
}
REMOTE = re.compile(r"[:/]([^/:]+)/([^/:]+?)(?:\.git)?/?$")


def repo_from_remote(url):
    match = REMOTE.search(url.strip())
    if not match:
        raise ValueError(f"Cannot read owner/name from the origin URL {url.strip()!r}")
    return f"{match[1]}/{match[2]}"


def origin_repo():
    return repo_from_remote(subprocess.check_output(["git", "remote", "get-url", "origin"], text=True))


def declarations(pattern, blob):
    lines = (blob or b"").decode("utf-8", "surrogateescape").splitlines()
    return {(match[1], line[0].isspace()) for line in lines if (match := pattern.match(line))}


def used_names(patch, names):
    added = "\n".join(line[1:] for line in (patch or "").splitlines() if line.startswith("+") and not line.startswith("+++"))
    return {name for name in names if re.search(rf"\b{re.escape(name)}\b", added)}


def file_paths(files):
    return {name for file in files for name in (file["filename"], file.get("previous_filename")) if name}


def pr_files(api, repo, number):
    files = list(pages(api, f"repos/{repo}/pulls/{number}/files?"))
    if len(files) >= 3000:
        raise ValueError(f"PR #{number} has at least 3000 files; GitHub's file list may be incomplete")
    return files, file_paths(files)


def overlaps(api, repo, branch, paths, removed=frozenset()):
    result = []
    for pr in pages(api, f"repos/{repo}/pulls?state=open"):
        head = pr["head"]
        if head["ref"] == branch and (head["repo"] or {}).get("full_name") == repo:
            continue
        files, their_paths = pr_files(api, repo, pr["number"])
        shared = sorted(paths & their_paths)
        uses = sorted(set().union(*(used_names(file.get("patch"), removed) for file in files)))
        if shared or uses:
            result.append((pr["number"], shared, uses))
    return result


def branch_changes(base):
    head = git("rev-parse", "--verify", "HEAD")
    ancestor = git("merge-base", "--", base, head)
    raw = trusted_main.git(".", "diff", "--name-only", "--no-renames", "-z", ancestor, head, "--")
    paths = {path.decode("utf-8", "surrogateescape") for path in raw.split(b"\0") if path}
    removed = set()
    for path in paths:
        if pattern := DECLARATIONS.get(PurePosixPath(path).suffix):
            before = declarations(pattern, trusted_main.blob(".", ancestor, path))
            after = declarations(pattern, trusted_main.blob(".", head, path))
            removed.update(name for name, _ in before - after)
    return paths, removed


def report(found):
    for number, shared, uses in found:
        if shared:
            print(f"#{number} shares files: {', '.join(shared)}")
        if uses:
            print(f"#{number} uses names this branch renames or removes: {', '.join(uses)}; "
                  "fix it in this PR or land after it")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="origin/main", help="base for the committed branch diff")
    args = parser.parse_args()
    try:
        repo = origin_repo()
        branch = subprocess.check_output(["git", "branch", "--show-current"], text=True).strip()
        paths, removed = branch_changes(args.base)
        found = overlaps(github, repo, branch, paths, removed)
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError) as error:
        detail = getattr(error, "stderr", None) or error
        if isinstance(detail, bytes):
            detail = detail.decode(errors="replace").strip()
        print(f"Cannot check PR overlap: {detail}", file=sys.stderr)
        return 1
    report(found)
    if not found:
        print("No open PR shares files or uses a removed name.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
