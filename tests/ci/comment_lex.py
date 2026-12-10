import ast
import bisect
import functools
import io
import re
import tokenize
from typing import NamedTuple


class Comment(NamedTuple):
    line: int
    end: int
    form: str
    trailing: bool
    prose: tuple[str, ...]
    facts: frozenset[str]


class LexError(ValueError):
    pass


class _Span(NamedTuple):
    start: int
    end: int
    form: str
    prose: tuple[str, ...]
    facts: frozenset[str]
    group: str | None


class _Piece(NamedTuple):
    line: int
    end: int
    form: str
    trailing: bool
    prose: tuple[str, ...]
    facts: frozenset[str]
    group: str | None


EXTENSIONS = {
    ".zig": "zig",
    ".zon": "zig",
    ".py": "python",
    ".ts": "typescript",
    ".js": "typescript",
    ".mjs": "typescript",
    ".cjs": "typescript",
    ".go": "go",
    ".c": "c",
    ".h": "c",
    ".m": "c",
    ".sh": "shell",
    ".yml": "yaml",
    ".yaml": "yaml",
}
REGEX_PREV = frozenset("(,=:[!&|?{};+-*%<>~^")
REGEX_WORDS = frozenset("await case delete do else in instanceof of new return throw typeof void yield".split())
HEREDOC = re.compile(r"<<(-?)[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
KEY_BLOCK = re.compile(r":\s+[|>][1-9+-]*$")
DASH_BLOCK = re.compile(r"(?:^|-\s+)[|>][1-9+-]*$")
PREFIX = re.compile(r"\s*(?:-\s+)*")
USES = re.compile(r"(?:^|[\s-])uses:\s+\S")
NOQA = re.compile(r"noqa: [EW]\d+(?:, [EW]\d+)*")
SHELLCHECK = re.compile(r"shellcheck disable=(SC\d+(?:,SC\d+)*)")
GO_DIRECTIVE = re.compile(r"go:(?:build|embed|generate)(?: .*)?")
TS_EXPECT = re.compile(r"@ts-expect-error(?: .*)?")
YAML_TAG = re.compile(r"v\d+\.\d+\.\d+")
ZIG_FMT = ("zig fmt: off", "zig fmt: on")


def language(path: str, first_line: str) -> str | None:
    name = path.rsplit("/", 1)[-1]
    if "." in name:
        return EXTENSIONS.get("." + name.rsplit(".", 1)[-1])
    return _shebang_language(first_line)


def comments(language: str, source: str) -> list[Comment]:
    starts = _line_starts(source)
    pieces = []
    for span in _spans(language, source):
        line = _line(starts, span.start)
        trailing = bool(source[starts[line - 1]:span.start].strip())
        pieces.append(_Piece(line, _line(starts, span.end - 1), span.form, trailing, span.prose, span.facts,
                             span.group))
    merged: list[_Piece] = []
    for piece in pieces:
        if merged and _joins(language, merged[-1], piece):
            head = merged.pop()
            piece = piece._replace(line=head.line, prose=head.prose + piece.prose,
                                   facts=head.facts | piece.facts)
        merged.append(piece)
    return [Comment(p.line, p.end, p.form, p.trailing, p.prose, p.facts) for p in merged]


def directive(language, comment):
    if comment.form != "line" or len(comment.prose) != 1:
        return None
    text = comment.prose[0]
    if language in ("python", "shell") and "line_one" in comment.facts:
        return "shebang" if text.startswith("!/") else None
    if language == "python":
        return "noqa" if NOQA.fullmatch(text) else None
    if language == "shell":
        return "shellcheck" if SHELLCHECK.fullmatch(text) else None
    if language == "zig":
        return "zig_fmt" if text in ZIG_FMT else None
    if language == "go":
        return "go" if GO_DIRECTIVE.fullmatch(text) else None
    if language == "typescript":
        if text == "prettier-ignore":
            return "prettier"
        return "ts_expect" if TS_EXPECT.fullmatch(text) else None
    if language == "yaml":
        return "yaml_tag" if "after_uses" in comment.facts and YAML_TAG.fullmatch(text) else None
    return None


def without_comments(language: str, source: str) -> str:
    kept = []
    position = 0
    for start, end in sorted(_cut(source, span.start, span.end) for span in _spans(language, source)):
        if start > position:
            kept.append(source[position:start])
        position = max(position, end)
    kept.append(source[position:])
    return "".join(kept)


def _spans(language: str, source: str) -> list[_Span]:
    scan = SCANNERS.get(language)
    if scan is None:
        raise ValueError(f"unknown language: {language!r}")
    return sorted(scan(source), key=lambda span: span.start)


def _shebang_language(first_line: str) -> str | None:
    if not first_line.startswith("#!"):
        return None
    words = first_line[2:].split()
    if not words:
        return None
    interpreter = words[0].rsplit("/", 1)[-1]
    if interpreter == "env":
        operands = [word for word in words[1:] if not word.startswith("-") and "=" not in word]
        if not operands:
            return None
        interpreter = operands[0].rsplit("/", 1)[-1]
    if interpreter in ("sh", "bash"):
        return "shell"
    if interpreter.startswith("python"):
        return "python"
    return None


def _zig(source):
    spans = []
    offset = 0
    for line in source.split("\n"):
        if not line.lstrip().startswith("\\\\"):
            _zig_line(line, offset, spans)
        offset += len(line) + 1
    return spans


def _zig_line(line, offset, spans):
    i, n = 0, len(line)
    while i < n:
        c = line[i]
        if c in "\"'":
            i = _literal_end(line, i)
        elif line.startswith("\\\\", i):
            return
        elif line.startswith("//", i):
            text = line[i:]
            if text.startswith("///") and not text.startswith("////"):
                form, width, group = "doc", 3, "doc///"
            elif text.startswith("//!"):
                form, width, group = "doc", 3, "doc//!"
            else:
                form, width, group = "line", 2, "line//"
            spans.append(_Span(offset + i, offset + n, form, (text[width:].strip(),), frozenset(), group))
            return
        else:
            i += 1


def _python(source):
    starts = _line_starts(source)
    lines = source.split("\n")
    spans = []
    names = set()
    try:
        for token in tokenize.generate_tokens(io.StringIO(source).readline):
            if token.type == tokenize.COMMENT:
                row, col = token.start
                start = starts[row - 1] + col
                facts = frozenset({"line_one"}) if row == 1 and token.string.startswith("#!") else frozenset()
                spans.append(_Span(start, start + len(token.string), "line", (token.string[1:].strip(),),
                                   facts, "line#"))
            elif token.type == tokenize.NAME:
                names.add(token.string)
        tree = ast.parse(source)
    except (tokenize.TokenError, SyntaxError, ValueError) as error:
        raise LexError(f"cannot read Python: {error}") from error
    for node in ast.walk(tree):
        if not isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) or not node.body:
            continue
        first = node.body[0]
        if not isinstance(first, ast.Expr):
            continue
        value = first.value
        if not (isinstance(value, ast.Constant) and isinstance(value.value, str)):
            continue
        facts = set()
        if isinstance(node, ast.Module):
            facts.add("module")
            if "__doc__" in names:
                facts.add("reads_doc")
        if len(node.body) == 1:
            facts.add("sole_body")
        start = _offset(starts, lines, value.lineno, value.col_offset)
        end = _offset(starts, lines, value.end_lineno, value.end_col_offset)
        prose = _trim([part.strip() for part in value.value.split("\n")])
        spans.append(_Span(start, end, "docstring", prose, frozenset(facts), None))
    return spans


KEYWORD_OPERATORS = frozenset({"as", "satisfies", "in", "instanceof"})
TYPE_HEADS = frozenset({"type", "interface", "class", "function", "extends", "implements"})


def _clike(source, *, raw_strings, regexes, templates):
    spans = []
    stack = []
    last = ""
    exported = body = declared = typed = alias = assigned = False
    nest = angle = 0
    i, n = 0, len(source)
    while i < n:
        c = source[i]
        if c.isspace():
            i += 1
            continue
        if (i == 0 or source[i - 1] == "\n") and not source.startswith(("//", "/*"), i):
            if _word(source, i) == "export":
                exported, body, declared, nest, angle = True, False, False, 0, 0
                typed = alias = assigned = False
        if source.startswith("//", i):
            end = source.find("\n", i)
            end = n if end < 0 else end
            facts = _export_facts(source, end, stack)
            spans.append(_Span(i, end, "line", (source[i + 2:end].strip(),), facts, "line//"))
            i = end
        elif source.startswith("/*", i):
            end = source.find("*/", i + 2)
            if end < 0:
                raise LexError("unterminated block comment")
            end += 2
            text = source[i:end]
            doc = text.startswith("/**") and text != "/**/"
            width = 3 if doc else 2
            facts = _export_facts(source, end, stack)
            spans.append(_Span(i, end, "doc" if doc else "block", _block_prose(text, width), facts, None))
            i = end
        elif c in "\"'" or (c == "`" and raw_strings):
            i = _literal_end(source, i)
            last = "v"
        elif c == "`" and templates:
            i, opened = _template_end(source, i + 1)
            if opened:
                stack.append(("template", False))
            last = "{" if opened else "v"
        elif c == "}" and stack and stack[-1][0] == "template":
            stack.pop()
            i, opened = _template_end(source, i + 1)
            if opened:
                stack.append(("template", False))
            last = "{" if opened else "v"
        elif c == "/" and regexes and (last == "" or last in REGEX_PREV or last in REGEX_WORDS):
            i = _regex_end(source, i + 1)
            last = "v"
        elif c.isalnum() or c in "_$":
            word = _word(source, i)
            if not stack and not nest and not assigned and word in TYPE_HEADS:
                typed = True
                alias = alias or (word == "type" and last in ("export", "declare"))
            last = word
            if last == "function" and not declared:
                body = True
            i += len(last)
        else:
            if c in "([" or (c == "<" and not declared and not body and nest == angle and
                             (typed or (templates and _opens_expression_types(source, i, last)))):
                nest += 1
                angle += c == "<"
            elif c in ")]" or (c == ">" and angle and nest == angle and source[i - 1] != "="):
                nest = max(nest - 1, 0)
                angle -= c == ">"
            elif c == "{":
                top = not stack and not nest
                stack.append(("{", top and not declared and exported and not body))
                declared = declared or top
            elif c == "}" and stack:
                stack.pop()
            elif c == ";" and not stack and not nest:
                exported = body = declared = False
            elif c == "=" and source.startswith("=>", i) and not declared and not angle:
                body = True
            elif c == ":" and not stack and not nest and not assigned:
                typed = True
            elif c == "=" and not stack and not nest and source[i + 1:i + 2] != "=" and last not in "=!<>":
                assigned, typed = True, alias
            elif c == "," and not stack and not nest and not alias:
                assigned = typed = False
            last = c
            i += 1
    return spans


def _opens_expression_types(source, i, last):
    return last == "" or last in REGEX_PREV or last in REGEX_WORDS or _type_arguments_call(source, i)


def _type_arguments_call(source, i):
    try:
        return _closes_into_call(source, i)
    except LexError:
        return False


def _closes_into_call(source, i):
    closers = {"(": ")", "[": "]", "{": "}", "<": ">"}
    expected = []
    j = i
    while j < len(source):
        j = _after_trivia(source, j)
        c = source[j:j + 1]
        if c in ("\"", "'"):
            j = _literal_end(source, j)
            continue
        if c == "`" or (c == "}" and expected[-1:] == ["${"]):
            if c == "}":
                expected.pop()
            j, opened = _template_end(source, j + 1)
            if opened:
                expected.append("${")
            continue
        if source.startswith("=>", j):
            j += 2
            continue
        if c in "*/%!" or source.startswith(("&&", "||", "==", "++"), j):
            return False
        if c in closers:
            expected.append(closers[c])
        elif c and c in ")]}>":
            if not expected or expected.pop() != c:
                return False
            if not expected:
                return _can_follow_type_arguments(source, j + 1)
        elif c == ";" and "}" not in expected:
            return False
        j += 1
    return False


def _can_follow_type_arguments(source, j):
    at = _after_trivia(source, j)
    follow = source[at:at + 1]
    if follow in ("(", "`", ""):
        return True
    if follow in "<>+-":
        return False
    if "\n" in source[j:at] or _word(source, at) in KEYWORD_OPERATORS:
        return True
    return not (follow.isalnum() or follow in "_$\"'[{")


def _after_trivia(source, j):
    while True:
        while j < len(source) and source[j].isspace():
            j += 1
        if source.startswith("//", j):
            j = source.find("\n", j)
            j = len(source) if j < 0 else j
        elif source.startswith("/*", j):
            close = source.find("*/", j + 2)
            if close < 0:
                raise LexError("unterminated block comment")
            j = close + 2
        else:
            return j


def _yaml(source):
    spans = []
    quote = ""
    block = None
    offset = 0
    for line in source.split("\n"):
        indent = len(line) - len(line.lstrip(" "))
        if block is not None and not quote:
            if not line.strip() or indent > block:
                offset += len(line) + 1
                continue
            block = None
        comment = None
        i, n = 0, len(line)
        while i < n:
            c = line[i]
            if quote:
                if c == "\\" and quote == '"':
                    i += 2
                    continue
                if c == quote:
                    if quote == "'" and line[i + 1:i + 2] == "'":
                        i += 2
                        continue
                    quote = ""
                i += 1
            elif c in "'\"" and _scalar_start(line, i):
                quote = c
                i += 1
            elif c == "#" and (i == 0 or line[i - 1] in " \t"):
                comment = i
                break
            else:
                i += 1
        code = line if comment is None else line[:comment]
        if comment is not None:
            facts = frozenset({"after_uses"}) if USES.search(code) else frozenset()
            spans.append(_Span(offset + comment, offset + len(line), "line", (line[comment + 1:].strip(),),
                               facts, "line#"))
        if not quote:
            header = code.rstrip()
            if KEY_BLOCK.search(header):
                block = len(PREFIX.match(header).group())
            elif DASH_BLOCK.search(header):
                block = indent
        offset += len(line) + 1
    if quote:
        raise LexError("unterminated quoted YAML scalar")
    return spans


def _scalar_start(line, i):
    prefix = line[:i].rstrip()
    return not prefix or prefix[-1] in ":-?[{,"


def _literal_end(text, i):
    quote = text[i]
    if quote == "`":
        end = text.find("`", i + 1)
        if end < 0:
            raise LexError("unterminated raw string")
        return end + 1
    j, n = i + 1, len(text)
    while j < n and text[j] != quote:
        if text[j] == "\n":
            break
        j += 2 if text[j] == "\\" else 1
    if j >= n or text[j] == "\n":
        raise LexError("unterminated string literal")
    return j + 1


def _template_end(source, i):
    n = len(source)
    while i < n:
        c = source[i]
        if c == "\\":
            i += 2
        elif c == "`":
            return i + 1, False
        elif source.startswith("${", i):
            return i + 2, True
        else:
            i += 1
    raise LexError("unterminated template literal")


def _regex_end(source, i):
    cls = False
    j, n = i, len(source)
    while j < n and source[j] != "\n":
        c = source[j]
        if c == "\\":
            j += 2
            continue
        if c == "[":
            cls = True
        elif c == "]":
            cls = False
        elif c == "/" and not cls:
            j += 1
            while j < n and source[j].isalpha():
                j += 1
            return j
        j += 1
    raise LexError("unterminated regular expression")


def _shell(source):
    spans = []
    pending = []
    i, n = 0, len(source)
    while i < n:
        c = source[i]
        if c == "\n":
            i += 1
            for delimiter, strip_tabs in pending:
                i = _heredoc_end(source, i, delimiter, strip_tabs)
            pending = []
        elif c.isspace():
            i += 1
        elif c == "\\":
            i += 2
        elif c in "'\"":
            i = _shell_quote_end(source, i, c == '"')
        elif c == "$" and source.startswith("$'", i):
            i = _shell_quote_end(source, i + 1, True)
        elif c == "#" and (i == 0 or source[i - 1].isspace() or source[i - 1] in ";&|()<>"):
            end = source.find("\n", i)
            end = n if end < 0 else end
            facts = frozenset({"line_one"}) if i == 0 and source.startswith("#!") else frozenset()
            spans.append(_Span(i, end, "line", (source[i + 1:end].strip(),), facts, "line#"))
            i = end
        elif source.startswith("<<<", i):
            i += 3
        elif source.startswith("<<", i):
            match = HEREDOC.match(source, i)
            if match:
                pending.append((match.group(3), match.group(1) == "-"))
                i = match.end()
            else:
                i += 2
        else:
            i += 1
    return spans


def _shell_quote_end(source, i, escapes):
    quote = source[i]
    j, n = i + 1, len(source)
    while j < n:
        if escapes and source[j] == "\\":
            j += 2
        elif source[j] == quote:
            return j + 1
        else:
            j += 1
    raise LexError("unterminated shell quote")


def _heredoc_end(source, i, delimiter, strip_tabs):
    n = len(source)
    while i < n:
        end = source.find("\n", i)
        end = n if end < 0 else end
        line = source[i:end]
        if strip_tabs:
            line = line.lstrip("\t")
        i = end + 1
        if line == delimiter:
            break
    return min(i, n)


SCANNERS = {
    "zig": _zig,
    "python": _python,
    "typescript": functools.partial(_clike, raw_strings=False, regexes=True, templates=True),
    "go": functools.partial(_clike, raw_strings=True, regexes=False, templates=False),
    "c": functools.partial(_clike, raw_strings=False, regexes=False, templates=False),
    "shell": _shell,
    "yaml": _yaml,
}


def _export_facts(source, end, stack):
    k = _next_code(source, end)
    head = source[source.rfind("\n", 0, k) + 1:k]
    starts_export = not head.strip() and _word(source, k) == "export"
    member = len(stack) == 1 and stack[0][1]
    return frozenset({"on_export"}) if starts_export or member else frozenset()


def _next_code(source, i):
    n = len(source)
    while i < n:
        if source[i].isspace():
            i += 1
        elif source.startswith("//", i):
            end = source.find("\n", i)
            i = n if end < 0 else end
        elif source.startswith("/*", i):
            end = source.find("*/", i + 2)
            i = n if end < 0 else end + 2
        else:
            break
    return i


def _word(source, i):
    j = i
    while j < len(source) and (source[j].isalnum() or source[j] in "_$"):
        j += 1
    return source[i:j]


def _block_prose(text, width):
    body = text[width:-2] if text.endswith("*/") else text[width:]
    lines = []
    for line in body.split("\n"):
        line = line.strip()
        lines.append(line[1:].strip() if line.startswith("*") else line)
    return _trim(lines)


def _trim(lines):
    lines = list(lines)
    while lines and not lines[0]:
        lines.pop(0)
    while lines and not lines[-1]:
        lines.pop()
    return tuple(lines)


def _joins(language, head, piece):
    return (head.group is not None and head.group == piece.group and not head.trailing and not piece.trailing
            and head.end + 1 == piece.line and "line_one" not in head.facts | piece.facts
            and directive(language, head) is None and directive(language, piece) is None)


def _cut(text, start, end):
    line_start = text.rfind("\n", 0, start) + 1
    line_end = text.find("\n", end)
    if line_end < 0:
        line_end = len(text)
    if not text[line_start:start].strip() and not text[end:line_end].strip():
        return line_start, min(line_end + 1, len(text))
    while start > line_start and text[start - 1] in " \t":
        start -= 1
    return start, end


def _line_starts(source):
    return [0] + [match.end() for match in re.finditer("\n", source)]


def _line(starts, offset):
    return bisect.bisect_right(starts, offset)


def _offset(starts, lines, row, byte_col):
    text = lines[row - 1].encode("utf-8")[:byte_col].decode("utf-8")
    return starts[row - 1] + len(text)
