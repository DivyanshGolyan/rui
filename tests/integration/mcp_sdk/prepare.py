#!/usr/bin/env python3
import os
import pathlib
import shutil
import subprocess
import sys

FIXTURE = pathlib.Path(__file__).resolve().parent
PREPARE = f"python3 {FIXTURE.relative_to(FIXTURE.parents[2])}/prepare.py"
PROBE = "await import('@modelcontextprotocol/server'); await import('zod');"


def ready(env=None):
    probe = subprocess.run(["node", "--input-type=module", "-e", PROBE], cwd=FIXTURE, env=env,
                           capture_output=True, text=True, timeout=30)
    return probe.returncode == 0


def available(ci, env=None):
    environment = os.environ if env is None else env
    if not shutil.which("node", path=environment.get("PATH")):
        assert not ci, "CI requires Node for the real MCP SDK fixture"
        print("SKIP real MCP SDK: node not installed locally")
        return False
    if not ready(environment):
        assert not ci, f"the real MCP SDK fixture is not installed; run {PREPARE} first"
        print(f"SKIP real MCP SDK: not installed; run {PREPARE}")
        return False
    return True


def main():
    subprocess.run(["npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund"], cwd=FIXTURE, check=True)
    if not ready():
        sys.exit(f"{FIXTURE}: npm ci finished but the SDK does not import")
    print(f"real MCP SDK fixture ready in {FIXTURE}")


if __name__ == "__main__":
    main()
