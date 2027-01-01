# Model instructions

Rui uses [`neutral.txt`](neutral.txt) for every model, including during compaction.
The frame identifies the Session and precedes the caller's instructions.
The frozen tool offer supplies tool descriptions.

## Historical archive

Rui no longer embeds the [coding frame](../model_instructions.txt) or the Codex templates.
The archive retains the source text and the edits used by earlier versions.

- [`codex/`](codex/) contains the unmodified templates from `codex-rs/models-manager/models.json`.
- [`codex_edits.txt`](codex_edits.txt) lists each line Rui changed and why.
- `luna.txt`, `terra-astra.txt`, `sol.txt`, `sol-astra-62.txt`, and `astra-63.txt` contain the resulting templates.

[`codex_instructions.py`](../../tests/ci/codex_instructions.py) records the upstream commit, model names, and SHA-256 digests.
The offline policy tests check each original digest and reproduce every edited template.
Run `python3 tests/ci/codex_instructions.py verify` to compare the originals with the pinned Codex revision.

The [third-party notices](../../THIRD_PARTY_NOTICES.md#openai-codex-instruction-text) retain Codex's copyright notice and Apache 2.0 license.
