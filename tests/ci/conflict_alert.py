#!/usr/bin/env python3
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import json
import os
import re
import subprocess
import sys
import time

MARKER = "<!-- conflict-alert head={head} -->"
COMMIT = re.compile(r"[0-9a-f]{40}")
PREFLIGHT_REFS = "refs/rui-conflict/"


def gh(*args):
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def github(method, path, fields=()):
    args = ["api", "-X", method, path]
    for name, value in fields:
        args += ["-f", f"{name}={value}"]
    return json.loads(gh(*args) or "null")


def pages(api, path, key=None):
    page = 1
    while True:
        batch = api("GET", f"{path}&per_page=100&page={page}")
        if key is not None:
            batch = batch[key]
        yield from batch
        if len(batch) < 100:
            return
        page += 1


def judged(api, repo, number, main_sha):
    pr = api("GET", f"repos/{repo}/pulls/{number}")
    if pr["state"] != "open" or pr["mergeable"] is False:
        return pr
    if pr["mergeable"]:
        merge = api("GET", f"repos/{repo}/commits/{pr['merge_commit_sha']}")
        if merge["parents"][0]["sha"] == main_sha:
            return pr
    return None


@dataclass(frozen=True)
class LocalMerge:
    state: str
    tree: str | None = None


def local_merge_trees(main_sha, candidates):
    """Fetch exact heads in one request, then compute their Git merge trees."""
    candidates = {number: head for number, head in candidates.items()
                  if type(number) is int and COMMIT.fullmatch(head)}
    if not candidates or not COMMIT.fullmatch(main_sha):
        return {}
    shallow = subprocess.check_output(["git", "rev-parse", "--is-shallow-repository"],
                                      text=True, timeout=3).strip() == "true"
    options = ["--unshallow"] if shallow else []
    heads = [f"+refs/pull/{number}/head:{PREFLIGHT_REFS}{number}" for number in candidates]
    subprocess.run(["git", "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--filter=blob:none", *options,
                    "origin", main_sha, *heads],
                   check=True, capture_output=True, timeout=18)
    found = subprocess.check_output(["git", "for-each-ref", "--format=%(refname:strip=2) %(objectname)",
                                     PREFLIGHT_REFS], text=True, timeout=3)
    fetched = dict(line.split() for line in found.splitlines())

    def merge_one(candidate):
        number, head = candidate
        if fetched.get(str(number)) != head:
            return LocalMerge("moved")
        try:
            merge = subprocess.run(["git", "merge-tree", "--write-tree", "--no-messages", main_sha, head],
                                   capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            return LocalMerge("unavailable")
        if merge.returncode == 1:
            return LocalMerge("conflict")
        tree = merge.stdout.strip()
        if merge.returncode == 0 and COMMIT.fullmatch(tree):
            return LocalMerge("clean", tree)
        return LocalMerge("unavailable")

    with ThreadPoolExecutor(max_workers=4) as pool:
        return dict(zip(candidates, pool.map(merge_one, candidates.items()), strict=True))


def locally_mergeable(main_sha, pulls):
    """Clear exact heads that Git can merge while GitHub refreshes its preview."""
    heads = {pr["number"]: pr["head"]["sha"] for pr in pulls
             if isinstance(pr.get("number"), int) and COMMIT.fullmatch(pr.get("head", {}).get("sha", ""))}
    try:
        merges = local_merge_trees(main_sha, heads)
    except (OSError, subprocess.SubprocessError):
        return set()
    return {number for number, candidate in merges.items() if candidate.state == "clean"}


def cancel_checks(api, repo, head):
    for status in ("queued", "in_progress"):
        for run in pages(api, f"repos/{repo}/actions/runs?head_sha={head}&status={status}", "workflow_runs"):
            if run["name"] == "Selected checks" and run["event"] == "pull_request":
                try:
                    api("POST", f"repos/{repo}/actions/runs/{run['id']}/cancel")
                except subprocess.CalledProcessError as failure:
                    if "HTTP 409" not in (failure.stderr or ""):
                        raise


def alert(api, repo, main_sha, attempts=10, delay=6, sleep=time.sleep, *, precheck=None):
    pulls = list(pages(api, f"repos/{repo}/pulls?state=open&base=main"))
    cleared = precheck(main_sha, pulls) if precheck else set()
    if cleared:
        print(f"Git verified {len(cleared)} clean merge(s) with {main_sha[:12]}")
    waiting = [pr["number"] for pr in pulls if pr["number"] not in cleared]
    alerted, failed = [], []
    # GitHub recomputes merge candidates after each move of main. Issue the
    # independent read calls together, then keep cancellation and comments ordered.
    with ThreadPoolExecutor(max_workers=4) as pool:
        for attempt in range(attempts):
            unjudged = []
            reads = [(number, pool.submit(judged, api, repo, number, main_sha)) for number in waiting]
            for number, read in reads:
                try:
                    pr = read.result()
                    if pr is None:
                        unjudged.append(number)
                        continue
                    if pr["state"] != "open" or pr["mergeable"]:
                        continue
                    cancel_checks(api, repo, pr["head"]["sha"])
                    marker = MARKER.format(head=pr["head"]["sha"])
                    if any(marker in comment["body"] for comment in pages(api, f"repos/{repo}/issues/{number}/comments?")):
                        continue
                    api("POST", f"repos/{repo}/issues/{number}/comments", [("body", (
                        f"{marker}\nThis PR conflicts with main at {main_sha[:12]}, so GitHub runs no checks on it, and its running checks are cancelled. "
                        "Merge origin/main into the branch and push."))])
                    alerted.append(number)
                except (subprocess.CalledProcessError, KeyError, IndexError) as failure:
                    print(f"::warning::#{number}: {failure}: {getattr(failure, 'stderr', '') or ''}".strip())
                    failed.append(number)
            waiting = unjudged
            if not waiting:
                break
            if attempt + 1 < attempts:
                sleep(delay)
    for number in waiting:
        print(f"::warning::#{number}: GitHub did not judge its merge with {main_sha[:12]} in time")
    return alerted, waiting, failed


def main():
    alerted, _late, failed = alert(github, os.environ["GITHUB_REPOSITORY"], os.environ["MAIN_SHA"],
                                   precheck=locally_mergeable)
    print("commented on:", " ".join(f"#{number}" for number in alerted) or "none")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
