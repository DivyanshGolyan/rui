"""Verify a completed main policy job's immutable acceptance receipt."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

import build_artifact
import git_command


WORKFLOW = ".github/workflows/promote.yml"
POLICY_JOB = "qualify / selected / policy"
LIMIT = 16 * 1024
OPTIONAL_ERRORS = (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, zipfile.BadZipFile)


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def trusted_run(run, producer, repository_id, source, consumer_id, *, shallow_candidate=False):
    return (producer["id"] != consumer_id
            and producer["head_branch"] == run["head_branch"] == "main"
            and producer["head_sha"] == run["head_sha"] != source
            and producer["repository_id"] == producer["head_repository_id"] == repository_id
            and run["repository"]["id"] == run["head_repository"]["id"] == repository_id
            and run["path"] == WORKFLOW and run["event"] in ("schedule", "workflow_dispatch")
            and run["status"] == "completed" and run["run_attempt"] == 1
            and (shallow_candidate or subprocess.run(["git", "merge-base", "--is-ancestor", run["head_sha"], source],
                                                     capture_output=True).returncode == 0))


def producer_tree(source, paths, repository, shallow_candidate):
    if not shallow_candidate:
        return git_command.git("ls-tree", source, "--", *paths)
    try:
        return git_command.git("ls-tree", source, "--", *paths, env=dict(os.environ, GIT_NO_LAZY_FETCH="1"))
    except subprocess.CalledProcessError:
        pass
    # The PR checks out only the candidate and its parents. Look up the
    # producer's exact tree without changing the candidate's shallow history.
    with tempfile.TemporaryDirectory(prefix="rui-policy-tree-") as directory:
        git_command.git("init", "--bare", cwd=directory)
        subprocess.run(["git", "fetch", "--depth=1", "--filter=blob:none", "--no-tags", "--no-write-fetch-head",
                        f"https://github.com/{repository}.git", source], cwd=directory, check=True,
                       capture_output=True, timeout=8)
        return git_command.git("ls-tree", source, "--", *paths, cwd=directory)


def published_by_policy(jobs, created, step_name):
    return any(job["name"] == POLICY_JOB and job["conclusion"] == "success"
               and any(step["name"] == step_name and step["conclusion"] == "success"
                       and step["started_at"] <= created <= step["completed_at"] for step in job["steps"])
               for job in jobs)


def verified_archive(archive, digest, expected, entry):
    try:
        if "sha256:" + build_artifact.digest(archive) != digest:
            return False
        with zipfile.ZipFile(archive) as zipped:
            if zipped.namelist() != [entry] or not 0 < zipped.getinfo(entry).file_size <= LIMIT:
                return False
            found = json.loads(zipped.read(entry))
            return isinstance(found, dict) and found.get("passed") is True and found == expected
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile):
        return False


def restored(name, inputs, source, environment, *, paths, step_name, entry, shallow_candidate=False):
    repository_id = int(environment["GITHUB_REPOSITORY_ID"])
    consumer_id = int(environment["GITHUB_RUN_ID"])
    repository = environment["GITHUB_REPOSITORY"]
    api_root = f"repos/{repository}/actions"
    artifacts = build_artifact.api(f"{api_root}/artifacts?name={name}&per_page=5", timeout=5)["artifacts"]
    for artifact in artifacts:
        producer = artifact.get("workflow_run")
        digest = artifact.get("digest") or ""
        if (not producer or artifact["expired"] or artifact["name"] != name
                or not 0 < artifact["size_in_bytes"] <= LIMIT
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest)):
            continue
        run_id = producer["id"]
        run = build_artifact.api(f"{api_root}/runs/{run_id}", timeout=5)
        if not trusted_run(run, producer, repository_id, source, consumer_id, shallow_candidate=shallow_candidate):
            continue
        jobs = build_artifact.api(f"{api_root}/runs/{run_id}/attempts/1/jobs?per_page=100", timeout=5)["jobs"]
        if not published_by_policy(jobs, artifact["created_at"], step_name):
            continue
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "result.zip"
            build_artifact.download_artifact(f"{api_root}/artifacts/{artifact['id']}/zip", archive, opportunistic=True)
            expected = {"inputs": inputs, "source": run["head_sha"], "run": run_id, "passed": True}
            if not verified_archive(archive, digest, expected, entry):
                continue
        if producer_tree(run["head_sha"], paths, repository, shallow_candidate) != inputs["inputs"]:
            continue
        print(f"{entry} verified by Promote run {run_id} on {run['head_sha']}", flush=True)
        return True
    return False


def publish(claim, results, environment, *, entry, output_key):
    if results or claim is None:
        return
    name, receipt = claim
    try:
        (Path(environment["RUNNER_TEMP"]) / entry).write_text(encode(receipt))
        with open(environment["GITHUB_OUTPUT"], "a") as output:
            print(f"{output_key}={name}", file=output)
    except OPTIONAL_ERRORS as error:
        print(f"{entry} publication unavailable ({type(error).__name__}).", flush=True)
