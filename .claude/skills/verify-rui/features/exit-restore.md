# Exit and terminal restoration

Ctrl-C and SIGTERM close the client without stopping Host work. They restore the user's terminal (termios, main screen, cursor, mouse and paste modes) and print the resume command.

## Sub-features

Exit facts and terminal state are checked by the exit recipes below. The main-screen notice text is unit-tested in [session_notice.zig](../../../../src/session_notice.zig).

## How to get to it (user POV)

Press Ctrl-C, or have the terminal close or a signal arrive.

## Driving it with verify-rui

Frame states: `exit`

Run `$V frames FULLSHA --only exit` for the final main-screen message after Ctrl-C.

Precondition: a terminal at the composer.

- **Ctrl-C with draft.** Type `unsent`, then `--keys C-c`. Compare `exit.json` and the provider request count before and after.
- **SIGTERM.** Run `$V signal "$RUN" e3 TERM` with a draft present. `injections.jsonl` records the PID and signal.
- **tmux pane state.** For tmux surfaces, run `$V screen "$RUN" e1 --label after-exit` and read `tmux-flags.txt`.
- **Proof.** `exit.json`, the `output.bin` tail (`output_tail_hex`) and snapshots.

## Gotchas

- On macOS the inner tty is revoked once the session leader exits. The wrapper shell takes `stty -g` before and after on the same tty, because the tap cannot read termios after exit.
- SIGKILL and native crashes cannot restore the terminal. Rui does not promise that.
