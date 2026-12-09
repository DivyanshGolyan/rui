import functools
import hashlib
import itertools
import re
import unittest
from collections import Counter
from typing import NamedTuple

import comment_lex as lex
import comment_rule as rule
import prepush

FACTS = ("line_one", "module", "reads_doc", "sole_body", "on_export", "after_uses")
PATH_CLASSES = {
    "generated": rule.GENERATED[0],
    "ts_src": "clients/ts/src/x.ts",
    "ts_test": "clients/ts/test/x.test.ts",
    "other": "src/x.zig",
}
LANGUAGES = tuple(sorted(set(lex.EXTENSIONS.values())))
FORMS = ("line", "block", "doc", "docstring")
PROSE = {
    "noqa": ("noqa: E501",),
    "shellcheck": ("shellcheck disable=SC2016",),
    "shellcheck_other": ("shellcheck disable=SC2086",),
    "zig_fmt": ("zig fmt: off",),
    "go_directive": ("go:build linux",),
    "prettier": ("prettier-ignore",),
    "ts_expect": ("@ts-expect-error not a reason",),
    "yaml_tag": ("v4.1.2",),
    "shebang": ("!/usr/bin/env python3",),
    "subject": ("Linux: the kernel orders it.",),
    "two_subjects": ("Linux, macOS: the kernel orders it.",),
    "qualified": ("Linux on ARM: the kernel orders it.",),
    "rfc": ("RFC 9110: the field is case-insensitive.",),
    "mid_sentence": ("This matches Linux: the kernel orders it.",),
    "unknown_subject": ("Frobnitz: the thing does it.",),
    "bare_issue": ("#123",),
    "bare_url": ("https://example.com/issues/12",),
    "plain": ("the kernel orders it.",),
    "four_lines": ("Linux: the kernel orders it.", "Second line.", "Third line.", "Fourth line."),
    "five_lines": ("Linux: the kernel orders it.", "Second line.", "Third line.", "Fourth line.",
                   "Fifth line."),
}
CONSTRAINT = ("subject", "two_subjects", "qualified", "rfc", "four_lines")
UNKNOWN = ("mid_sentence", "unknown_subject", "noqa", "zig_fmt")
ALLOWED_REASONS = frozenset({"generated", "read_docstring", "sole_docstring", "directive", "api_doc",
                             "constraint"})


class Row(NamedTuple):
    path: str | None = None
    language: tuple | None = None
    form: str | None = None
    has: frozenset = frozenset()
    lacks: frozenset = frozenset()
    shape: tuple | None = None
    reason: str = ""


ROWS = (
    Row(path="generated", reason="generated"),
    Row(form="docstring", has=frozenset({"module", "reads_doc"}), reason="read_docstring"),
    Row(form="docstring", has=frozenset({"sole_body"}), reason="sole_docstring"),
    Row(form="docstring", reason="docstring"),
    Row(language=("python", "shell"), form="line", has=frozenset({"line_one"}), shape=("shebang",),
        reason="directive"),
    Row(language=("python",), form="line", lacks=frozenset({"line_one"}), shape=("noqa",),
        reason="directive"),
    Row(language=("shell",), form="line", lacks=frozenset({"line_one"}), shape=("shellcheck",),
        reason="directive"),
    Row(language=("zig",), form="line", shape=("zig_fmt",), reason="directive"),
    Row(language=("go",), form="line", shape=("go_directive",), reason="directive"),
    Row(language=("typescript",), form="line", shape=("prettier",), reason="directive"),
    Row(path="ts_test", language=("typescript",), form="line", shape=("ts_expect",), reason="directive"),
    Row(language=("yaml",), form="line", has=frozenset({"after_uses"}), shape=("yaml_tag",),
        reason="directive"),
    Row(path="ts_src", form="doc", has=frozenset({"on_export"}), reason="api_doc"),
    Row(shape=CONSTRAINT, reason="constraint"),
    Row(path="ts_src", form="doc", reason="doc_not_exported"),
    Row(shape=("five_lines",), reason="too_long"),
    Row(shape=UNKNOWN, reason="unknown_subject"),
    Row(reason="untagged"),
)


def _matches(row, cell):
    path_class, language, form, facts, shape = cell
    return ((row.path is None or row.path == path_class)
            and (row.language is None or language in row.language)
            and (row.form is None or row.form == form)
            and row.has <= facts
            and not row.lacks & facts
            and (row.shape is None or shape in row.shape))


def _subsets():
    for size in range(len(FACTS) + 1):
        for combo in itertools.combinations(FACTS, size):
            yield frozenset(combo)


def _cells():
    return itertools.product(PATH_CLASSES, LANGUAGES, FORMS, list(_subsets()), PROSE)


def _case(cell):
    path_class, language, form, facts, shape = cell
    prose = PROSE[shape]
    return PATH_CLASSES[path_class], language, lex.Comment(1, len(prose), form, False, prose, facts)


def _first_row(cell):
    for index, row in enumerate(ROWS):
        if _matches(row, cell):
            return index
    return None


@functools.cache
def _outcomes():
    return [(cell, _first_row(cell)) for cell in _cells()]


def note(text, form="line", facts=frozenset()):
    return lex.Comment(1, 1, form, False, (text,), facts)


class RefusedTable(unittest.TestCase):
    rows = (
        ("src/a.zig", "zig", "// Linux: the kernel orders it.\nconst a = 1;\n", []),
        ("src/a.zig", "zig", "const a = 1; // Linux: trailing.\n", []),
        ("src/a.zig", "zig", "// Linux\n", ["untagged"]),
        ("src/a.zig", "zig", "// Linux on ARM: qualified.\n", []),
        ("src/a.zig", "zig", "// Linux (see: x): y\n", []),
        ("src/a.zig", "zig", "// Kernel (see: x): y\n", ["unknown_subject"]),
        ("src/a.zig", "zig", "// Linux and then. Stuff: y\n", ["unknown_subject"]),
        ("src/a.zig", "zig", "// RFC 9110: field.\n", []),
        ("src/a.zig", "zig", "// #123\n", ["untagged"]),
        ("src/a.zig", "zig", "// https://example.com/issues/12\n", ["untagged"]),
        ("src/a.zig", "zig", "// Frobnitz: x\n", ["unknown_subject"]),
        ("src/a.zig", "zig", "const s = \"// Frobnitz: x\";\n", []),
        ("src/a.zig", "zig", "// Linux: one\n// two\n// three\n// four\n", []),
        ("src/a.zig", "zig", "// Linux: one\n// two\n// three\n// four\n// five\n", ["too_long"]),
        ("src/a.zig", "zig", "// zig fmt: off\nconst a = 1;\n// zig fmt: on\n", []),
        ("src/a.zig", "zig", "// noqa: E501\n", ["unknown_subject"]),
        ("src/a.zig", "zig", "/// Doc: x\nconst a = 1;\n", ["unknown_subject"]),
        ("src/tool_digests_generated.zig", "zig", "// untagged\n", []),
        ("tests/ci/x.py", "python", "x = 1  # noqa: E501\n", []),
        ("tests/ci/x.py", "python", "x = 1  # Frobnitz: y\n", ["unknown_subject"]),
        ("tests/ci/x.py", "python", "#!/usr/bin/env python3\n", []),
        ("tests/ci/x.py", "python", "# noqa: E501\n", []),
        ("tests/ci/x.py", "python", "\"\"\"Mod doc.\"\"\"\nprint(__doc__)\n", []),
        ("tests/ci/x.py", "python", "\"\"\"Only doc.\"\"\"\n", []),
        ("tests/ci/x.py", "python", "def f():\n    \"\"\"Doc.\"\"\"\n    return 1\n", ["docstring"]),
        ("scripts/run.sh", "shell", "#!/bin/sh\n# shellcheck disable=SC2016\necho ok\n", []),
        ("scripts/run.sh", "shell", "# shellcheck disable=SC2086\necho ok\n", ["untagged"]),
        ("clients/ts/src/app.ts", "typescript", "/** Makes a thing. */\nexport function f() {}\n", []),
        ("clients/ts/src/app.ts", "typescript", "/** Makes a thing. */\nconst a = 1;\n", ["doc_not_exported"]),
        ("clients/ts/src/app.ts", "typescript", "// prettier-ignore\nconst a = 1;\n", []),
        ("clients/ts/src/app.ts", "typescript", "// @ts-expect-error not a reason\n", ["untagged"]),
        ("clients/ts/test/a.test.ts", "typescript", "// @ts-expect-error not a reason\nconst a = 1;\n", []),
        ("clients/ts/src/wire.ts", "typescript", "// untagged\n", []),
        ("config/ci.yml", "yaml", "steps:\n  - uses: actions/cache@v4  # v4.1.2\n", []),
        ("config/ci.yml", "yaml", "# v4.1.2\nsteps: []\n", ["untagged"]),
        ("tests/ci/x.py", "python", "# noqa: E501\n# Frobnitz: x\nx = 1\n", ["unknown_subject"]),
        ("tests/ci/x.py", "python", "# noqa: E501\n# noqa: E502\nx = 1\n", []),
        ("tests/ci/x.py", "python", "# Linux: the kernel orders it.\n# noqa: E501\nx = 1\n", []),
        ("tools/x.go", "go", "//go:build linux\n// Frobnitz: x\npackage x\n", ["unknown_subject"]),
        ("tools/x.go", "go", "//go:generate tool\n//go:build linux\npackage x\n", []),
        ("scripts/run.sh", "shell", "# shellcheck disable=SC2016\n# shellcheck disable=SC2086\necho ok\n", ["untagged"]),
        ("clients/ts/src/app.ts", "typescript", "// prettier-ignore\n// Frobnitz: x\nconst a = 1;\n", ["unknown_subject"]),
        ("clients/ts/test/a.test.ts", "typescript", "// @ts-expect-error not a reason\n// prettier-ignore\nconst a = 1;\n", []),
        ("clients/ts/src/app.ts", "typescript", "// Linux: the kernel orders it.\n// prettier-ignore\nconst a = 1;\n", []),
        ("clients/ts/src/app.ts", "typescript", "export function f() {\n  /** Inner. */\n  const a = 1;\n}\n", ["doc_not_exported"]),
        ("clients/ts/src/app.ts", "typescript", "export type T = {\n  a: {\n    /** Inner. */\n    b: 1;\n  };\n};\n", ["doc_not_exported"]),
        ("clients/ts/src/app.ts", "typescript", "export type T = {\n  /** Outer. */\n  a: { b: 1 };\n};\n", []),
        ("clients/ts/src/app.ts", "typescript", "export class A\n  extends B {\n  /** Doc. */\n  m() {}\n}\n", []),
    )

    def test_refused_reasons(self):
        for path, language, source, reasons in self.rows:
            with self.subTest(path=path, source=source):
                found = [result.reason for _, result in rule.refused(path, language, source)]
                self.assertEqual(found, reasons)


class VerdictProduct(unittest.TestCase):
    def test_every_combination_has_a_row(self):
        missing = [cell for cell, index in _outcomes() if index is None]
        self.assertEqual(len(missing), 0, missing[:5])

    def test_verdict_matches_the_table(self):
        mismatches = []
        for cell, index in _outcomes():
            if index is None:
                continue
            reason = ROWS[index].reason
            expected = rule.Verdict(reason in ALLOWED_REASONS, reason)
            path, language, comment = _case(cell)
            actual = rule.verdict(path, language, comment)
            if actual != expected:
                mismatches.append((cell, expected, actual))
        self.assertEqual(len(mismatches), 0, mismatches[:5])

    def test_every_row_decides_some_combination(self):
        reached = {index for _, index in _outcomes()}
        dead = [index for index in range(len(ROWS)) if index not in reached]
        self.assertEqual(dead, [])

    def test_row_reasons_cover_every_reason(self):
        reasons = {row.reason for row in ROWS}
        self.assertEqual(reasons, {"generated", "read_docstring", "sole_docstring", "docstring", "directive",
                                   "api_doc", "constraint", "doc_not_exported", "too_long",
                                   "unknown_subject", "untagged"})


class InScope(unittest.TestCase):
    rows = (
        ("src/a.zig", True),
        ("src/a.zon", True),
        ("tests/ci/x.py", True),
        ("clients/ts/src/app.ts", True),
        ("scripts/run.sh", True),
        ("config/ci.yml", True),
        ("src/a.c", True),
        ("scripts/run", True),
        ("README.md", False),
        ("data.json", False),
        ("src/a.zig.bak", False),
        ("clients/ts/src/wire.ts", False),
        ("src/tool_digests_generated.zig", False),
    )

    def test_in_scope(self):
        for path, expected in self.rows:
            with self.subTest(path=path):
                self.assertEqual(rule.in_scope(path), expected)


class GeneratedPaths(unittest.TestCase):
    def test_generated_covers_lexed_prepush_paths(self):
        for path in prepush.GENERATED:
            if lex.language(path, "") is not None:
                with self.subTest(path=path):
                    self.assertIn(path, rule.GENERATED)

    def test_generated_paths_are_out_of_scope(self):
        for path in rule.GENERATED:
            with self.subTest(path=path):
                self.assertFalse(rule.in_scope(path))


class KeyTable(unittest.TestCase):
    rows = (
        (("Linux: the", "kernel."), ("Linux: the kernel.",), True),
        (("Linux: the kernel.",), ("Linux:  the\tkernel.",), True),
        (("Linux: a",), ("Linux: a", ""), True),
        (("Linux: the kernel.",), ("Linux: the kernel!",), False),
        (("Linux: a",), ("macOS: a",), False),
    )

    def test_key_collapses_whitespace_and_line_breaks(self):
        for first, second, same in self.rows:
            with self.subTest(first=first, second=second):
                a = lex.Comment(1, len(first), "line", False, first, frozenset())
                b = lex.Comment(1, len(second), "line", False, second, frozenset())
                self.assertEqual(rule.key(a) == rule.key(b), same)

    def test_key_is_twelve_hex_digits_over_the_prose(self):
        comment = note("Linux: x")
        self.assertEqual(rule.key(comment), hashlib.sha256(b"Linux: x").hexdigest()[:12])
        self.assertIsNotNone(re.fullmatch("[0-9a-f]{12}", rule.key(comment)))


class ParseTable(unittest.TestCase):
    ok = (
        ("", {}),
        ("# only header\n\n", {}),
        ("src/a.zig 0123456789ab\n", {("src/a.zig", "0123456789ab"): 1}),
        ("  src/a.zig 0123456789ab  \n", {("src/a.zig", "0123456789ab"): 1}),
        ("src/a.zig 0123456789ab\nsrc/a.zig 0123456789ab\n", {("src/a.zig", "0123456789ab"): 2}),
        ("src/a.zig 0123456789ab\nsrc/b.zig 0123456789ab\n",
         {("src/a.zig", "0123456789ab"): 1, ("src/b.zig", "0123456789ab"): 1}),
    )
    malformed = (
        ("src/a.zig\n", 1),
        ("src/a.zig 0123456789A\n", 1),
        ("src/a.zig 0123456789\n", 1),
        ("src/a.zig 0123456789abc\n", 1),
        ("src/a.zig 0123456789ab extra\n", 1),
        ("src/a.zig  0123456789ab\n", 1),
        ("# header\nsrc/a.zig 0123456789ab\nbad\n", 3),
        ("src/a.zig 0123456789ab\n\nnot a key\n", 3),
    )

    def test_parse_accepts_entries(self):
        for text, expected in self.ok:
            with self.subTest(text=text):
                self.assertEqual(rule.parse(text), Counter(expected))

    def test_parse_names_the_malformed_line(self):
        for text, line in self.malformed:
            with self.subTest(text=text):
                with self.assertRaises(ValueError) as caught:
                    rule.parse(text)
                self.assertEqual(str(caught.exception),
                                 f"{rule.ALLOWANCE}:{line}: expected `<path> <key>`")


class RenderTest(unittest.TestCase):
    def test_render_round_trips_and_sorts(self):
        found = Counter({("src/b.zig", "aaaaaaaaaaaa"): 1, ("src/a.zig", "bbbbbbbbbbbb"): 2})
        text = rule.render(found)
        self.assertEqual(rule.parse(text), found)
        lines = text.splitlines()
        self.assertEqual(lines[:2], list(rule.HEADER))
        self.assertEqual(lines[2:], ["src/a.zig bbbbbbbbbbbb", "src/a.zig bbbbbbbbbbbb",
                                     "src/b.zig aaaaaaaaaaaa"])

    def test_render_empty_is_header_only(self):
        self.assertEqual(rule.render(Counter()), "\n".join(rule.HEADER) + "\n")


A = ("src/a.zig", "aaaaaaaaaaaa")
B = ("src/b.zig", "bbbbbbbbbbbb")
RENAMED = ("src/b.zig", "aaaaaaaaaaaa")


PA = "src/a.zig"
PB = "src/b.zig"
PC = "src/c.zig"
X = "Linux: one"
Y = "macOS: two"


def judged(found, allowed, paths):
    found_rows = [(path, note(text), rule.Verdict(False, "untagged")) for path, text in found]
    allowance = Counter((path, rule.key(note(text))) for path, text in allowed)
    judgment = rule.judge(found_rows, allowance, paths)
    texts = {rule.key(note(text)): text for text in (X, Y)}
    return (
        [(item.path, item.comment.prose[0]) for item in judgment.unlisted],
        [(item.path, item.comment.prose[0], item.listed) for item in judgment.moved],
        [(item.path, texts[item.key]) for item in judgment.stale],
    )


class JudgeTable(unittest.TestCase):
    rows = (
        ((), (), None, [], [], []),
        (((PA, X),), ((PA, X),), None, [], [], []),
        (((PA, X),), (), None, [(PA, X)], [], []),
        (((PA, X), (PA, X)), ((PA, X),), None, [(PA, X)], [], []),
        ((), ((PA, X),), None, [], [], [(PA, X)]),
        (((PA, X),), ((PA, X), (PA, X)), None, [], [], [(PA, X)]),
        (((PB, X),), ((PA, X),), None, [], [(PB, X, PA)], []),
        (((PB, X), (PC, X)), ((PA, X),), None, [(PC, X)], [(PB, X, PA)], []),
        (((PA, X), (PB, X)), ((PA, X),), None, [(PB, X)], [], []),
        (((PB, X),), ((PA, X), (PA, X)), None, [], [(PB, X, PA)], [(PA, X)]),
        (((PC, X),), ((PA, X), (PB, X)), None, [], [(PC, X, PA)], [(PB, X)]),
        (((PB, Y),), ((PA, X),), None, [(PB, Y)], [], [(PA, X)]),
        (((PA, X),), (), {PB}, [], [], []),
        ((), ((PA, X),), {PB}, [], [], []),
        ((), ((PA, X),), {PA}, [], [], [(PA, X)]),
        (((PB, X),), ((PA, X),), {PB}, [(PB, X)], [], []),
        (((PB, X),), ((PA, X),), {PA, PB}, [], [(PB, X, PA)], []),
    )

    def test_judge(self):
        for found, allowed, paths, unlisted, moved, stale in self.rows:
            with self.subTest(found=found, allowed=allowed, paths=paths):
                self.assertEqual(judged(found, allowed, paths), (unlisted, moved, stale))


class GrowthTable(unittest.TestCase):
    rows = (
        (None, {A: 1}, []),
        ({A: 1}, {A: 1}, []),
        ({A: 2}, {A: 1}, []),
        ({A: 1}, {}, []),
        ({A: 1}, {RENAMED: 1}, []),
        ({A: 1}, {B: 1}, ["bbbbbbbbbbbb grew from 0 to 1"]),
        ({A: 1}, {A: 2}, ["aaaaaaaaaaaa grew from 1 to 2"]),
        ({A: 1}, {A: 1, B: 1}, ["bbbbbbbbbbbb grew from 0 to 1"]),
        ({}, {A: 1}, ["aaaaaaaaaaaa grew from 0 to 1"]),
    )

    def test_growth(self):
        for trusted, current, expected in self.rows:
            with self.subTest(trusted=trusted, current=current):
                base = None if trusted is None else Counter(trusted)
                self.assertEqual(rule.growth(base, Counter(current)), expected)


class AddedNotesTable(unittest.TestCase):
    rows = (
        ({}, {}, []),
        ({"src/a.zig": ["Linux: one"]}, {"src/a.zig": ["Linux: one"]}, []),
        ({"src/a.zig": ["Linux: one"]}, {"src/a.zig": ["Linux: one", "Linux: two"]},
         [("src/a.zig", "Linux: two")]),
        ({"src/a.zig": ["Linux: one"]}, {"src/b.zig": ["Linux: one"]}, [("src/b.zig", "Linux: one")]),
        ({"src/a.zig": ["Linux: one", "Linux: one"]}, {"src/a.zig": ["Linux: one"]}, []),
        ({"src/a.zig": ["Linux: one"]}, {"src/a.zig": ["Linux: one", "Linux: one"]},
         [("src/a.zig", "Linux: one")]),
        ({"src/a.zig": ["Linux: one"]}, {"src/a.zig": ["Linux:  one"]}, []),
        ({}, {"src/a.zig": ["Linux: one"], "src/b.zig": ["macOS: two"]},
         [("src/a.zig", "Linux: one"), ("src/b.zig", "macOS: two")]),
    )

    def test_added_notes(self):
        for before, after, expected in self.rows:
            with self.subTest(before=before, after=after):
                old = {path: [note(text) for text in texts] for path, texts in before.items()}
                new = {path: [note(text) for text in texts] for path, texts in after.items()}
                found = [(path, comment.prose[0]) for path, comment in rule.added_notes(old, new)]
                self.assertEqual(found, expected)
