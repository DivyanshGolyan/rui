# Hardware input

Use a physical keyboard and wheel in an owned GUI terminal. The coach starts with a plain terminal and then opens an attached tmux window. Only a person using that hardware can provide L4 evidence.

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

Use Rui in a desktop terminal window with a keyboard and mouse.

## Driving it with verify-rui

Preconditions: a human is at the Mac and has said so, so never start this unattended; the pinned build exists for the head under test; do not change Accessibility or Input Monitoring. The window is an owned Terminal.app window, so only its bytes are recorded.

- **Guided session, about 5–6 minutes.** Run `$V physical FULLSHA`. It creates its own run, requires `doctor` PASS, opens the owned Rui window and a read-only coach window, and grades each step from the received bytes, committed frames, provider requests, capture keys and `project/progress.log`. The coach and grader own the step list.
- **Result.** It prints `VERDICT PASS|ISSUES` and writes `evidence/physical/result.json` and `steps.jsonl`, with each step's received bytes, times, facts and snapshot. A step not observed in time is `MISSING`, and a missing step is never a pass.
- **Launch check, no human needed.** Run `$V physical FULLSHA --smoke`. It opens the owned window, reaches the composer, sends SIGTERM and checks restoration. It injects no input and is not hardware evidence.
- **Tooling rehearsal.** Run `$V physical FULLSHA --rehearse` for synthetic L1 FIFO and L3 attached-client input. Read the individual scroll rows in `steps.jsonl`. For a negative control, run `$V physical FULLSHA --rehearse --no-tmux --rehearse-omit pgup wheel-up`. Both omitted rows must be `MISSING` and the command must exit 1 with `REHEARSAL-ISSUES`.

### Check scrolling

The coach seeds history in both chats. Press Page Up twice in the plain window. The feed must move and a centered `↓` or `↓ N new` must appear in the top rule of the composer. Press Esc to return to the latest message. The feed changes and the marker disappears.

Scroll up over the chat and then down to the latest message. Keep the pointer off the sidebar. Repeat inside the attached tmux window. Check `history_gen` and `live_gen` against `frames.jsonl`. The feed must move after the up report and return after the down report. A changed footer or a down arrow in a Message cannot establish movement.

Rui enables mouse reporting. In `input.jsonl`, SGR wheel presses start with `ESC [ < 64` for up or `ESC [ < 65` for down and end in `M` after the coordinates. Legacy reports start with `ESC [ M` followed by the button byte and two coordinate bytes. The grader accepts modifiers and reports split across reads. Ordinary Up and Down sequences count only in the separate arrow step. If a terminal consumes a wheel event or translates it to arrows, record the missing report.

## Gotchas

- The coach and rehearsal still use `a`/`d` plus Enter for approval, while the source now uses Left/Right and Enter. They cannot establish passing approval evidence until updated; use the controls in [Consent](./consent.md) for a manual physical check. No named `frames` state proves hardware input.
- Without a human this feature is BLOCKED. Synthetic CGEvent keystrokes need Accessibility, and they are synthetic, not physical.
- On a laptop, PgUp is fn+↑. If Terminal.app consumes it for its own scrollback, the step shows `pgup_sequences: 0`. That is a finding for that terminal, not something to retry until it passes.
- Input capture covers only this owned tmux window. Never record other windows or the user's own typing elsewhere.
- A click that activates a mouse-tracking window can send a mouse report. Check `input.jsonl` for `ESC[M` before blaming the editor for a stray prefix.
