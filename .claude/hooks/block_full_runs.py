#!/usr/bin/env python3
import json
import re
import sys

BUILD = re.compile(r"""(?:^|[\s;&|(){}'"`])(?:\S*/)?zig\s+build\b([^;&|()'"`\n]*)""")
NAMED_RED = re.compile(r"""(?:^|[;&|(){}'"`])\s*(?:env\s+)?(?:\w+=\S*\s+)*RUI_CI_RED=\S+\s+"""
                       r"""(?:(?:\w+=\S*|env|time|timeout\s+\S+)\s+)*$""")
NAMED_PREFIX = re.compile(r"\s*(?:env\s+)?(?:\w+=\S*\s+)*RUI_CI_RED=\S+\s")
ON_THE_BOX = re.compile(r"""(?:^|(?<=[\s;&|('"]))(?:srun|sbatch|rui-box)\s(?:'[^']*'|"[^"]*"|[^;&|\n'"])*""")
MIRROR = re.compile(r"(?:pr-gates|nonroot-check)\.sh\b")


def refusal(command):
    command = re.sub(r"\\\n", " ", command)
    command = ON_THE_BOX.sub("", command)
    for match in BUILD.finditer(command):
        start = max(command.rfind(c, 0, match.start() + 1) for c in ";&|\n") + 1
        if NAMED_RED.search(command[start:match.start() + 1] + " "):
            continue
        words = match.group(1).split()
        steps = {word for word in words if not word.startswith("-")}
        if steps & {"check", "check-full"}:
            return "zig build " + " ".join(sorted(steps & {"check", "check-full"}))
        if "test" in steps and not any(word.startswith("-Dtest-filter=") for word in words):
            return "zig build test without -Dtest-filter"
    for match in MIRROR.finditer(command):
        start = max(command.rfind(c, 0, match.start()) for c in ";&|\n") + 1
        if not NAMED_PREFIX.match(command, start):
            return "a local mirror of CI"
    return None


def main():
    command = json.load(sys.stdin).get("tool_input", {}).get("command", "")
    reason = refusal(command)
    if reason:
        print(f"Refused {reason}: this machine is too small for it. "
              "Queue it on gossypium with srun, or run focused -Dtest-filter tests here. "
              "To diagnose a CI red, prefix the command with RUI_CI_RED=<run URL or issue>.", file=sys.stderr)
        raise SystemExit(2)


if __name__ == "__main__":
    main()
