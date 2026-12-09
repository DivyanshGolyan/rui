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
# The code the lints measure.
SOURCES = "src"
# The file that holds each lint's rule. A file holding two rules rewrites both when it changes.
RULE_FILES = {
    "ModuleCycle.zig": ("module-cycle",),
    "Tangle.zig": ("tangle",),
    "FieldLeak.zig": ("field-leak",),
    "Setters.zig": ("hand-set-flag", "scattered-transition"),
    "Shallow.zig": ("shallow-module",),
    "Shell.zig": ("shell-state", "core-read"),
    "ShellDecision.zig": ("shell-decision", "shell-root"),
}
CIRCLES = ("tangle", "module-cycle")
# Lints whose entries end with the finding's size; an allowed size may shrink but never grow.
MEASURED = ("shell-decision", "shell-root")
REASONED = ("shell-root",)


def finding(lint):
    return "shell-decision" if lint in REASONED else lint


def measured(text):
    """Each measured entry's allowed size, by (lint, key). A file written before sizes were recorded has none; once
    any measured entry carries one, every measured entry must (the same `[0-9]+` grammar the lint reads)."""
    found = {}
    seen = set()
    unsized = []
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        lint, _, rest = line.partition(" ")
        rest = rest.strip()
        if not lint or not rest:
            raise ValueError(f"{ALLOWANCE}:{number}: expected `<lint> <key>`")
        size = None
        if lint in REASONED:
            match = re.fullmatch(r"(\S+)\s+([0-9]+)\s+\S.*", rest)
            if match is None:
                raise ValueError(f"{ALLOWANCE}:{number}: expected `{lint} <key> <count> <reason>`")
            rest, size = match.group(1), int(match.group(2))
        elif lint in MEASURED:
            key, _, last = rest.rpartition(" ")
            if key.strip() and re.fullmatch(r"[0-9]+", last):
                rest, size = key.strip(), int(last)
            else:
                unsized.append(number)
        if (finding(lint), rest) in seen:
            raise ValueError(f"{ALLOWANCE}:{number}: `{finding(lint)} {rest}` is already listed; one entry per finding")
        seen.add((finding(lint), rest))
        found[(lint, rest)] = size
    if unsized and any(size is not None for size in found.values()):
        raise ValueError(f"{ALLOWANCE}:{unsized[0]}: expected `<lint> <key> <count>` with a decimal count")
    return found


def entries(text):
    return set(measured(text))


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
    failures = measure_growth(measured(trusted), measured(current), known, rewritten)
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


def measure_growth(before, after, known=None, rewritten=frozenset()):
    """A measured entry whose size grew past trusted main, and a measured lint whose total size grew.
    A lint trusted main recorded without sizes compares by entry count alone."""
    failures = []
    for lint in MEASURED:
        if (known is not None and lint not in known) or lint in rewritten:
            continue
        old = {key: size for (other, key), size in before.items() if other == lint and size is not None}
        new = {key: size for (other, key), size in after.items() if other == lint and size is not None}
        if not old:
            continue
        for key, size in sorted(new.items()):
            if key in old and size > old[key]:
                failures.append(f"{lint} {key}: grew past trusted main ({old[key]} -> {size}); "
                                "move its new decisions into a core instead")
        if sum(new.values()) > sum(old.values()):
            failures.append(f"{lint}: allowed size grew past trusted main ({sum(old.values())} -> {sum(new.values())})")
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


def mixed(rewritten, sources):
    """A change that rewrites a rule lets that lint's entries grow, so it may not also change the code the lint
    measures: then every count it moves is the rule's doing, and code changes always meet the ratchet."""
    if not rewritten or not sources:
        return []
    shown = ", ".join(sources[:3]) + (f" and {len(sources) - 3} more" if len(sources) > 3 else "")
    return [f"{', '.join(sorted(rewritten))}: a change to a lint's rule may not also change {SOURCES}/ ({shown}); "
            "land the code change on its own so the allowance holds it"]


def changed_sources(root, base):
    listed = git(root, "diff", "--name-only", base, "--", SOURCES)
    return listed.splitlines() if listed else []


def check(root=ROOT, base=None):
    if base is None:
        base = git(root, "merge-base", "HEAD", "origin/main")
    trusted = trusted_text(root, base)
    current = (root / ALLOWANCE).read_text()
    rewritten = rewritten_rules(root, base)
    failures = growth(trusted, current, known_lints(root, base), rewritten)
    return base, trusted, mixed(rewritten, changed_sources(root, base)) + failures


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
