# Built-in instructions

With `-Dbundled-tools=false`, Rui uses [`neutral.txt`](neutral.txt) for every model, including during compaction.
The frame identifies the Session and precedes the caller's instructions. It contains no workspace or model-specific template.

The default build uses [`model_instructions.txt`](../model_instructions.txt) as its coding frame.
For supported OpenAI models, this build also includes the corresponding Codex template.

- `codex/` holds each template byte for byte as Codex publishes it in `codex-rs/models-manager/models.json`, at the commit pinned in [`tests/ci/codex_instructions.py`](../../tests/ci/codex_instructions.py), which also maps templates to models.
- [`codex_edits.txt`](codex_edits.txt) lists every line Rui changes, each with its reason. Everything else ships as Codex wrote it.
- `luna.txt`, `terra-astra.txt`, `sol.txt`, `sol-astra-62.txt` and `astra-63.txt` are the shipped result, which `src/model_catalog.zig` embeds.

Policy tests prove, offline, that the shipped files equal Codex's templates plus the edits and that `codex/` has the SHA-256 digests Codex published at the pinned commit. `python3 tests/ci/codex_instructions.py verify` re-downloads Codex's file to confirm the copy.
To change an edit, edit `codex_edits.txt` and run `python3 tests/ci/codex_instructions.py write`.
To move to a newer Codex release, run `python3 tests/ci/codex_instructions.py sync COMMIT`, update the pin, and fix any edit that no longer matches.

The [third-party notices](../../THIRD_PARTY_NOTICES.md#openai-codex-instruction-text) retain Codex's copyright notice and Apache 2.0 license.
