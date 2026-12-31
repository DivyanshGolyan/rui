# Named frames

`frames SHA` captures each named state from a fresh run as plain PTY output, with PNG rendering unless `--no-png`. These are L1 synthetic-input captures, not physical keyboard or mouse evidence.

For `frames --out DIR`, choose a new or empty directory. Keep the scenario file outside `DIR`. To retry after a failure, choose another directory or omit `--out` for a fresh one.

## Previewing all screens

`shots` captures every state in the build's recipe at its own sizes; `--baseline DIR` compares the candidate with an earlier run. Changes are reported in `diff.json`. Differences alone do not fail the run.

Full captures include upgrade states and need a dedicated non-root account, named by `VERIFY_RUI_UPGRADE_FIXTURE_USER`. Inspect reported differences and capture failures before attributing them to the build.

Shot timestamps are fake. Seeded Sessions get distinct seconds ending at noon, using their positions in the full recipe, so earlier Sessions look older and a later change to a seeded Session can look newer than a later backdated entry.

Shots wait for 300 ms without a new committed frame before each capture, capped at five seconds. This is a bounded settle, not proof that asynchronous reads have finished; use content waits for those.

Shards combine with `shots-merge`; review the merged comparison and its failures.

## Scenario

Each frame state appears on exactly one feature file's `Frame states:` line. Enforced by `tests/ci/test_verify_rui_map.py`.

The scenario fields, cast entries and step kinds are defined by `scripts/frames.json` and checked by `scripts/verify-rui`; read them there rather than from prose.

- Wait for resulting content, not only for the absence of a transient loading notice, which may not have appeared yet. Use content waits before acting on asynchronously loaded transcripts or Session lists. Do not add sleeps.
- Suspend delays the real admission protocol rather than mocking it, so Enter shows the optimistic Message before the roughly five-second mutation inactivity deadline. No provider hold can delay admission.
- A Host restart is restored after the state's capture to the default `codex` Host, so later states see the usual provider set.
- Every selected state runs in its own fresh run (HOME, Store, fixture and Host), after the states its `needs` names, which are driven but not captured. A state sees only its own cast and its needed states' casts; validation rejects any other label. `--jobs N` (default: one per CPU) captures N states at once.
- `first_frame: true` checks the last committed frame of the steps without readiness polling, so a later refresh cannot hide a wrong first frame.
- Style checks run on the saved capture: `expect_dim`, `expect_background` and `expect_style` (see `scripts/frames.json` for their fields).
- For answer-markdown changes, capture `chat,chat-scrolled,chat-top,markdown,markdown-wrapped,day-chat,no-color` at both sizes. Tool-fold states start narrow so selection survives the sidebar appearing.
- For chat-info layout changes, capture `chat-info,chat-info-model` at 140×40 and 46×30 in text and PNG. For model changes, also capture `settings-model,settings-model-filter` and `model-picker,model-filter`. Inspect that the retained input sits above the single info footer and that no Folder row or project path appears.
- The `first-run`, `first-run-browser`, `first-run-codex`, `first-run-key`, `first-run-anthropic` and `first-run-custom` states open a terminal without local credentials. `RUI_TEST_LOGIN=waiting` points browser sign-in at a loopback issuer and exchanges no tokens. Drawing the device-code frame must not write the clipboard. These captures do not prove clipboard delivery, physical-terminal clicks or active Host configuration.

## Recordings

`--record` or a state's `"record": true` builds a movie by replaying the recorded PTY output (`output.{bin,jsonl}`), not live video. Recordings need PNG rendering and ffmpeg.

## Before / after and publication

PR screens are after-only. For a regression, `--before BASESHA` pairs captures from both pinned builds in `pairs.json`; a state absent from the base build is marked `new`. `same` means identical committed cells, styles, dimensions and terminal colours; cursor and timing do not count.

On every push of a ready PR from a branch of this repository (not a fork), CI's Screens workflow captures and publishes the PR's `Screens:` states ([Prove a UI PR](../SKILL.md#prove-a-ui-pr)). To publish by hand, `publish DIR --pr N` stores the selected PNGs and GIFs, leaving same pairs out unless `--all` is given, and dispatches the workflow that writes the PR's Screens comment. The capture's head must match the PR's head.
