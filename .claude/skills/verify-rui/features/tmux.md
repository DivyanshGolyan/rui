# tmux attached and detached

Detached means no client is attached, and tmux sizes the window manually. Attached means one owned client on its own PTY, recorded as terminal `NAME.client`.

## Sub-features

Surface and capture checks are the tmux recipes below and the `screen` and `journey` commands.

## How to get to it (user POV)

Run `rui` inside a tmux session, or attach to one later.

## Driving it with verify-rui

Precondition: `doctor` PASS. The private socket is `"$(jq -r .scratch "$RUN/run.json")/tmux.sock"`; `doctor` checks it once a tmux terminal exists.

- **Attached journey.** Run `$V journey "$RUN" a1 --surface tmux-attached`. It prints PASS, and `terms/a1.client/term.json` lists the client tty.
- **Client-typed input.** Run `$V send "$RUN" a2 --keys M-i --via client`. `injections.jsonl` shows `via: client`, and `terms/a2/input.jsonl` shows the bytes tmux forwarded.
- **Compare views.** Run `$V screen "$RUN" a2 --label info`. Diff `shots/info.committed.txt` (Rui's frame) against `shots/info.tmux.txt` (tmux's cells) and `terms/a2.client/display.txt` (what the attached terminal shows).
- **Control.** Repeat with `--no-tap`. That run records no `input.jsonl`, so rely on frames from `capture-pane`.

## Gotchas

- `window-size` is `manual` for detached runs and `latest` for attached runs. A late attach resizes the pane (SIGWINCH), and that is part of the attached journey.
- `remain-on-exit` is on, so dead panes stay inspectable until `cleanup`.
- Never use the default tmux server. Every tmux call goes through `-S` with the private socket. No check enforces this yet.
