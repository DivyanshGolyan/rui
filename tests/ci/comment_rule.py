import hashlib
import re
from collections import Counter
from typing import NamedTuple

import comment_lex as lex

ALLOWANCE = "tests/ci/comments.allow"
MAX_LINES = 4
SHELLCHECK_STYLE = frozenset({"SC2016"})
SUBJECTS = (
    "Darwin", "macOS", "Linux", "POSIX", "XNU", "APFS", "FSEvents", "SIP", "WSL", "WSLg", "Windows",
    "glibc", "libc", "libmalloc", "systemd-tmpfiles", "procfs", "sudo", "useradd", "dscl", "flock", "termios",
    "Zig", "std.<name>", "LLVM", "translate-c", "CPython", "Node", "TypeScript", "Bash", "Autotools",
    "pkg-config", "strace",
    "SQLite", "MySQL", "InnoDB", "OpenSSL", "SecTrust", "nghttp2", "libyaml", "curl", "libvaxis", "vxfw",
    "pi-durable",
    "GitHub", "actions/cache", "OpenAI", "ChatGPT", "Open Responses", "gh", "npm", "pip",
    "HTTP/1.1", "HTTP/2", "TLS", "SSE", "OAuth", "OpenID", "MCP", "SCRAM", "WHATWG", "terminfo",
    "Terminals", "Ghostty", "Kitty", "tmux", "screen", "Windows Terminal", "Apple Terminal",
)
GENERATED = (
    "clients/ts/src/wire.ts",
    "clients/ts/src/settings-kinds.ts",
    "clients/ts/src/rejections.ts",
    "clients/ts/src/host-environment.ts",
    "clients/ts/src/turn-endings.ts",
    "src/tool_digests_generated.zig",
    "src/store/rsql_table.zig",
    "src/model_catalog_snapshot.zig",
)
TS_SRC = "clients/ts/src/"
TS_TEST = re.compile(r"clients/ts/test/[^/]+\.test\.ts")
ENTRY = re.compile(r"(\S+) ([0-9a-f]{12})")
HEADER = (
    "# Comments that predate the comment rule. One line per comment: <path> <key>.",
    "# Regenerate with `python3 tests/ci/comments.py --update-allow`. This file only shrinks.",
)


def _subject_pattern(subject):
    if subject == "std.<name>":
        return r"std\.[A-Za-z_]\w*"
    return re.escape(subject)


_SUBJECT = "(?:" + "|".join([*(_subject_pattern(subject) for subject in SUBJECTS), r"RFC \d+"]) + ")"
_HEAD = re.compile(rf"{_SUBJECT}(?:, {_SUBJECT})*(?: (?:(?!\. )[^:]){{1,48}})?: \S.*")


class Verdict(NamedTuple):
    allowed: bool
    reason: str


def in_scope(path):
    if path in GENERATED:
        return False
    name = path.rsplit("/", 1)[-1]
    if "." not in name:
        return True
    return "." + name.rsplit(".", 1)[-1] in lex.EXTENSIONS


def _path_class(path):
    if path in GENERATED:
        return "generated"
    if path.startswith(TS_SRC):
        return "ts_src"
    if TS_TEST.fullmatch(path):
        return "ts_test"
    return "other"


def _is_directive(language, path_class, comment):
    kind = lex.directive(language, comment)
    if kind is None:
        return False
    if kind == "ts_expect":
        return path_class == "ts_test"
    if kind == "shellcheck":
        codes = lex.SHELLCHECK.fullmatch(comment.prose[0]).group(1).split(",")
        return set(codes) <= SHELLCHECK_STYLE
    return True


def _head(comment):
    return next((line.strip() for line in comment.prose if line.strip()), "")


def verdict(path, language, comment):
    path_class = _path_class(path)
    if path_class == "generated":
        return Verdict(True, "generated")
    if comment.form == "docstring":
        if {"module", "reads_doc"} <= comment.facts:
            return Verdict(True, "read_docstring")
        if "sole_body" in comment.facts:
            return Verdict(True, "sole_docstring")
        return Verdict(False, "docstring")
    if _is_directive(language, path_class, comment):
        return Verdict(True, "directive")
    if path_class == "ts_src" and comment.form == "doc" and "on_export" in comment.facts:
        return Verdict(True, "api_doc")
    head = _head(comment)
    constraint = _HEAD.fullmatch(head) is not None
    if constraint and len(comment.prose) <= MAX_LINES:
        return Verdict(True, "constraint")
    if path_class == "ts_src" and comment.form == "doc":
        return Verdict(False, "doc_not_exported")
    if constraint:
        return Verdict(False, "too_long")
    if ": " in head:
        return Verdict(False, "unknown_subject")
    return Verdict(False, "untagged")


def key(comment):
    text = " ".join(" ".join(comment.prose).split())
    return hashlib.sha256(text.encode()).hexdigest()[:12]


def refused(path, language, source):
    if not in_scope(path):
        return []
    found = []
    for comment in lex.comments(language, source):
        result = verdict(path, language, comment)
        if not result.allowed:
            found.append((comment, result))
    return found


def parse(allowance):
    found = Counter()
    for number, raw in enumerate(allowance.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = ENTRY.fullmatch(line)
        if match is None:
            raise ValueError(f"{ALLOWANCE}:{number}: expected `<path> <key>`")
        found[match.group(1), match.group(2)] += 1
    return found


def render(found):
    lines = list(HEADER)
    for (path, entry_key), count in sorted(found.items()):
        lines.extend([f"{path} {entry_key}"] * count)
    return "\n".join(lines) + "\n"


class Unlisted(NamedTuple):
    path: str
    comment: lex.Comment
    verdict: Verdict


class Moved(NamedTuple):
    path: str
    comment: lex.Comment
    listed: str


class Stale(NamedTuple):
    path: str
    key: str


class Judgment(NamedTuple):
    unlisted: list
    moved: list
    stale: list


def tally(found):
    return Counter((path, key(comment)) for path, comment, _ in found)


def constraints(path, language, source):
    return [comment for comment in lex.comments(language, source)
            if verdict(path, language, comment).reason == "constraint"]


def judge(found, allowed, paths):
    def scoped(path):
        return paths is None or path in paths

    seen = Counter()
    overflow = []
    for path, comment, result in found:
        if not scoped(path):
            continue
        entry = (path, key(comment))
        seen[entry] += 1
        if seen[entry] > allowed[entry]:
            overflow.append((path, comment, result, entry[1]))
    spare = Counter()
    for entry in set(allowed) | set(seen):
        if scoped(entry[0]) and allowed[entry] > seen[entry]:
            spare[entry] = allowed[entry] - seen[entry]
    unlisted, moved = [], []
    for path, comment, result, entry_key in overflow:
        source = next((entry for entry in sorted(spare)
                       if entry[1] == entry_key and entry[0] != path and spare[entry] > 0), None)
        if source is None:
            unlisted.append(Unlisted(path, comment, result))
        else:
            spare[source] -= 1
            moved.append(Moved(path, comment, source[0]))
    stale = [Stale(path, entry_key) for (path, entry_key) in sorted(spare) for _ in range(spare[path, entry_key])]
    return Judgment(unlisted, moved, stale)


def _by_key(found):
    totals = Counter()
    for (_, entry_key), count in found.items():
        totals[entry_key] += count
    return totals


def growth(trusted, current):
    if trusted is None:
        return []
    before = _by_key(trusted)
    after = _by_key(current)
    return [f"{entry_key} grew from {before[entry_key]} to {after[entry_key]}"
            for entry_key in sorted(after) if after[entry_key] > before[entry_key]]


def added_notes(before, after):
    added = []
    for path in sorted(after):
        seen = Counter(key(comment) for comment in before.get(path, []))
        for comment in after[path]:
            entry_key = key(comment)
            if seen[entry_key] > 0:
                seen[entry_key] -= 1
            else:
                added.append((path, comment))
    return added
