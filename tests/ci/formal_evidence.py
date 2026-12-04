"""Reuse a completed Promote policy job's exact formal-model result."""

import hashlib
import os
from pathlib import Path
import shutil
import sys

import build_artifact
import git_command
import policy_evidence


PUBLISH_STEP = "Publish freshly verified formal results"
RESULT = "formal-result.json"
INPUTS = ("tests/formal", "tests/ci/formal_evidence.py", "tests/ci/test_formal_models.py", "tests/ci/test_formal_evidence.py",
          "tests/ci/policy_suite.py", "tests/ci/build_artifact.py", "tests/ci/git_command.py", "tests/ci/policy_evidence.py",
          "tests/ci/requirements.txt", "tests/integration/requirements.txt", ".github/actions/policy",
          ".github/workflows/check.yml", ".github/workflows/qualification-tier.yml", policy_evidence.WORKFLOW)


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
        name = "rui-formal-verified-v1-" + hashlib.sha256(policy_evidence.encode(inputs).encode()).hexdigest()
        claim = name, {"inputs": inputs, "source": source, "run": int(environment["GITHUB_RUN_ID"]), "passed": True}
        return policy_evidence.restored(name, inputs, source, environment, paths=INPUTS,
                                        step_name=PUBLISH_STEP, entry=RESULT), claim
    except policy_evidence.OPTIONAL_ERRORS as error:
        print(f"Formal result lookup failed ({type(error).__name__}); run all cases.", flush=True)
        return False, claim


def verify(check):
    reused, claim = previous(check, os.environ)
    if reused:
        return []
    results = check.failures(workers=2)
    policy_evidence.publish(claim, results, os.environ, entry=RESULT, output_key="formal-artifact")
    return results
