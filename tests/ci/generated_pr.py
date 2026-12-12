import argparse
import os
import subprocess
import sys

BOT = ("github-actions[bot]", "41898282+github-actions[bot]@users.noreply.github.com")


def commands(repository, branch, title, body_file, paths, token, open_prs):
    remote = f"https://x-access-token:{token}@github.com/{repository}.git"
    steps = [
        ["git", "config", "user.name", BOT[0]],
        ["git", "config", "user.email", BOT[1]],
        ["git", "switch", "-c", branch],
        ["git", "add", *paths],
        ["git", "commit", "-m", title],
        ["git", "push", "--force", remote, branch],
    ]
    if open_prs == 0:
        steps.append(["gh", "pr", "create", "--repo", repository, "--base", "main", "--head", branch,
                      "--title", title, "--body-file", body_file])
    steps.append(["gh", "pr", "ready", branch, "--repo", repository])
    steps.append(["gh", "pr", "merge", branch, "--repo", repository, "--auto", "--squash"])
    return steps


def main(argv=None):
    parser = argparse.ArgumentParser(description="Push regenerated files to a bot branch and open its self-merging PR.")
    parser.add_argument("--branch", required=True)
    parser.add_argument("--title", required=True)
    parser.add_argument("--body-file", required=True)
    parser.add_argument("paths", nargs="+")
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        sys.exit("::error::the publishing token is missing: add a fine-grained token with Contents, Pull requests "
                 "and Workflows write; github.token pushes start no workflows")
    repository, owner = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_REPOSITORY_OWNER"]
    open_prs = int(subprocess.run(
        ["gh", "api", f"repos/{repository}/pulls?state=open&head={owner}:{args.branch}", "--jq", "length"],
        check=True, capture_output=True, text=True).stdout)
    for step in commands(repository, args.branch, args.title, args.body_file, args.paths, token, open_prs):
        subprocess.run(step, check=step[:3] != ["gh", "pr", "ready"])


if __name__ == "__main__":
    main()
