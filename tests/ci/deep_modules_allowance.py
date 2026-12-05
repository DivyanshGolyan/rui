#!/usr/bin/env python3
import re
import subprocess
import sys
from pathlib import Path

from caller_errors import git

ROOT = Path(__file__).resolve().parents[2]
ALLOWANCE = "tests/ci/deep_modules.allow"
DIAGNOSTIC = "tests/ci/deep_modules/Diagnostic.zig"
ROLES = "src/logic_tests.zig"
CIRCLES = ("tangle", "module-cycle")


def entries(text):
    found = set()
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        lint, _, key = line.partition(" ")
        key = key.strip()
        if not lint or not key:
            raise ValueError(f"{ALLOWANCE}:{number}: expected `<lint> <key>`")
        found.add((lint, key))
    return found


def sizes(text):
    totals = {}
    for lint, key in entries(text):
        count, members = totals.get(lint, (0, 0))
        if lint in CIRCLES:
            members += key.count(",") + 1
        totals[lint] = (count + 1, members)
    return totals


def lint_names(source):
    match = re.search(r"pub const Lint = enum \{(.*?)\n\s*(?:///|pub fn|\};)", source, re.S)
    if match is None:
        return None
    return {quoted or bare for quoted, bare in re.findall(r'^\s*(?:@"([^"]+)"|([A-Za-z_]\w*)),\s*$', match.group(1), re.M)}


def growth(trusted, current, known=None):
    if trusted is None:
        return []
    before, after = sizes(trusted), sizes(current)
    failures = []
    for lint, (count, members) in sorted(after.items()):
        if known is not None and lint not in known:
            continue
        base_count, base_members = before.get(lint, (0, 0))
        grew = []
        if lint not in CIRCLES and count > base_count:
            grew.append(f"entries {base_count} -> {count}")
        if lint in CIRCLES and members > base_members:
            grew.append(f"members {base_members} -> {members}")
        if grew:
            failures.append(
                f"{lint}: the allowance grew past trusted main ({', '.join(grew)}); "
                "fix the finding instead of allowing it (AGENTS.md, Deep modules)")
    return failures


def shells(source):
    """The files in the `shells` list of src/logic_tests.zig, or None when the list is missing."""
    match = re.search(r"^const shells = \.\{(.*?)\};", source, re.S | re.M)
    if match is None:
        return None
    return set(re.findall(r'"([^"]+\.zig)"', match.group(1)))


def dropped_shells(trusted, current, exists):
    """A shell on trusted main may leave the list only with its file: the shell lints take no
    allow entries, so leaving the list is the only way to hide a finding."""
    if trusted is None:
        return []
    after = shells(current)
    if after is None:
        return [f"{ROLES}: the `shells` list is missing; the shell lints check the files it names"]
    return [f"{ROLES}: `{name}` left the `shells` list while src/{name} still exists; fix its "
            "shell-state and core-read findings instead (AGENTS.md, Deep modules)"
            for name in sorted(trusted - after) if exists(name)]


def trusted_text(root, base):
    if not git(root, "ls-tree", "--name-only", base, "--", ALLOWANCE):
        return None
    return git(root, "show", f"{base}:{ALLOWANCE}")


def known_lints(root, base):
    if not git(root, "ls-tree", "--name-only", base, "--", DIAGNOSTIC):
        return None
    return lint_names(git(root, "show", f"{base}:{DIAGNOSTIC}"))


def check(root=ROOT, base=None):
    if base is None:
        base = git(root, "merge-base", "HEAD", "origin/main")
    trusted = trusted_text(root, base)
    failures = growth(trusted, (root / ALLOWANCE).read_text(), known_lints(root, base))
    listed = trusted_shells(root, base)
    if listed is not None:
        failures += dropped_shells(listed, (root / ROLES).read_text(), lambda name: (root / "src" / name).exists())
    return base, trusted, failures


def trusted_shells(root, base):
    if not git(root, "ls-tree", "--name-only", base, "--", ROLES):
        return None
    return shells(git(root, "show", f"{base}:{ROLES}"))


def main():
    try:
        base, trusted, failures = check()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f"deep-modules allowance check failed: {error}", file=sys.stderr)
        return 1
    if failures:
        print("deep-modules allowance check failed:\n" + "\n".join(f"  {failure}" for failure in failures),
              file=sys.stderr)
        return 1
    if trusted is None:
        print(f"deep-modules allowance: {ALLOWANCE} is absent at {base}; bootstrap run, nothing to compare")
    else:
        print("deep-modules allowance: no growth past trusted main")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
