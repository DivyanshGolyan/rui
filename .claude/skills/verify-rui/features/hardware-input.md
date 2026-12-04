# Hardware input

Physical keys and the mouse wheel in a real GUI terminal (Terminal.app, iTerm2, Ghostty) attached to a run's tmux window. This is the only L4 surface. Byte replay (L1–L3) never counts here.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Use Rui in a desktop terminal window with a keyboard and mouse.

## Driving it with verify-rui

Preconditions: a human is at the Mac and has said so, so never start this unattended; the pinned build exists for the head under test; do not change Accessibility or Input Monitoring. The window is an owned Terminal.app window, so only its bytes are recorded.

- **Guided session, about 5–6 minutes.** Run `$V physical FULLSHA`. It creates its own run, requires `doctor` PASS, opens the owned Rui window and a read-only coach window, and grades each step from the received bytes, committed frames, provider requests, capture keys and `project/progress.log`. The coach and grader own the step list.
- **Result.** It prints `VERDICT PASS|ISSUES` and writes `evidence/physical/result.json` and `steps.jsonl`, with each step's received bytes, times, facts and snapshot. A step not observed in time is `MISSING`, and a missing step is never a pass.
- **Launch check, no human needed.** Run `$V physical FULLSHA --smoke`. It opens the owned window, reaches the composer, sends SIGTERM and checks restoration. It injects no input and is not hardware evidence.
- **Tooling rehearsal.** Run `$V physical FULLSHA --rehearse` (synthetic L1/L3 input, `REHEARSAL-PASS`). Run `--rehearse --no-tmux --rehearse-omit pgup wheel-up` as the negative control: it must print `REHEARSAL-ISSUES` and exit 1. A rehearsal validates the grader only.

## Gotchas

- The coach and rehearsal still use `a`/`d` plus Enter for approval, while the source now uses Left/Right and Enter. They cannot establish passing approval evidence until updated; use the controls in [Consent](./consent.md) for a manual physical check. No named `frames` state proves hardware input.
- Without a human this feature is BLOCKED. Synthetic CGEvent keystrokes need Accessibility, and they are synthetic, not physical.
- At byte level a wheel notch and an arrow key are identical (`ESC[A`/`ESC OA`), so wheel steps rest on the coach's instruction plus the bytes and their timing. Ask the human to use only the wheel during wheel steps.
- The app enables mouse reporting, not alternate scroll `?1007`; the wheel steps test the reports the attached terminal delivers.
- On a laptop, PgUp is fn+↑. If Terminal.app consumes it for its own scrollback, the step shows `pgup_sequences: 0`. That is a finding for that terminal, not something to retry until it passes.
- Input capture covers only this owned tmux window. Never record other windows or the user's own typing elsewhere.
- A click that activates a mouse-tracking window can send a mouse report. Check `input.jsonl` for `ESC[M` before blaming the editor for a stray prefix.
