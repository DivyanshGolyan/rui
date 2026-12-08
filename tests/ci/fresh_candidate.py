#!/usr/bin/env python3
"""Prepare the exact PR merge on current main, using a local bundle for a stale preview.

A stacked PR (base is another open PR's branch) is merged onto main too, so it is checked with
every layer below it, and a green stack can land in order without re-running.

GitHub recomputes refs/pull/N/merge lazily, so a run triggered minutes after main moved can still
check a merge on the old main (#2288 tested main before #2284). Asking for the PR makes GitHub
rebuild the merge; wait until its first parent is main's current head.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import zipfile

from conflict_alert import COMMIT, github, local_merge_trees

ATTEMPTS = 12
PAUSE_SECONDS = 5
CANDIDATE_REF = "refs/rui/selected-candidate"


class Stale(Exception):
    """GitHub did not rebuild the PR merge on main's head in time."""


def snapshot(api, repo, number, head):
    main = api("GET", f"repos/{repo}/branches/main")["commit"]["sha"]
    pr = api("GET", f"repos/{repo}/pulls/{number}")
    if pr["head"]["sha"] != head:
        raise Stale(f"PR #{number} moved to {pr['head']['sha'][:12]}; this run checks {head[:12]}")
    if pr["mergeable"] is False:
        raise Stale(f"PR #{number} conflicts with main {main[:12]}; merge main into it")
    merge = pr.get("merge_commit_sha")
    if merge and pr["mergeable"] is not None:
        parents = [p["sha"] for p in api("GET", f"repos/{repo}/commits/{merge}")["parents"]]
        if parents == [main, head]:
            return merge, main, pr
    return None, main, pr


def fresh_merge(api, repo, number, head, sleep=time.sleep):
    problem = "it did not rebuild the merge"
    for attempt in range(ATTEMPTS):
        if attempt:
            sleep(PAUSE_SECONDS)
        try:
            merge, main, _ = snapshot(api, repo, number, head)
            if merge:
                return merge, main
        except subprocess.CalledProcessError as error:
            problem = f"the API failed: {(error.stderr or '').strip()[:300]}"
        except json.JSONDecodeError as error:
            problem = f"the API answered with invalid JSON: {error}"
    raise Stale(f"GitHub did not give PR #{number} a merge on main within "
                f"{ATTEMPTS * PAUSE_SECONDS} s ({problem}); rerun the plan job")


def git(*arguments, **options):
    return subprocess.run(["git", *arguments], check=True, text=True, capture_output=True,
                          timeout=35, **options).stdout.strip()


def digest(path):
    with path.open("rb") as bundle:
        return hashlib.file_digest(bundle, "sha256").hexdigest()


STACK_DEPTH = 10


def require_main(api, repo, pr):
    """Accept a PR on main, or one stacked on open PRs whose chain reaches main.

    A stacked branch contains every layer below it, so its merge onto main is the tree main
    becomes once the stack lands in order.
    """
    for _ in range(STACK_DEPTH):
        if pr["state"] != "open" or pr["base"]["repo"]["full_name"] != repo:
            raise Stale("The PR is closed or no longer targets this repository")
        if pr["base"]["ref"] == "main":
            return
        owner = repo.split("/")[0]
        below = api("GET", f"repos/{repo}/pulls?state=open&head={owner}:{pr['base']['ref']}")
        if len(below) != 1:
            raise Stale(f"The PR targets {pr['base']['ref']}, which is neither main nor an open PR's branch")
        compare = api("GET", f"repos/{repo}/compare/{below[0]['head']['sha']}...{pr['head']['sha']}")
        if compare["behind_by"]:
            raise Stale(f"The PR is behind {pr['base']['ref']}; merge its base branch into it")
        pr = below[0]
    raise Stale(f"The PR stack is deeper than {STACK_DEPTH} layers")


def local_merge(api, repo, number, main, head, pr, bundle):
    require_main(api, repo, pr)
    if not all(isinstance(sha, str) and COMMIT.fullmatch(sha) for sha in (main, head)) or not number.isdecimal():
        raise Stale("Invalid source identity for the local candidate")
    candidate = local_merge_trees(main, {int(number): head}).get(int(number))
    if candidate is None or candidate.state == "unavailable":
        raise OSError("Git could not calculate the local merge tree")
    if candidate.state == "moved":
        raise Stale("The fetched PR head moved before planning")
    if candidate.state == "conflict":
        raise Stale(f"PR #{number} conflicts with main {main[:12]}; merge main into it")
    tree = candidate.tree
    instant = git("show", "-s", "--format=%ct", main)
    identity = {"GIT_AUTHOR_NAME": "Rui CI", "GIT_AUTHOR_EMAIL": "ci@rui.invalid",
                "GIT_COMMITTER_NAME": "Rui CI", "GIT_COMMITTER_EMAIL": "ci@rui.invalid",
                "GIT_AUTHOR_DATE": f"@{instant} +0000", "GIT_COMMITTER_DATE": f"@{instant} +0000"}
    commit = git("-c", "commit.gpgsign=false", "commit-tree", tree, "-p", main, "-p", head,
                 input=f"Qualify PR #{number} on main\n", env=dict(os.environ, **identity))
    git("update-ref", CANDIDATE_REF + "/merge", commit)
    git("bundle", "create", str(bundle), CANDIDATE_REF + "/merge", "^" + main, "^" + head)
    bundle_sha = digest(bundle)
    preview, final_main, final_pr = snapshot(api, repo, number, head)
    require_main(api, repo, final_pr)
    if final_main != main:
        raise Stale("Main moved while preparing a local candidate; rerun the plan job")
    if preview:
        return {"ref": preview, "base": main}
    print(f"Locally merged {head} into main {main} as {commit} with tree {tree}", file=sys.stderr)
    return {"ref": commit, "base": main, "head": head, "tree": tree, "bundle": bundle_sha}


def prepare(api, repo, number, head, bundle):
    pr = None
    try:
        merge, base, pr = snapshot(api, repo, number, head)
        if merge:
            return {"ref": merge, "base": base}
        return local_merge(api, repo, number, base, head, pr, bundle)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, KeyError) as failure:
        if pr and pr["base"]["ref"] != "main":
            raise Stale(f"Could not merge the stacked PR onto main locally ({type(failure).__name__}: {failure})")
        print(f"Local candidate unavailable ({type(failure).__name__}); waiting for GitHub's preview", file=sys.stderr)
        merge, base = fresh_merge(api, repo, number, head)
        return {"ref": merge, "base": base}


def restore(bundle, *, ref, base, head, tree, checksum):
    if not all(isinstance(sha, str) and COMMIT.fullmatch(sha) for sha in (ref, base, head, tree)):
        raise Stale("Invalid candidate identity")
    if digest(bundle) != checksum:
        raise Stale("Candidate bundle digest mismatch")
    git("fetch", "--no-tags", "--filter=blob:none", "--depth=1", "origin", base, head)
    git("bundle", "verify", str(bundle))
    git("fetch", str(bundle), f"{CANDIDATE_REF}/merge:{CANDIDATE_REF}/merge")
    actual = git("show", "-s", "--format=%H %T %P", CANDIDATE_REF + "/merge")
    if actual != f"{ref} {tree} {base} {head}":
        raise Stale("Candidate bundle commit, tree or ordered parents differ from the plan")
    git("checkout", "--detach", ref)


def download_bundle(api, repo, run, artifact, bundle):
    if not run.isdecimal() or not artifact.isdecimal():
        raise Stale("Invalid candidate run or artifact identity")
    endpoint = f"repos/{repo}/actions/artifacts/{artifact}"
    metadata = api("GET", endpoint)
    if metadata["workflow_run"]["id"] != int(run) or metadata["expired"]:
        raise Stale("The plan's candidate artifact is unavailable in this run")
    archive = bundle.with_suffix(".zip")
    with archive.open("wb") as output:
        subprocess.run(["gh", "api", endpoint + "/zip"], check=True, stdout=output, timeout=35)
    unpack_bundle(archive, bundle)


def unpack_bundle(archive, bundle):
    with zipfile.ZipFile(archive) as uploaded:
        if uploaded.namelist() != ["candidate.bundle"]:
            raise Stale("The candidate artifact does not contain exactly one bundle")
        with uploaded.open("candidate.bundle") as source, bundle.open("wb") as target:
            shutil.copyfileobj(source, target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True)
    parser.add_argument("--restore", action="store_true")
    args = parser.parse_args()
    try:
        if args.restore:
            receipt = json.loads(os.environ["CANDIDATE_RECEIPT"])
            download_bundle(github, os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_RUN_ID"],
                            os.environ["CANDIDATE_ARTIFACT"], args.bundle)
            restore(args.bundle, ref=os.environ["CANDIDATE_REF"], base=receipt["base"],
                    head=os.environ["CANDIDATE_HEAD"], tree=receipt["tree"], checksum=receipt["bundle"])
            return 0
        receipt = prepare(github, os.environ["GITHUB_REPOSITORY"], os.environ["PR_NUMBER"],
                          os.environ["HEAD_SHA"], args.bundle)
        if "bundle" not in receipt:
            git("fetch", "--no-tags", "--filter=blob:none", "--depth=2", "origin", receipt["ref"])
        git("checkout", "--detach", receipt["ref"])
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"ref={receipt['ref']}", file=output)
            if "bundle" in receipt:
                print("local=" + json.dumps(receipt, separators=(",", ":")), file=output)
    except (Stale, OSError, KeyError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        print(f"::error::{error}", file=sys.stderr)
        return 1
    print(f"Candidate {receipt['ref']} merges the PR into main {receipt['base']}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
