import unittest

import comment_lex as lex


def shape(comment):
    return (comment.line, comment.end, comment.form, comment.trailing, comment.prose,
            tuple(sorted(comment.facts)))


class LexTable(unittest.TestCase):
    language = None
    rows = ()

    def test_comments(self):
        for source, expected in self.rows:
            with self.subTest(source=source):
                found = [shape(comment) for comment in lex.comments(self.language, source)]
                self.assertEqual(found, expected)


class ZigTest(LexTable):
    language = "zig"
    rows = (
        ('const s = "//";\n', []),
        ("const m =\n    \\\\ data // here\n    ;\n// real\n", [(4, 4, "line", False, ("real",), ())]),
        ("const c = '/'; // tail\n", [(1, 1, "line", True, ("tail",), ())]),
        ("const a = 1; // trailing\n// whole\n", [
            (1, 1, "line", True, ("trailing",), ()),
            (2, 2, "line", False, ("whole",), ()),
        ]),
        ("/// Doc line.\n/// More.\nconst x = 1;\n", [(1, 2, "doc", False, ("Doc line.", "More."), ())]),
        ("//! Module doc.\nconst x = 1;\n", [(1, 1, "doc", False, ("Module doc.",), ())]),
        ("//// not doc\n", [(1, 1, "line", False, ("// not doc",), ())]),
        ("/// doc\n// plain\n", [
            (1, 1, "doc", False, ("doc",), ()),
            (2, 2, "line", False, ("plain",), ()),
        ]),
        ('const s = "a\\"//"; // x\n', [(1, 1, "line", True, ("x",), ())]),
    )


class PythonTest(LexTable):
    language = "python"
    rows = (
        ('x = """# not a comment"""\n# real\n', [(2, 2, "line", False, ("real",), ())]),
        ('x = "# no"  # yes\n', [(1, 1, "line", True, ("yes",), ())]),
        ('"""Module doc."""\nprint(__doc__)\n', [(1, 1, "docstring", False, ("Module doc.",), ("module", "reads_doc"))]),
        ('"""Only doc."""\n', [(1, 1, "docstring", False, ("Only doc.",), ("module", "sole_body"))]),
        ('"""Mod doc."""\nx = 1\n', [(1, 1, "docstring", False, ("Mod doc.",), ("module",))]),
        ("class A:\n    \"\"\"Class doc.\"\"\"\n    x = 1\n", [(2, 2, "docstring", False, ("Class doc.",), ())]),
        ("def f():\n    \"\"\"Fn doc.\"\"\"\n    return 1\n", [(2, 2, "docstring", False, ("Fn doc.",), ())]),
        ("async def g():\n    \"\"\"Async doc.\"\"\"\n", [(2, 2, "docstring", False, ("Async doc.",), ("sole_body",))]),
        ('def f():\n    """Line one.\n\n    Line two.\n    """\n    return 1\n',
         [(2, 5, "docstring", False, ("Line one.", "", "Line two."), ())]),
        ("#!/usr/bin/env python3\nx = 1  # note\n", [
            (1, 1, "line", False, ("!/usr/bin/env python3",), ("line_one",)),
            (2, 2, "line", True, ("note",), ()),
        ]),
        ("#!/usr/bin/env python3\n# more\n", [
            (1, 1, "line", False, ("!/usr/bin/env python3",), ("line_one",)),
            (2, 2, "line", False, ("more",), ()),
        ]),
        ("# a\n# b\nx = 1\n", [(1, 2, "line", False, ("a", "b"), ())]),
    )


class TypeScriptTest(LexTable):
    language = "typescript"
    rows = (
        ("const s = `a ${`b ${c}`} d`; // after\n", [(1, 1, "line", True, ("after",), ())]),
        ("const t = `// not`; // real\n", [(1, 1, "line", True, ("real",), ())]),
        ("const r = /[//]/g; // tail\n", [(1, 1, "line", True, ("tail",), ())]),
        ("f(/a\\/b/); // z\n", [(1, 1, "line", True, ("z",), ())]),
        ("const q = a / b; // ok\n", [(1, 1, "line", True, ("ok",), ())]),
        ('const s = "http://x"; // y\n', [(1, 1, "line", True, ("y",), ())]),
        ("/** Greets. */\nexport function hi() {}\n", [(1, 1, "doc", False, ("Greets.",), ("on_export",))]),
        ("export class A {\n  // doc\n  m() {}\n}\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("class B {\n  // doc\n  m() {}\n}\n", [(2, 2, "line", False, ("doc",), ())]),
        ("/**/ const x = 1;\n", [(1, 1, "block", False, (), ())]),
        ("const x = 1; /* last */", [(1, 1, "block", True, ("last",), ())]),
        ("const a = 1;\n/*\n * Line one.\n * Line two.\n */\nconst b = 2;\n",
         [(2, 5, "block", False, ("Line one.", "Line two."), ())]),
        ("// a\n// b\n", [(1, 2, "line", False, ("a", "b"), ())]),
        ("// prettier-ignore\n// Keep the table aligned.\nconst t = [1];\n", [
            (1, 1, "line", False, ("prettier-ignore",), ()),
            (2, 2, "line", False, ("Keep the table aligned.",), ()),
        ]),
        ("// @ts-expect-error\n// Must stay until the types land.\nconst x: number = y;\n", [
            (1, 1, "line", False, ("@ts-expect-error",), ()),
            (2, 2, "line", False, ("Must stay until the types land.",), ()),
        ]),
        ("// @ts-expect-error\n// prettier-ignore\nconst x = 1;\n", [
            (1, 1, "line", False, ("@ts-expect-error",), ()),
            (2, 2, "line", False, ("prettier-ignore",), ()),
        ]),
        ("export function f() {\n  // inner\n  return 1;\n}\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export type T = {\n  // outer\n  a: {\n    // nested\n    b: 1;\n  };\n};\n", [
            (2, 2, "line", False, ("outer",), ("on_export",)),
            (4, 4, "line", False, ("nested",), ()),
        ]),
        ("export class A\n  extends B {\n  // doc\n  m() {}\n}\n", [(3, 3, "line", False, ("doc",), ("on_export",))]),
        ("export class A extends B<{ x: [C] }> {\n  // doc\n  m() {}\n}\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const f = <T,>(x: T) => {\n  // doc\n};\n", [(2, 2, "line", False, ("doc",), ())]),
        ("export class A extends base(1 < 2) {\n  // doc\n  m() {}\n}\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const config = 1 < 2 ? {\n  // doc\n  value: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export interface I extends J<{ a: 1 }> {\n  // doc\n  m: 1;\n}\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export class A extends B<Map<K, V<W>>> {\n  // doc\n  m() {}\n}\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export class A extends B<(x: T) => void> {\n  // doc\n  m() {}\n}\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export function g(a: number) { return a < 1 ? { b: 1 } : {}; }\n// after\n", [(2, 2, "line", False, ("after",), ())]),
        ("export type Box<T extends { x: number }> = {\n  // doc\n  value: T;\n};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export type Box = Wrapper<{\n  // inner\n  a: 1;\n}>;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const config: Wrapper<{ x: number }> = {\n  // doc\n  x: 1,\n};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const config: Map<K, Set<{ x: 1 }>> = {\n  // doc\n  x: 1,\n};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const big = a < b, small = c > d ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const type = a < b ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const a = 1, b: Wrapper<{ x: number }> = {\n  // doc\n  x: 1,\n};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export type F = <T extends {\n  // inner\n  a: 1;\n}>() => T;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export type G = Map<K, (x: Set<{\n  // inner\n  a: 1;\n}>) => void>;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const config = make<{\n  // inner\n  a: 1;\n}>();\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const config = enabled<{ x: number }>() ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const tag = html<{ a: 1 }>`x` ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const v = <{\n  // inner\n  a: 1;\n}>value;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const k = a < b && c > (d) ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const c = enabled<{ x: `hello` }>() ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const c = enabled<{ x: \"a\\\"b\" }>() ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const c = enabled<{ x: number }> /* invoke */ () ? {\n  // doc\n  x: 1,\n} : {};\n", [
            (1, 1, "block", True, ("invoke",), ()),
            (2, 2, "line", False, ("doc",), ("on_export",)),
        ]),
        ("export const config = make<{\n  // inner\n  x: number;\n}>;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const c = enabled<{ x: `hi${string}` }>() ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const k = a < b > c ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const config = make<{\n  // inner\n  x: number;\n}> as unknown;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const config = make<{\n  // inner\n  x: number;\n}> satisfies Function;\n", [(2, 2, "line", False, ("inner",), ())]),
        ("export const k = a < b > asc ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const c = enabled<{ +readonly [K in \"x\"]+?: number }>() ? {\n  // doc\n  x: 1,\n} : {};\n", [(2, 2, "line", False, ("doc",), ("on_export",))]),
        ("export const c = enabled<{ " + "".join(f"m{n}: 'x'; /* t */ " for n in range(150)) + "}>() ? {\n  // doc\n  x: 1,\n} : {};\n",
         [(1, 1, "block", True, ("t",), ())] * 150 + [(2, 2, "line", False, ("doc",), ("on_export",))]),
    )


class GoTest(LexTable):
    language = "go"
    rows = (
        ("var s = `a // not`; // real\n", [(1, 1, "line", True, ("real",), ())]),
        ("var s = `line one // x\nline two`\n// doc\nfunc f() {}\n", [(3, 3, "line", False, ("doc",), ())]),
        ("var r = '/' // tail\n", [(1, 1, "line", True, ("tail",), ())]),
        ("//go:build linux\npackage x\n", [(1, 1, "line", False, ("go:build linux",), ())]),
        ('var s = "a /* b";\n// c\n', [(2, 2, "line", False, ("c",), ())]),
        ("//go:build linux\n// Only on Linux.\npackage x\n", [
            (1, 1, "line", False, ("go:build linux",), ()),
            (2, 2, "line", False, ("Only on Linux.",), ()),
        ]),
        ("//go:generate tool\n// Must match the schema.\npackage x\n", [
            (1, 1, "line", False, ("go:generate tool",), ()),
            (2, 2, "line", False, ("Must match the schema.",), ()),
        ]),
        ("// Must match the schema.\n//go:generate tool\npackage x\n", [
            (1, 1, "line", False, ("Must match the schema.",), ()),
            (2, 2, "line", False, ("go:generate tool",), ()),
        ]),
        ("//go:build linux\n//go:generate tool\npackage x\n", [
            (1, 1, "line", False, ("go:build linux",), ()),
            (2, 2, "line", False, ("go:generate tool",), ()),
        ]),
    )


class CTest(LexTable):
    language = "c"
    rows = (
        ('char *s = "//";\n// real\n', [(2, 2, "line", False, ("real",), ())]),
        ("int x; /* c */\n", [(1, 1, "block", True, ("c",), ())]),
        ("/** Doc. */\nint f(void);\n", [(1, 1, "doc", False, ("Doc.",), ())]),
        ('char *s = "a /* b";\n/* real */\n', [(2, 2, "block", False, ("real",), ())]),
    )


class ShellTest(LexTable):
    language = "shell"
    rows = (
        ("echo $#\ncat <<EOF\n# not a comment\nEOF\n# real\n", [(5, 5, "line", False, ("real",), ())]),
        ("cat <<-'END'\n\t# data\n\tEND\n# real\n", [(4, 4, "line", False, ("real",), ())]),
        ('cat <<< "# x"; # real\n', [(1, 1, "line", True, ("real",), ())]),
        ("echo $'a # b'; # real\n", [(1, 1, "line", True, ("real",), ())]),
        ("echo 'a # b' # real\n", [(1, 1, "line", True, ("real",), ())]),
        ("echo ${#arr[@]} # n\n", [(1, 1, "line", True, ("n",), ())]),
        ("echo a\\# b # c\n", [(1, 1, "line", True, ("c",), ())]),
        ("#!/bin/sh\necho hi\n", [(1, 1, "line", False, ("!/bin/sh",), ("line_one",))]),
        ("# one\n# two\necho\n", [(1, 2, "line", False, ("one", "two"), ())]),
    )


class YamlTest(LexTable):
    language = "yaml"
    rows = (
        ('key: "a # b"  # real\n', [(1, 1, "line", True, ("real",), ())]),
        ("a: 'it''s # x' # real\n", [(1, 1, "line", True, ("real",), ())]),
        ('a: "one\n  # two"\nb: 1 # real\n', [(3, 3, "line", True, ("real",), ())]),
        ("run: |\n  echo hi\n  # data\nother: 1 # real\n", [(4, 4, "line", True, ("real",), ())]),
        ("run: |-\n  # x\nnext: 1 # r\n", [(3, 3, "line", True, ("r",), ())]),
        ("- |\n  # data\n- x # real\n", [(3, 3, "line", True, ("real",), ())]),
        ("    - uses: actions/checkout@v4  # pinned\n",
         [(1, 1, "line", True, ("pinned",), ("after_uses",))]),
        ("name: a # b\n", [(1, 1, "line", True, ("b",), ())]),
        ("# top\nkey: 1\n", [(1, 1, "line", False, ("top",), ())]),
    )


class LanguageTest(unittest.TestCase):

    def test_language(self):
        rows = (
            ("src/main.zig", "", "zig"),
            ("build.zon", "", "zig"),
            ("tests/ci/x.py", "", "python"),
            ("web/app.ts", "", "typescript"),
            ("web/app.js", "", "typescript"),
            ("web/app.mjs", "", "typescript"),
            ("web/app.cjs", "", "typescript"),
            ("main.go", "", "go"),
            ("lib/x.c", "", "c"),
            ("lib/x.h", "", "c"),
            ("lib/x.m", "", "c"),
            ("run.sh", "", "shell"),
            ("ci.yml", "", "yaml"),
            ("ci.yaml", "", "yaml"),
            ("README.md", "", None),
            ("Makefile", "", None),
            (".hidden", "", None),
            ("dir.d/run", "", None),
            ("bin/run", "#!/bin/sh", "shell"),
            ("bin/run", "#!/usr/bin/env bash", "shell"),
            ("bin/run", "#!/usr/bin/env -S python3 -u", "python"),
            ("bin/run", "#!/usr/local/bin/python3.12", "python"),
            ("bin/run", "#!/usr/bin/env node", None),
            ("bin/run", "#!/usr/bin/env", None),
            ("bin/run", "#!", None),
            ("bin/run", "echo hi", None),
            ("tool.py", "#!/bin/sh", "python"),
        )
        for path, first_line, expected in rows:
            with self.subTest(path=path, first_line=first_line):
                self.assertEqual(lex.language(path, first_line), expected)


class WithoutCommentsTest(unittest.TestCase):
    rows = (
        ("zig", "// lead\nconst x = 1;\n", "const x = 1;\n"),
        ("zig", "const x = 1; // tail\n", "const x = 1;\n"),
        ("zig", 'const s = "//";\n', 'const s = "//";\n'),
        ("zig", "/// d\nfn f() void {}\n", "fn f() void {}\n"),
        ("python", 'def été(): """Doc."""\n', "def été():\n"),
        ("python", '"""Mod."""\nx = 1\n', "x = 1\n"),
        ("python", "#!/usr/bin/env python3\nx = 1  # note\n", "x = 1\n"),
        ("python", 'x = "# no"\n', 'x = "# no"\n'),
        ("typescript", "const s = `${a}`; // c\n", "const s = `${a}`;\n"),
        ("typescript", "/*\n * x\n */\nconst a = 1;\n", "const a = 1;\n"),
        ("go", "var r = '/' // c\n", "var r = '/'\n"),
        ("c", "// a\n// b\nint x;\n", "int x;\n"),
        ("shell", "echo hi  # b\n", "echo hi\n"),
        ("shell", "echo '# not'\n", "echo '# not'\n"),
        ("yaml", "a: '#x'  # c\n", "a: '#x'\n"),
        ("yaml", "run: |\n  # data\nb: 1 # r\n", "run: |\n  # data\nb: 1\n"),
    )

    def test_without_comments(self):
        for language, source, expected in self.rows:
            with self.subTest(language=language, source=source):
                self.assertEqual(lex.without_comments(language, source), expected)

    def test_rewording_only_comments_gives_the_same_code(self):
        pairs = (
            ("zig", "// one\nconst x = 1; // a\n", "// two words\nconst x = 1; // b\n"),
            ("python", "# one\nx = 1  # a\n", "# two words\nx = 1  # b\n"),
            ("typescript", "/* one */\nlet y; // a\n", "/*\n * two\n */\nlet y; // b\n"),
            ("shell", "# one\necho  # a\n", "# two\necho # b\n"),
            ("yaml", "# one\nk: v # a\n", "# two words\nk: v # b\n"),
        )
        for language, first, second in pairs:
            with self.subTest(language=language):
                self.assertEqual(lex.without_comments(language, first),
                                 lex.without_comments(language, second))


class UnreadableTest(unittest.TestCase):
    rows = (
        ("zig", 'const s = "abc\n'),
        ("typescript", "const s = `abc"),
        ("typescript", "/* abc"),
        ("typescript", "const r = /abc\n"),
        ("typescript", 'const s = "abc\n'),
        ("go", "var s = `abc\n"),
        ("python", "def f(:\n    pass\n"),
        ("python", 'x = """abc\n'),
        ("shell", 'echo "abc\n'),
        ("yaml", 'a: "abc\n'),
        ("yaml", "- 'abc\n"),
    )

    def test_comments_raise_lex_error(self):
        for language, source in self.rows:
            with self.subTest(language=language, source=source):
                with self.assertRaises(lex.LexError):
                    lex.comments(language, source)

    def test_without_comments_raises_lex_error(self):
        with self.assertRaises(lex.LexError):
            lex.without_comments("zig", 'const s = "abc\n')


class UnknownLanguageTest(unittest.TestCase):

    def test_unknown_language_is_a_value_error(self):
        with self.assertRaisesRegex(ValueError, "unknown language"):
            lex.comments("cobol", "")
        with self.assertRaisesRegex(ValueError, "unknown language"):
            lex.without_comments("cobol", "")


class LongArrayTest(unittest.TestCase):
    def test_long_arrays_scan_in_linear_time(self):
        import time
        items = (", ".join(f"x{n}" for n in range(8000)), " || ".join(f"x{n} < y{n}" for n in range(8000)))
        for language in ("typescript", "go", "c"):
            for body in items:
                source = "const a = [" + body + "];\n// tail\n"
                started = time.perf_counter()
                spans = lex.comments(language, source)
                self.assertLess(time.perf_counter() - started, 1.0, (language, body[:20]))
                self.assertEqual(len(spans), 1)
