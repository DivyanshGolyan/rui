#!/usr/bin/env python3
"""Keep CLI-owned failures classified without exposing Zig error names.

Inventory only src/cli.zig, src/cli_args.zig, src/cli_grammar.zig, src/client.zig,
src/preferences.zig, the host_start.zig compatibility shell and root-level src/caller_*.zig. The same predicate selects
candidate coverage and trusted sources. Pending can only shrink from the trusted
origin/main merge base: only the trusted tuple's names that occur in the trusted
CLI inventory remain eligible.

Closed error sets are also checked by caller_error.of at compile time. Errors
from other owners that widen to anyerror remain internal_unexpected, exit 1
(unclassified); adding a Host-internal error must not require a CLI catalog edit.
This is a source inventory, not transitive call-graph inference. Test blocks are
excluded; helpers outside test blocks remain in scope. Comments and strings are
never code.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import NamedTuple

ROOT = Path(__file__).resolve().parents[2]
CATALOG = "src/caller_error.zig"
CALLER = {"src/cli.zig", "src/cli_args.zig", "src/cli_grammar.zig"}
INVENTORY = CALLER | {"src/client.zig", "src/preferences.zig", "src/host_start.zig", "src/host_serve_runtime.zig"}
TOKEN = re.compile(
    r'//[^\n]*|\\\\[^\n]*|@"(?:\\.|[^"\\])*"|"(?:\\.|[^"\\])*"|'
    r"'(?:\\.|[^'\\])*'|@?[A-Za-z_][A-Za-z_0-9]*|=>|[^\s]"
)
NAME = re.compile(r"[A-Za-z_][A-Za-z_0-9]*\Z")


class Token(NamedTuple):
    text: str
    line: int


def lex(source):
    tokens = []
    line, end = 1, 0
    for match in TOKEN.finditer(source):
        line += source.count("\n", end, match.start())
        text = match.group()
        if not text.startswith(("//", "\\\\")):
            tokens.append(Token(text, line))
        line += text.count("\n")
        end = match.end()
    return tokens


def close_brace(tokens, start):
    depth = 0
    for i in range(start, len(tokens)):
        if tokens[i].text == "{":
            depth += 1
        elif tokens[i].text == "}":
            depth -= 1
            if depth == 0:
                return i
    raise ValueError(f"line {tokens[start].line}: unclosed block")


def production(tokens):
    kept = []
    i = 0
    while i < len(tokens):
        if tokens[i].text == "test":
            start = i + 1
            if start < len(tokens) and (tokens[start].text.startswith(('"', '@"'))
                                        or NAME.fullmatch(tokens[start].text)):
                start += 1
            if start >= len(tokens) or tokens[start].text != "{":
                raise ValueError(f"line {tokens[i].line}: expected a test block")
            i = close_brace(tokens, start) + 1
        else:
            kept.append(tokens[i])
            i += 1
    return kept


def caller_path(name):
    path = Path(name)
    return name in CALLER or (path.parent.as_posix() == "src" and path.match("caller_*.zig"))


def inventory_path(name):
    return name in INVENTORY or caller_path(name)


def read_sources(root=ROOT):
    return {path.relative_to(root).as_posix(): path.read_text()
            for path in sorted((root / "src").glob("*.zig"))
            if inventory_path(path.relative_to(root).as_posix())}


def error_identifier(token):
    name = token.text
    if name.startswith('@"'):
        return json.loads(name[1:])
    if not NAME.fullmatch(name):
        raise ValueError(f"line {token.line}: unsupported error identifier {name!r}")
    return name


def error_sites(tokens):
    for i in range(len(tokens) - 1):
        if tokens[i].text != "error":
            continue
        if tokens[i + 1].text == ".":
            if i + 2 >= len(tokens):
                raise ValueError(f"line {tokens[i].line}: missing error identifier")
            yield error_identifier(tokens[i + 2]), tokens[i].line
        elif tokens[i + 1].text == "{":
            end = close_brace(tokens, i + 1)
            j = i + 2
            while j < end:
                yield error_identifier(tokens[j]), tokens[j].line
                j += 1
                if j < end:
                    if tokens[j].text != ",":
                        raise ValueError(f"line {tokens[j].line}: expected a comma in error set")
                    j += 1


def pending_names(source):
    tokens = production(lex(source))
    text = [token.text for token in tokens]
    starts = [i for i in range(len(text) - 2) if text[i:i + 3] == ["pub", "const", "pending"]]
    if not starts:
        return None
    if len(starts) != 1:
        raise ValueError("caller_error.zig: expected one pending tuple")
    start = starts[0] + 3
    if text[start:start + 3] != ["=", ".", "{"]:
        raise ValueError("caller_error.zig: pending must be a literal string tuple")
    end = close_brace(tokens, start + 2)
    entries = text[start + 3:end]
    names = []
    while entries:
        value = entries.pop(0)
        if not (value.startswith('"') and value.endswith('"')):
            raise ValueError("caller_error.zig: pending must contain literal error names")
        name = json.loads(value)
        if not name:
            raise ValueError("caller_error.zig: pending error name cannot be empty")
        names.append(name)
        if entries and entries.pop(0) != ",":
            raise ValueError("caller_error.zig: expected a comma in pending")
    if len(names) != len(set(names)):
        raise ValueError("caller_error.zig: duplicate pending error name")
    return set(names)


def mapped_names(source):
    tokens = production(lex(source))
    text = [token.text for token in tokens]
    starts = [i for i in range(len(text) - 1) if text[i:i + 2] == ["fn", "mapped"]]
    if len(starts) != 1:
        raise ValueError("caller_error.zig: expected one mapped function")
    start = text.index("{", starts[0])
    end = close_brace(tokens, start)
    body = text[start + 1:end]
    if body[:6] != ["return", "switch", "(", "err", ")", "{"] or body[-2:] != ["}", ";"]:
        raise ValueError("caller_error.zig: mapped must return switch (err)")
    arms = body[6:-2]
    names = set()
    while arms:
        if arms[:3] == ["else", "=>", "null"]:
            arms = arms[3:]
            if arms == [","]:
                arms = []
            if arms:
                raise ValueError("caller_error.zig: mapped else must be null and last")
            return names
        while True:
            if len(arms) < 3 or arms[:2] != ["error", "."] or not NAME.fullmatch(arms[2]):
                raise ValueError("caller_error.zig: expected a literal mapped error arm")
            names.add(arms[2])
            arms = arms[3:]
            if arms[:2] == [",", "error"]:
                arms = arms[1:]
                continue
            break
        if len(arms) < 3 or arms[:2] != ["=>", "."] or not NAME.fullmatch(arms[2]):
            raise ValueError("caller_error.zig: mapped error needs a literal Code tag")
        arms = arms[3:]
        if arms and arms.pop(0) != ",":
            raise ValueError("caller_error.zig: expected a comma after mapped arm")
    raise ValueError("caller_error.zig: mapped must end with else => null")


def check(sources):
    catalog = sources[CATALOG]
    pending = pending_names(catalog)
    if pending is None:
        raise ValueError("caller_error.zig: missing pending tuple")
    classified = pending | mapped_names(catalog)
    failures = []
    for path, source in sorted(sources.items()):
        tokens = lex(source)
        if caller_path(path):
            for i in range(len(tokens) - 1):
                if [token.text for token in tokens[i:i + 2]] == ["@errorName", "("]:
                    failures.append(f"{path}:{tokens[i].line}: raw @errorName is forbidden on the caller surface")
        if inventory_path(path):
            for name, line in error_sites(production(tokens)):
                if name not in classified:
                    failures.append(f"{path}:{line}: error.{name} needs a mapped code or an existing pending entry")
    return failures


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True, stderr=subprocess.PIPE).strip()


def allowance_growth(root=ROOT):
    base = git(root, "merge-base", "HEAD", "origin/main")
    paths = git(root, "ls-tree", "-r", "--name-only", base, "--", "src").splitlines()
    trusted = (git(root, "show", f"{base}:{path}") for path in paths if inventory_path(path))
    inventory = {name for source in trusted for name, _ in error_sites(production(lex(source)))}
    before = pending_names(git(root, "show", f"{base}:{CATALOG}")) if CATALOG in paths else None
    if before is None:
        raise ValueError(f"merge base {base} has no {CATALOG} pending tuple to compare against; "
                         "rebase onto current origin/main")
    current = pending_names((root / CATALOG).read_text())
    if current is None:
        raise ValueError("caller_error.zig: missing pending tuple")
    return [f"{CATALOG}: pending error {name} exceeds the trusted allowance"
            for name in sorted(current - (before & inventory))]


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    try:
        failures = check(read_sources()) + allowance_growth()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print(f"Caller error gate failed: {error}", file=sys.stderr)
        return 1
    if failures:
        print("Caller error gate failed:\n" + "\n".join(f"  {failure}" for failure in failures), file=sys.stderr)
        return 1
    print("Caller error catalog coverage and shrink-only pending inventory passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
