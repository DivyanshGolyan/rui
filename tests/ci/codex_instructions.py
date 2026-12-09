"""Rui's built-in OpenAI instructions: Codex's own templates plus Rui's line edits.

src/model_instructions/codex/ holds each template exactly as Codex publishes it at CODEX_COMMIT.
src/model_instructions/codex_edits.txt lists every line Rui changes. The shipped assets in
src/model_instructions/ are those two combined. Policy tests prove that offline, and that each
vendored template still has the SHA-256 Codex published at CODEX_COMMIT; `verify` re-downloads it.

  python3 tests/ci/codex_instructions.py write          # rebuild the shipped assets after editing codex_edits.txt
  python3 tests/ci/codex_instructions.py verify         # compare codex/ with Codex at CODEX_COMMIT (network)
  python3 tests/ci/codex_instructions.py sync COMMIT    # vendor another Codex commit; prints the pins to update
"""

import hashlib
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

# SHA-256 of each template's UTF-8 bytes in Codex's models.json at CODEX_COMMIT.
PINNED_SHA256 = {
    "luna": "e52174f354e3970ad8de5935fff8d04ddf2890a35659283d163befb56490198c",
    "terra-astra": "4ddce5803b638f01342f657002289d1307634c677df840eeefdd4bc5b451276d",
    "sol": "d12e6dbdfd4a4ddb26a1f6048b69a32b8b32f74e4add9791d1dff7f4cac0b032",
    "sol-astra-62": "aa47d2dee261594c4944241b646088730d74d87afa4da8d2da0554540a5e7623",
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


def sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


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
    if arguments == ["verify"]:
        upstream = upstream_templates(CODEX_COMMIT)
        different = [name for name in TEMPLATES if upstream[name] != vendored(name)]
        print("codex/ differs from Codex at " + CODEX_COMMIT + ": " + ", ".join(different) if different
              else "codex/ matches Codex at " + CODEX_COMMIT)
        return 1 if different else 0
    if len(arguments) == 2 and arguments[0] == "sync":
        for name, text in upstream_templates(arguments[1]).items():
            (DIRECTORY / "codex" / f"{name}.txt").write_bytes(text.encode("utf-8"))
            print(f'    "{name}": "{sha256(text)}",')
        print(f"Vendored {arguments[1]}. Set CODEX_COMMIT, CODEX_RELEASE and PINNED_SHA256, fix codex_edits.txt, then run write.")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
