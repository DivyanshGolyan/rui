"""Check the TypeScript source and real no-binary client tests in policy."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess

import build_artifact
import policy_evidence
import git_command


PUBLISH_STEP = "Publish freshly verified TypeScript policy results"
RESULT = "typescript-result.json"
INPUTS = ("clients/ts", "release/platforms.json", "openapi.json", "README.md", "docs/integrating-rui.md", ".npmrc", "clients/.npmrc",
          ".github/actions/policy", ".github/actions/setup/action.yml", ".github/actions/setup/fixtures",
          ".github/workflows/check.yml", ".github/workflows/qualification-tier.yml", policy_evidence.WORKFLOW,
          "tests/ci/typescript_policy.py", "tests/ci/policy_evidence.py", "tests/ci/build_artifact.py",
          "tests/ci/git_command.py")
INSTALL = ("npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund")
CHECKS = (("npm", "run", "check"), ("npm", "test"))


def identity(environment, source):
    return {
        "inputs": git_command.git("ls-tree", source, "--", *INPUTS),
        "image": [environment[key] for key in ("ImageOS", "ImageVersion", "RUNNER_ARCH")],
        "tools": {tool: build_artifact.digest(shutil.which(tool)) for tool in ("node", "npm", "openssl")},
        "npm_version": subprocess.check_output(["npm", "--version"], text=True, timeout=5).strip(),
        "options": hashlib.sha256(policy_evidence.encode({key: environment.get(key) for key in
                                                           ("NODE_OPTIONS", "NODE_PATH", "TZ", "LANG", "LC_ALL")}).encode()).hexdigest(),
        "checks": [list(command) for command in (INSTALL, *CHECKS)],
    }


def clean_inputs():
    return git_command.is_clean(Path.cwd(), paths=INPUTS)


def clean_source():
    try:
        if clean_inputs():
            return git_command.git("rev-parse", "HEAD")
        print("TypeScript policy inputs differ from HEAD. Cannot use evidence.", flush=True)
    except (OSError, subprocess.SubprocessError, UnicodeError) as error:
        print(f"Cannot verify the TypeScript checkout ({error}).", flush=True)
    return None


def matches_checkout(claim):
    if claim is None:
        return False
    _, receipt = claim
    return clean_source() == receipt["source"]


def previous(environment, *, verify_pr=False):
    if environment.get("RUI_BINARY"):
        return None, None
    if verify_pr:
        if environment.get("GITHUB_EVENT_NAME") != "pull_request":
            return None, None
    elif (environment.get("RUI_CI_VERIFIED_TYPESCRIPT") != "true" or environment.get("GITHUB_REF") != "refs/heads/main"
          or environment.get("GITHUB_RUN_ATTEMPT") != "1"
          or environment.get("GITHUB_EVENT_NAME") not in ("schedule", "workflow_dispatch")):
        return None, None
    source = clean_source()
    if source is None:
        return None, None
    claim = None
    try:
        if not verify_pr and source != environment["GITHUB_SHA"]:
            raise ValueError("TypeScript evidence requires the checked-out main candidate")
        inputs = identity(environment, source)
        digest = hashlib.sha256(policy_evidence.encode(inputs).encode()).hexdigest()
        name = "rui-typescript-verified-v1-" + digest
        if not verify_pr:
            claim = name, {"inputs": inputs, "source": source, "run": int(environment["GITHUB_RUN_ID"]), "passed": True}
        reused = policy_evidence.restored(name, inputs, source, environment, paths=INPUTS,
                                           step_name=PUBLISH_STEP, entry=RESULT, shallow_candidate=verify_pr)
    except policy_evidence.OPTIONAL_ERRORS as error:
        print(f"TypeScript result lookup failed ({type(error).__name__}); run all cases.", flush=True)
        reused = False
    if not verify_pr and not matches_checkout(claim):
        return None, None
    return (source, None) if reused else (None, claim)


def verified_pr_checkout(environment, source):
    return (environment.get("GITHUB_EVENT_NAME") == "pull_request" and not environment.get("RUI_BINARY")
            and environment.get("RUI_VERIFIED_TYPESCRIPT_SOURCE") == source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-pr", action="store_true", help="Check only for earlier trusted evidence on this PR checkout")
    if parser.parse_args().verify_pr:
        source, _ = previous(os.environ, verify_pr=True)
        if source:
            with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                print(f"reused-source={source}", file=output)
        return 0
    if os.environ.get("RUI_VERIFIED_TYPESCRIPT_SOURCE") and verified_pr_checkout(os.environ, clean_source()):
        print("Use the checked TypeScript policy result for this PR candidate.", flush=True)
        return 0
    source, claim = previous(os.environ)
    if source:
        return 0
    client = Path("clients/ts")
    commands = CHECKS if (client / "node_modules").is_dir() else (INSTALL, *CHECKS)
    for command in commands:
        run = subprocess.run(command, cwd=client)
        if run.returncode:
            return run.returncode if run.returncode > 0 else 128 - run.returncode
    if matches_checkout(claim):
        policy_evidence.publish(claim, [], os.environ, entry=RESULT, output_key="typescript-artifact")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
