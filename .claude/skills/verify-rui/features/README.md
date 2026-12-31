# Rui renderer verification map

The maintained source for verifying Rui's full-screen interactive terminal. Read [../SKILL.md](../SKILL.md) for launch, doctor, evidence and cleanup, then use the matching feature file as the recipe.

## Screens

Use these names when describing a change or a screenshot. Panels and notices count here when they give the user a distinct set of actions.

| Screen | Feature |
| --- | --- |
| Overview | [Overview and session list](./overview.md) |
| Chat | [Compose and submit](./compose-submit.md), [New Session](./new-chat.md), [navigation](./status-navigation.md) |
| App settings | [App settings and Keys](./app-settings.md) |
| Keys | [App settings and Keys](./app-settings.md) |
| Model choice | [Model choice and Effort](./model-choice.md) |
| Effort | [Model choice and Effort](./model-choice.md) |
| Sign-in | [Sign-in and first run](./sign-in.md) |
| Approval | [Consent](./consent.md) |
| Chat info | [Chat info and navigation](./status-navigation.md) |
| Tool output | [Chat info and navigation](./status-navigation.md) |
| Message | [Chat info and navigation](./status-navigation.md) |
| Archived | [Archive and Archived](./archive.md) |
| Slash commands | [Slash commands and literal text](./slash-commands.md) |
| Requests | [Slash commands and literal text](./slash-commands.md) |
| Saved answer | [Slash commands and literal text](./slash-commands.md) |
| Defaults for new chats | [Slash commands and literal text](./slash-commands.md) |
| Submission details | [Chat info and navigation](./status-navigation.md) |
| Host stopped | [Working, queued and stopped](./work-stop.md) |
| Exit | [Exit and terminal restoration](./exit-restore.md) |

## Driving conventions

- Pair each `send` with one `wait --after GEN` on a committed frame, and record the generation each step returns.
- Take `screen --label NN-what` before and after every state change you claim.
- Name the surface (`pty`, `tmux-detached`, `tmux-attached`, `gui`) and the input layer (L1 FIFO, L2 send-keys, L3 attached-client bytes, L4 physical) with every result.
- Never drive a Store, Host or tmux server this run did not start.

## Proof and skip reporting

- Visible proof is a committed frame. Side-effect proof is `provider.jsonl`, plus `request list` and `request inspect`, plus `exit.json`.
- Temporal claims need `frames.jsonl` timestamps or the `timeline.txt` from `$V evidence`, not a still.
- Report an unreachable path with the command tried and the unmet precondition. A skipped surface is not verified through another.

## Features

- [Compose and submit](./compose-submit.md)
- [Consent](./consent.md)
- [Chat info and navigation](./status-navigation.md)
- [Exit and terminal restoration](./exit-restore.md)
- [tmux attached and detached](./tmux.md)
- [Hardware input](./hardware-input.md)
- [Overview and session list](./overview.md)
- [New chat and historical empty Sessions](./new-chat.md)
- [App settings and Keys](./app-settings.md)
- [Sign-in and first run](./sign-in.md)
- [Slash commands and literal text](./slash-commands.md)
- [Model choice and Effort](./model-choice.md)
- [Archive and Archived](./archive.md)
- [Working, queued and stopped](./work-stop.md)
- [Terminal themes and input focus](./appearance.md)
- [Named frames](./frames.md)
- [Sidebar memory and updates](./sidebar-upgrade.md)
