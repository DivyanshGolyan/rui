"""Restore immutable build inputs from completed trusted main maintenance."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

from build_artifact import api, download_artifact
from historical_upgrade_artifact import trusted_run


RESTORE_ERRORS = (OSError, KeyError, TypeError, ValueError, RuntimeError, subprocess.SubprocessError, zipfile.BadZipFile)


def published_by_maintenance(jobs, created, publisher_jobs, step_name):
    return any(job["name"] in publisher_jobs and job["conclusion"] == "success"
               and any(step["name"] == step_name and step["conclusion"] == "success"
                       and step["started_at"] <= created <= step["completed_at"] for step in job["steps"])
               for job in jobs)


def restore(name, destination, *, max_archive, publisher_jobs, step_name, unpack):
    """Materialize one exact artifact from a completed trusted maintenance job."""
    repository = os.environ["GITHUB_REPOSITORY"]
    repo_id = int(os.environ["GITHUB_REPOSITORY_ID"])
    root = f"repos/{repository}/actions"
    artifacts = api(f"{root}/artifacts?name={name}&per_page=4", timeout=5)["artifacts"]
    for artifact in artifacts:
        workflow = artifact.get("workflow_run")
        checksum = artifact.get("digest") or ""
        if (artifact["name"] != name or artifact["expired"] or not 0 < artifact["size_in_bytes"] <= max_archive
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", checksum) or not workflow
                or workflow["head_branch"] != "main" or workflow["repository_id"] != repo_id
                or workflow["head_repository_id"] != repo_id or workflow["id"] == int(os.environ["GITHUB_RUN_ID"])):
            continue
        run_id = workflow["id"]
        run = api(f"{root}/runs/{run_id}", timeout=5)
        if run["status"] != "completed" or not trusted_run(run, repo_id, workflow["head_sha"]):
            continue
        jobs = api(f"{root}/runs/{run_id}/jobs?per_page=100", timeout=5)["jobs"]
        if not published_by_maintenance(jobs, artifact["created_at"], publisher_jobs, step_name):
            continue
        try:
            with tempfile.TemporaryDirectory(dir=destination.parent, prefix="rui-maintenance-download-") as directory:
                archive = Path(directory) / "inputs.zip"
                download_artifact(f"{root}/artifacts/{artifact['id']}/zip", archive, opportunistic=True)
                unpack(archive, checksum, destination)
            print(f"Verified maintenance artifact {artifact['id']} from main maintenance run {run_id}.")
            return True
        except RESTORE_ERRORS as error:
            print(f"::warning::Maintenance artifact {artifact['id']} unavailable ({type(error).__name__}).")
    return False
