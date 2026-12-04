"""Reuse a completed Promote policy job's exact formal-model result."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

import build_artifact
import git_command


WORKFLOW = ".github/workflows/promote.yml"
POLICY_JOB = "qualify / selected / policy"
PUBLISH_STEP = "Publish freshly verified formal results"
RESULT = "formal-result.json"
LIMIT = 16 * 1024
INPUTS = ("tests/formal", "tests/ci/formal_evidence.py", "tests/ci/test_formal_models.py", "tests/ci/test_formal_evidence.py",
          "tests/ci/policy_suite.py", "tests/ci/build_artifact.py", "tests/ci/git_command.py",
          "tests/ci/requirements.txt", "tests/integration/requirements.txt", ".github/actions/policy",
          ".github/workflows/check.yml", ".github/workflows/qualification-tier.yml", WORKFLOW)
OPTIONAL_ERRORS = (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, zipfile.BadZipFile)


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def identity(check):
    jar = build_artifact.digest(check.tla2tools())
    if jar != check.TLC_SHA256:
        raise ValueError("formal reuse requires the pinned TLC")
    java = Path(shutil.which(os.environ.get("JAVA", "java"))).resolve()
    runtime = java.parent.parent
    return {
        "inputs": git_command.git("ls-tree", "HEAD", "--", *INPUTS),
        "image": [os.environ["ImageOS"], os.environ["ImageVersion"], os.environ["RUNNER_ARCH"]],
        "python": sys.version,
        "tlc": jar,
        "java": [build_artifact.digest(path) for path in
                 (java, runtime / "release", runtime / "lib/modules", runtime / "lib/server/libjvm.so")],
        "java_options": [os.environ.get(key) for key in ("JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS")],
        "cases": {
            "models": [name for name, *_ in check.CHECKS],
            "findings": [[name, invariant] for name, _, _, _, known in check.CHECKS for invariant in known],
            "mutations": [[switch, config, expected] for _, switch, config, expected in check.MUTATIONS],
        },
    }


def trusted_run(run, producer, repository_id, source, consumer_id):
    return (producer["id"] != consumer_id
            and producer["head_branch"] == run["head_branch"] == "main"
            and producer["head_sha"] == run["head_sha"] != source
            and producer["repository_id"] == producer["head_repository_id"] == repository_id
            and run["repository"]["id"] == run["head_repository"]["id"] == repository_id
            and run["path"] == WORKFLOW and run["event"] in ("schedule", "workflow_dispatch")
            and run["status"] == "completed" and run["run_attempt"] == 1
            and subprocess.run(["git", "merge-base", "--is-ancestor", run["head_sha"], source],
                               capture_output=True).returncode == 0)


def published_by_policy(jobs, created):
    return any(job["name"] == POLICY_JOB and job["conclusion"] == "success"
               and any(step["name"] == PUBLISH_STEP and step["conclusion"] == "success"
                       and step["started_at"] <= created <= step["completed_at"] for step in job["steps"])
               for job in jobs)


def verified_archive(archive, digest, expected):
    try:
        if "sha256:" + build_artifact.digest(archive) != digest:
            return False
        with zipfile.ZipFile(archive) as zipped:
            if zipped.namelist() != [RESULT] or not 0 < zipped.getinfo(RESULT).file_size <= LIMIT:
                return False
            found = json.loads(zipped.read(RESULT))
            return isinstance(found, dict) and found.get("passed") is True and found == expected
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile):
        return False


def restored(name, inputs, source, environment):
    repository_id = int(environment["GITHUB_REPOSITORY_ID"])
    consumer_id = int(environment["GITHUB_RUN_ID"])
    api_root = f"repos/{environment['GITHUB_REPOSITORY']}/actions"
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
        if not trusted_run(run, producer, repository_id, source, consumer_id):
            continue
        if git_command.git("ls-tree", run["head_sha"], "--", *INPUTS) != inputs["inputs"]:
            continue
        jobs = build_artifact.api(f"{api_root}/runs/{run_id}/attempts/1/jobs?per_page=100", timeout=5)["jobs"]
        if not published_by_policy(jobs, artifact["created_at"]):
            continue
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "result.zip"
            build_artifact.download_artifact(f"{api_root}/artifacts/{artifact['id']}/zip", archive, opportunistic=True)
            expected = {"inputs": inputs, "source": run["head_sha"], "run": run_id, "passed": True}
            if not verified_archive(archive, digest, expected):
                continue
        print(f"Formal models, known findings and mutations verified by Promote run {run_id} "
              f"on {run['head_sha']}", flush=True)
        return True
    return False


def previous(check, environment):
    if (environment.get("RUI_CI_VERIFIED_FORMAL") != "true"
            or environment.get("GITHUB_REF") != "refs/heads/main"
            or environment.get("GITHUB_RUN_ATTEMPT") != "1"
            or environment.get("GITHUB_EVENT_NAME") not in ("schedule", "workflow_dispatch")):
        return False, None
    claim = None
    try:
        source = git_command.git("rev-parse", "HEAD")
        if source != environment["GITHUB_SHA"]:
            raise ValueError("formal evidence requires the checked-out main candidate")
        inputs = identity(check)
        name = "rui-formal-verified-v1-" + hashlib.sha256(encode(inputs).encode()).hexdigest()
        claim = name, {"inputs": inputs, "source": source, "run": int(environment["GITHUB_RUN_ID"]), "passed": True}
        return restored(name, inputs, source, environment), claim
    except OPTIONAL_ERRORS as error:
        print(f"Formal result lookup failed ({type(error).__name__}); run all cases.", flush=True)
        return False, claim


def publish(claim, results, environment):
    if results or claim is None:
        return
    name, receipt = claim
    try:
        (Path(environment["RUNNER_TEMP"]) / RESULT).write_text(encode(receipt))
        with open(environment["GITHUB_OUTPUT"], "a") as output:
            print(f"formal-artifact={name}", file=output)
    except OPTIONAL_ERRORS as error:
        print(f"Formal result publication unavailable ({type(error).__name__}).", flush=True)


def verify(check):
    reused, claim = previous(check, os.environ)
    if reused:
        return []
    results = check.failures(workers=2)
    publish(claim, results, os.environ)
    return results
