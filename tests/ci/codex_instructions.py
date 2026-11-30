"""Rui's built-in OpenAI instructions: Codex's own templates plus Rui's line edits.

src/model_instructions/codex/ holds each template exactly as Codex publishes it at CODEX_COMMIT.
src/model_instructions/codex_edits.txt lists every line Rui changes. The shipped assets in
src/model_instructions/ are those two combined; the policy tests prove it, and that the copy
matches Codex.

  python3 tests/ci/codex_instructions.py write          # rebuild the shipped assets after editing codex_edits.txt
  python3 tests/ci/codex_instructions.py sync COMMIT    # vendor another Codex commit, then update CODEX_COMMIT
"""

import json
import pathlib
import sys
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
DIRECTORY = ROOT / "src/model_instructions"
EDITS = DIRECTORY / "codex_edits.txt"

CODEX_RELEASE = "rust-v0.172.0"
CODEX_COMMIT = "3d86e43b075adeba2193ec5c22ac92f55afd82e6"

# Each template and the Codex model slugs that carry it; every slug must carry identical bytes.
TEMPLATES = {
    "luna": ("gpt-6-luna",),
    "terra-astra": ("gpt-6.1-terra", "gpt-6-astra"),
    "sol": ("gpt-6.1-sol",),
    "sol-astra-62": ("gpt-6.2-sol", "gpt-6.2-astra"),
}


class EditError(ValueError):
    pass


def parse_edits(text):
    """The edits as (templates, old, new): old and new are whole lines, each ending in a newline."""
    preamble, *blocks = text.split("\n@ ")
    if any(line and not line.startswith("#") for line in preamble.split("\n")):
        raise EditError("codex_edits.txt: text before the first edit")
    edits = []
    for block in blocks:
        header, *lines = block.split("\n")
        templates = header.split()
        if not templates or any(name not in TEMPLATES for name in templates) or len(set(templates)) != len(templates):
            raise EditError(f"codex_edits.txt: bad template list: @ {header}")
        old, new = [], []
        for line in lines:
            if not line or line.startswith("#"):
                continue
            if line[0] == "-" and not new:
                old.append(line[1:] + "\n")
            elif line[0] == "+":
                new.append(line[1:] + "\n")
            else:
                raise EditError(f"codex_edits.txt: expected '-' lines, then '+' lines: {line}")
        if not old:
            raise EditError(f"codex_edits.txt: edit without '-' lines: @ {header}")
        edits.append((tuple(templates), "".join(old), "".join(new)))
    return edits


def apply(name, upstream, edits):
    """Codex's template `name` with each listed edit applied; an edit's old lines must occur exactly once."""
    lines = upstream.splitlines(keepends=True)
    for templates, old, new in edits:
        if name not in templates:
            continue
        width = old.count("\n")
        starts = [at for at in range(len(lines) - width + 1) if "".join(lines[at:at + width]) == old]
        if len(starts) != 1:
            raise EditError(f"{name}: edit matches {len(starts)} places, expected 1:\n{old}")
        at = starts[0]
        lines[at:at + width] = new.splitlines(keepends=True)
    return "".join(lines)


def vendored(name):
    return (DIRECTORY / "codex" / f"{name}.txt").read_bytes().decode("utf-8")


def shipped(name):
    return (DIRECTORY / f"{name}.txt").read_bytes().decode("utf-8")


def built(name):
    return apply(name, vendored(name), parse_edits(EDITS.read_text(encoding="utf-8")))


def upstream_templates(commit):
    """Each template's bytes in Codex's models.json at `commit`."""
    url = f"https://raw.githubusercontent.com/openai/codex/{commit}/codex-rs/models-manager/models.json"
    with urllib.request.urlopen(url, timeout=60) as response:
        models = json.load(response)["models"]
    by_slug = {model["slug"]: (model.get("model_messages") or {}).get("instructions_template") for model in models}
    result = {}
    for name, slugs in TEMPLATES.items():
        texts = {by_slug.get(slug) for slug in slugs}
        if len(texts) != 1 or None in texts:
            raise ValueError(f"{commit}: {', '.join(slugs)} do not share one instructions_template")
        result[name] = texts.pop()
    return result


def main(arguments):
    if arguments == ["write"]:
        for name in TEMPLATES:
            (DIRECTORY / f"{name}.txt").write_bytes(built(name).encode("utf-8"))
        return 0
    if len(arguments) == 2 and arguments[0] == "sync":
        for name, text in upstream_templates(arguments[1]).items():
            (DIRECTORY / "codex" / f"{name}.txt").write_bytes(text.encode("utf-8"))
        print(f"Vendored {arguments[1]}. Set CODEX_COMMIT and CODEX_RELEASE, fix codex_edits.txt, then run write.")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
