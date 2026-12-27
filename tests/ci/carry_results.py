#!/usr/bin/env python3
"""Carry a PR's passing Linux targets across pushes.

A green `linux pr` job records what it ran (`record`). The next push's plan
finds that record (`carried`), rebuilds the candidate it tested, and selects
again from that candidate to the new one. A target the earlier run passed and
the new diff cannot reach is carried, not rerun. Promote's full suite on main
stays fresh, so a wrong carry is caught there.
"""
import argparse
import io
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import urllib.error
import urllib.request
import zipfile

ARTIFACT = "pr-results"
LOOKBACK = 10
SHA = re.compile(r"[0-9a-f]{40}")
IDENTITY = {"GIT_AUTHOR_NAME": "rui-ci", "GIT_AUTHOR_EMAIL": "rui-ci@invalid",
            "GIT_COMMITTER_NAME": "rui-ci", "GIT_COMMITTER_EMAIL": "rui-ci@invalid"}


def record(path, pr, head, main, targets):
    Path(path).write_text(json.dumps({"pr": pr, "head": head, "main": main, "targets": sorted(targets)}) + "\n")


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True,
                          env={**os.environ, **IDENTITY}).stdout.strip()


def previous(api, repo, branch, run_id):
    runs = api(f"repos/{repo}/actions/workflows/check.yml/runs?event=pull_request&branch={branch}"
               f"&status=completed&per_page={LOOKBACK}")["workflow_runs"]
    for run in runs:
        if run["id"] >= run_id or (run.get("head_repository") or {}).get("full_name") != repo:
            continue
        found = api(f"repos/{repo}/actions/runs/{run['id']}/artifacts?name={ARTIFACT}")["artifacts"]
        if found and not found[0]["expired"]:
            return found[0]["archive_download_url"], run["id"]
    print(f"No carry-over: no record among earlier runs {[run['id'] for run in runs]}", file=sys.stderr)
    return None, None


def owned(entry, number):
    if entry.get("pr") != number:
        raise ValueError("The record belongs to another PR")
    return entry


def candidate(entry):
    if not (SHA.fullmatch(entry["head"]) and SHA.fullmatch(entry["main"])):
        raise ValueError("The record names no commit")
    git("fetch", "--quiet", "--no-tags", "origin", entry["head"], entry["main"])
    tree = git("merge-tree", "--write-tree", entry["main"], entry["head"])
    return git("commit-tree", tree, "-p", entry["main"], "-p", entry["head"], "-m", "tested candidate")


def carried(entry, fast_targets, select, tested=candidate):
    from select_tests import covers

    since = set(select(tested(entry))["fast_targets"])
    passed = set(fast_targets).intersection(entry["targets"])

    def reached(target):
        return covers(target, since) or any(covers(changed, {target}) for changed in since)

    return sorted(target for target in passed if not reached(target))


# GitHub: the artifact URL redirects to signed storage, which refuses the API token.
class Unredirected(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def github(token):
    def api(path):
        request = urllib.request.Request("https://api.github.com/" + path,
                                         headers={"Authorization": f"Bearer {token}",
                                                  "Accept": "application/vnd.github+json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)

    def download(url):
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        try:
            urllib.request.build_opener(Unredirected).open(request, timeout=30)
            raise ValueError("The artifact URL did not redirect to its download")
        except urllib.error.HTTPError as redirect:
            if redirect.code != 302:
                raise
            location = redirect.headers["Location"]
        with urllib.request.urlopen(location, timeout=60) as response:
            with zipfile.ZipFile(io.BytesIO(response.read())) as archive:
                return json.loads(archive.read(ARTIFACT + ".json"))
    return api, download


def select_from(reach):
    def select(base):
        output = subprocess.run([sys.executable, "-B", "tests/ci/select_tests.py", "--base", base,
                                 "--phase", "review", "--reach", reach],
                                check=True, capture_output=True, text=True).stdout
        return json.loads(output)
    return select


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    write = commands.add_parser("record")
    write.add_argument("--out", required=True)
    write.add_argument("--pr", type=int, required=True)
    write.add_argument("--head", required=True)
    write.add_argument("--main", required=True)
    write.add_argument("targets", help="JSON array of the targets this green job ran")
    write.add_argument("--carried", default="[]", help="JSON array this job carried from an earlier green run")
    find = commands.add_parser("carried")
    find.add_argument("--selection", required=True, help="selection.json from this push")
    find.add_argument("--reach", required=True)
    args = parser.parse_args()
    if args.command == "record":
        record(args.out, args.pr, args.head, args.main, set(json.loads(args.targets)) | set(json.loads(args.carried)))
        return
    selection = json.loads(Path(args.selection).read_text())
    api, download = github(os.environ["GH_TOKEN"])
    url, run = previous(api, os.environ["GITHUB_REPOSITORY"], os.environ["HEAD_REF"], int(os.environ["GITHUB_RUN_ID"]))
    result = {"carried": [], "from_run": None}
    if url:
        try:
            result = {"carried": carried(owned(download(url), int(os.environ["PR_NUMBER"])), selection["fast_targets"], select_from(args.reach)),
                      "from_run": run}
        except (subprocess.CalledProcessError, OSError, KeyError, ValueError) as error:
            print(f"No carry-over: {error}", file=sys.stderr)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
