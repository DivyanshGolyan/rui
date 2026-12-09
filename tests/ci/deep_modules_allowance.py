#!/usr/bin/env python3
import re
import subprocess
import sys
from pathlib import Path

from caller_errors import git

ROOT = Path(__file__).resolve().parents[2]
ALLOWANCE = "tests/ci/deep_modules.allow"
DIAGNOSTIC = "tests/ci/deep_modules/Diagnostic.zig"
RULES = "tests/ci/deep_modules"
# The file that holds each lint's rule. A file holding two rules rewrites both when it changes.
RULE_FILES = {
    "ModuleCycle.zig": ("module-cycle",),
    "Tangle.zig": ("tangle",),
    "FieldLeak.zig": ("field-leak",),
    "Setters.zig": ("hand-set-flag", "scattered-transition"),
    "Shallow.zig": ("shallow-module",),
    "Shell.zig": ("shell-state", "core-read"),
    "ShellDecision.zig": ("shell-decision",),
}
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


def growth(trusted, current, known=None, rewritten=frozenset()):
    """Each lint whose allowance grew past trusted main. A lint the merge base lacks, or whose rule this
    change rewrites, may take any count: its findings moved because the rule moved, not the code."""
    if trusted is None:
        return []
    before, after = sizes(trusted), sizes(current)
    failures = []
    for lint, (count, members) in sorted(after.items()):
        if known is not None and lint not in known:
            continue
        if lint in rewritten:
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


def trusted_text(root, base):
    if not git(root, "ls-tree", "--name-only", base, "--", ALLOWANCE):
        return None
    return git(root, "show", f"{base}:{ALLOWANCE}")


def known_lints(root, base):
    if not git(root, "ls-tree", "--name-only", base, "--", DIAGNOSTIC):
        return None
    return lint_names(git(root, "show", f"{base}:{DIAGNOSTIC}"))


def code(source):
    """A Zig source without its comment lines and spacing: what a rule does, not how it is described."""
    return [" ".join(line.split()) for line in source.splitlines() if line.strip() and not line.strip().startswith("//")]


def rewritten_rules(root, base):
    """The lints whose rule this change rewrites: those whose rule file's code changed since the merge base."""
    lints = set()
    for name, owned in RULE_FILES.items():
        path = f"{RULES}/{name}"
        before = git(root, "show", f"{base}:{path}") if git(root, "ls-tree", "--name-only", base, "--", path) else ""
        after = (root / path).read_text() if (root / path).is_file() else ""
        if code(before) != code(after):
            lints |= set(owned)
    return lints


def check(root=ROOT, base=None):
    if base is None:
        base = git(root, "merge-base", "HEAD", "origin/main")
    trusted = trusted_text(root, base)
    current = (root / ALLOWANCE).read_text()
    return base, trusted, growth(trusted, current, known_lints(root, base), rewritten_rules(root, base))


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
