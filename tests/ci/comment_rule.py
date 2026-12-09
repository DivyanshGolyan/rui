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
NOQA = re.compile(r"noqa: [EW]\d+(?:, [EW]\d+)*")
SHELLCHECK = re.compile(r"shellcheck disable=(SC\d+(?:,SC\d+)*)")
GO_DIRECTIVE = re.compile(r"go:(?:build|embed|generate)(?: .*)?")
TS_EXPECT = re.compile(r"@ts-expect-error(?: .*)?")
YAML_TAG = re.compile(r"v\d+\.\d+\.\d+")
ZIG_FMT = ("zig fmt: off", "zig fmt: on")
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
    if comment.form != "line" or len(comment.prose) != 1:
        return False
    text = comment.prose[0]
    if language in ("python", "shell") and "line_one" in comment.facts:
        return text.startswith("!/")
    if language == "python":
        return NOQA.fullmatch(text) is not None
    if language == "shell":
        match = SHELLCHECK.fullmatch(text)
        return match is not None and set(match.group(1).split(",")) <= SHELLCHECK_STYLE
    if language == "zig":
        return text in ZIG_FMT
    if language == "go":
        return GO_DIRECTIVE.fullmatch(text) is not None
    if language == "typescript":
        if text == "prettier-ignore":
            return True
        return path_class == "ts_test" and TS_EXPECT.fullmatch(text) is not None
    if language == "yaml":
        return "after_uses" in comment.facts and YAML_TAG.fullmatch(text) is not None
    return False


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


def settle(found, allowed, paths):
    problems = []
    for path, entry_key in sorted(set(found) | set(allowed)):
        if paths is not None and path not in paths:
            continue
        excess = found[path, entry_key] - allowed[path, entry_key]
        if excess > 0:
            problems.extend([f"{path} {entry_key} is unlisted"] * excess)
        elif excess < 0:
            problems.extend([f"{path} {entry_key} is stale"] * -excess)
    return problems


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
