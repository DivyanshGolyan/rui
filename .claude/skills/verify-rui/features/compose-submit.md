# Compose and submit

## Sub-features

The frame states and the journey below own each sub-feature.

## How to get to it (user POV)

- Run `rui session resume --store STORE -- demo` (or bare `rui` in a project), type, press Enter.
- Retry an uncertain submission with Ctrl-R, which reuses the same key.

## Driving it with verify-rui

Frame states: `chat-draft-kept`, `chat-draft-recall`, `chat-draft-esc-clear`, `chat-draft-multiline`, `chat-draft-row-up`, `chat-draft-row-erase`, `chat-draft-images`, `chat-image-viewer`, `chat-image-tiles-keys`, `chat-history-images`, `chat-tool-image`, `send-optimistic-night`, `send-failed-night`, `send-optimistic-day`, `send-failed-day`

Run `$V frames FULLSHA --only chat-draft-kept,chat-draft-multiline` to check a draft and caret after leaving and reopening, and a wrapped multiline draft. `chat-draft-recall` presses Up in the empty box and shows the last sent message brought back into it. `chat-draft-esc-clear` presses Esc once with text in the box and shows the "esc again to clear" notice.

`chat-draft-row-up` and `chat-draft-row-erase` run at 46x30 only, so the draft wraps from the first step: Up moves one row on screen, and Ctrl-U (Cmd-Delete in Ghostty) erases to the start of the row, not the line.

Run `$V frames FULLSHA --only chat-draft-images --sizes 140x40,46x30` for pasted images. The state's `clipboard_image` puts a fake `wl-paste` holding the one-pixel fixture PNG on PATH, so Ctrl-V attaches an image without a desktop; it proves the composer's tiles past the old five-image limit, not a real clipboard. `chat-image-viewer` (140x40 only, since it clicks the first tile by position) opens a tile big and steps to the next image with the right arrow. `chat-image-tiles-keys` pastes three images, presses Up on the first line, and waits for the foot's key hint, which shows the tile is selected.

Run `$V frames FULLSHA --only chat-history-images` to check a sent message with two pasted images: the state pastes twice with a pause between, types a line, sends it, and waits for the line in history, where the images draw as tiles above the text. It runs at the default sizes, and a terminal without kitty graphics keeps the `[Image N]` labels.

Run `$V frames FULLSHA --only send-optimistic-night,send-failed-night,send-optimistic-day,send-failed-day --sizes 140x40,46x30` for optimistic sending and attached failure. The frames runner suspends only the identity-checked owned Host and resumes it in `finally`, even on error. A provider hold cannot substitute for the admission hold. PNG rendering runs after cell captures.

Inspect text and HTML/PNG in both themes and sizes: the optimistic original sits in the feed with a normal message band, and the failure note and retry action attach to that same original. These are L1 protocol-path captures, not physical keyboard proof. The failure state is an unconfirmed admission from transport inactivity, not a provider-answer failure or a Host rejection.

Preconditions:

- `doctor` reports PASS.
- Note the provider request count first: `jq -s 'map(select(.kind))|length' "$RUN/evidence/provider.jsonl"`.

- **Scripted proof.** Run `$V journey "$RUN" j1 --surface tmux-detached` (or `pty` / `tmux-attached`). It prints a PASS/ISSUES verdict and writes `evidence/journey-j1.json`.
- **Open.** Run `$V term "$RUN" c1 --surface pty` and `$V wait "$RUN" c1 --composer`. Record the frame's gen as G0.
- **Draft.** Run `$V send "$RUN" c1 --text 'Investigate the failing test'` and `$V wait "$RUN" c1 --marker 'Investigate the failing test' --composer --after G0`.
- **Paste.** Run `$V send "$RUN" c1 --hex 1b5b3230307e6c696e65310a6c696e65321b5b3230317e` (`ESC[200~line1\nline2ESC[201~`). Nothing is sent.
- **Submit.** Run `$V send "$RUN" c1 --keys Enter` and `$V wait "$RUN" c1 --marker 'Fixture answer' --composer --after G1`.
- **Capture.** Run `$V rui "$RUN" request list` and diff it against the earlier list. Run `request inspect --store STORE --key KEY` on the new key. `input.sha256` is Rui's domain-separated digest, not a plain sha256.
- **Proof.** Run `$V screen "$RUN" c1 --label submitted` and `$V evidence "$RUN"`.

### Input matrix

Run each case on `--session demo` and on a new chat opened with Home then Enter from `--session overview`, at `--size 80x24` and `--size 40x24`, once from an empty composer and once after `--text 'x '`. Note the provider count and `request list` before each case. With the `x ` draft, every expected draft line and `user_text` starts with `x `. Unit tests own the full width range and every encoding.

| Case | Send | Expected |
| --- | --- | --- |
| Shift-Enter and Alt-Enter | `--text a`, then one of `--hex 1b0d` (ESC CR), `1b0a` (ESC LF), `1b5b31333b3275` (CSI 13;2u), `1b5b31333b323b313375` (CSI 13;2;13u), `1b5b31333a31333b3275` (CSI 13:13;2u), `1b5b32373b323b31337e` (CSI 27;2;13~), `1b5b31333b3375` (CSI 13;3u), `1b5b31333b333b313375` (CSI 13;3;13u), `1b5b32373b333b31337e` (CSI 27;3;13~), then `--text b` | Draft lines `a` and `b`; provider count unchanged |
| Alt-J | `--text a`, `--hex 1b6a`, `--text b` | Draft lines `a` and `b`; provider count unchanged |
| Malformed paste | `--hex 1b5b3230307e6669727374ff7365636f6e641b5b3230317e` (`first\xffsecond`), then `--keys Enter` | `! Input rejected; nothing sent.` in both existing and new chats; no new `provider.jsonl` entry and no new request key |
| Leading spaces | `--hex 1b5b3230307e2020696e64656e7465641b5b3230317e`, then `--keys Enter` | One new `provider.jsonl` entry whose `user_text` is `  indented` |
| Wide grapheme | `--hex f09f9a80` (🚀) | Caret x advances by 2 |

A case that passes on one surface and fails on the other is a parity bug: the second surface is not using the shared editor.

## Gotchas

- In tmux, Rui first receives DECRPM replies. Exclude `ESC[?…$y` from "typed input" counts.
- A second provider request or a second new key after one Enter is the duplicate-submission symptom. Keep both keys and their `request inspect` output.
- A draft prefix you did not type (for example `.` or ` is`) is a stray-input symptom. Find its first byte in `input.jsonl` before blaming the editor.

Run `$V frames FULLSHA --only chat-tool-image` to check an opened tool step whose result is an image. The state seeds `design/checkout.png` in the workspace (the cast's `image` key copies the one-pixel fixture PNG), sends the image consent check line in bypass mode so `read_image` runs without approval, then clicks the `Read an image` row. The step's output should show its tile, or the `[Image 1]` label in a terminal without kitty graphics, and no `[image N]` text. This state is not yet run live: its row label and the bypass auto-approval come from source reading, not a captured run.
