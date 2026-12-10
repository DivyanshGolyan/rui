import re
import sys
from pathlib import Path

from provider_locality import production

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "src"

OWN_CUTS = {
    "session_line.zig": "plain cuts on escaped-byte boundaries so it never splits a \\x01 escape",
    "session_view.zig": "the feed preview cuts a stored line on grapheme boundaries inside its markup",
    "skills.zig": "the Agent Skills spec bounds descriptions in characters, not bytes",
    "transcript_outline.zig": "marks a tool name the Store already cut",
    "failure_report.zig": "report parts record their own cut flag; the mark is added once on read",
    "outcome_code.zig": "sizes the stored report, mark included",
}

GLYPH_WORDS = re.compile(r'glyphs\.text\([^(),]*,\s*"[^"\n]*"\)')

RULES = (
    ("writes a byte-size unit; call byte_size.text", "byte_size.zig",
     re.compile(r'"[^"\n]*\{d\}(?:\.\{d\})? ?(?:B|KB|MB|GB|KiB|MiB|GiB)\b[^"\n]*"')),
    ('words hidden lines; call more_lines', "more_lines.zig",
     re.compile(r'"[^"\n]*more lines?\b[^"\n]*"')),
    ("writes a compact duration; call duration_text", "duration_text.zig",
     re.compile(r'"[^"\n]*(?<![;\[\d])\{d\}(?:ms|[smhd])\b[^"\n]*"')),
    ("picks its own dot or ellipsis for a script; read glyphs", "glyphs.zig",
     re.compile(r'if \([^)\n]*(?:unicode|ascii)[^)\n]*\)+\s*(?:"[^"\n]*[…·][^"\n]*"\s*else\s*"[^"\n]*"|"[^"\n]*"\s*else\s*"[^"\n]*[…·][^"\n]*")', re.IGNORECASE)),
    ('ends a word with "..."; write "…" through glyphs.text', None,
     re.compile(r'"[^"\n]*[A-Za-z]\.\.\."')),
    ("cuts text by hand; call text_cut (cells) or first_line (bytes)", ("glyphs.zig", "text_cut.zig", "first_line.zig") + tuple(OWN_CUTS),
     re.compile(r'\bellipsis\b|"…"')),
    ('spells a key "Ctrl-X" or "Ctrl+X"; key names read "ctrl+x"', None,
     re.compile(r'"[^"\n]*\b(?:Ctrl[-+]|CTRL[-+]|ctrl-)[A-Za-z][^"\n]*"')),
)


DOTS_ALLOWED = {"caller_error.zig", "cli.zig", "cli_args.zig", "mcp_commands.zig", "store/rsql_table.zig"}

TOP_FN = re.compile(r"^(?:pub )?fn \w+\(", re.MULTILINE)


def shipped(text):
    code = production(text)
    kept, at = [], 0
    for match in TOP_FN.finditer(code):
        if match.start() < at:
            continue
        end = code.find("\n}", match.end())
        stop = len(code) if end == -1 else end + 2
        body = code[match.start():stop]
        kept.append(code[at:match.start()])
        kept.append("\n" * body.count("\n") if "std.testing." in body else body)
        at = stop
    kept.append(code[at:])
    return "".join(kept)


def scan(paths, root=SRC):
    found = []
    for path in paths:
        relative = path.relative_to(root).as_posix()
        code = shipped(path.read_text())
        words = GLYPH_WORDS.sub(lambda match: " " * len(match.group(0)), code)
        for name, owner, pattern in RULES:
            if relative == owner or (isinstance(owner, tuple) and relative in owner) or (owner is None and name.startswith("ends a word") and relative in DOTS_ALLOWED):
                continue
            for match in pattern.finditer(words if name.startswith("cuts text") else code):
                line = code.count("\n", 0, match.start()) + 1
                found.append(f"src/{relative}:{line}: {name}: {match.group(0)}")
    return found


def violations(root=SRC):
    return scan([path for path in sorted(root.rglob("*.zig")) if not path.name.endswith(("_testing.zig", "_tests.zig")) and not {"testing"} & set(path.relative_to(root).parts)], root)


if __name__ == "__main__":
    found = violations()
    for violation in found:
        print(violation)
    sys.exit(1 if found else 0)
