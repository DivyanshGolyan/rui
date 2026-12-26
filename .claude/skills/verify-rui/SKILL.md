---
name: verify-rui
description: Drive Rui's full-screen interactive terminal (the renderer) the way a user does, on a pinned build, in a synthetic HOME/Store with a deterministic provider, through a plain PTY or tmux (detached or with an attached client), and capture byte-exact evidence. Use to prove or diagnose the overview, compose/submit, consent, chat info, scrolling, exit/signal restoration, tmux and hardware-input behavior on macOS or Linux.
---

# verify-rui

Drives the real `rui session resume` terminal. Every run gets its own synthetic HOME, Store, fixture provider, Host and private tmux socket; never the default Store, credentials or tmux server. Every Rui call passes `--store` explicitly, except `request list`.

The helper is `scripts/verify-rui`. Set `V=.claude/skills/verify-rui/scripts/verify-rui` from the repo root. Every subcommand has `--help`. Read the [feature map](features/README.md) before driving a feature.

## Launch

1. **Build once per pinned head.** Use a full SHA.

   ```sh
   git fetch origin && git worktree add --detach ../rui-verify-pin-SHORT FULLSHA
   $V build FULLSHA --source ../rui-verify-pin-SHORT --pkg-dir "${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}"
   ```

   If packages are missing, run `src/fetch_dependencies.sh` and each pinned worktree's `src/fetch_screen_dependencies.sh`. Keep `screen-emulator/zig-pkg` local to its worktree: a symlink elsewhere breaks Zig's relative generator paths.
   `build FULLSHA --no-screen` skips libghostty-vt; the tap, tapped `term`, `wait` and `frames` then refuse that build. A `failed command: sh ./src/build_transport.sh` log line is normal when rc=0. `RUI_BUILD_JOBS` caps parallelism (use `1` on constrained containers).

2. **New run, one per experiment.**

   ```sh
   RUN=$($V new FULLSHA --seed 3 --label my-check)
   ```

   Use `--seed 3` or more when you need PgUp history. `--no-sessions` gives an empty Store. Teardown is `cleanup`. `$V restart-host "$RUN"` restarts the Host on the same Store and fixture.

   For a bare-`rui` saved-settings startup proof, pause the prestarted Host with `$V rui "$RUN" host pause --store STORE`, save settings with `$V rui "$RUN" host set --store STORE PATH VALUE`, then open `--session overview`. The replacement Host is not the fixture's, so `doctor`'s original-instance check does not apply; record its status and settings.

3. **Open a terminal: one Rui client per name.**

   ```sh
   $V term "$RUN" NAME --surface pty|tmux-detached|tmux-attached [--session demo|approve|overview] [--size 80x24]
   ```

   `pty` is headless and takes input through `send` into a FIFO. The `tmux-*` surfaces run in the run's private tmux server; `tmux-attached` adds an owned client recorded as `NAME.client`. `--session overview` runs bare `rui` for every Session. `--no-tap` (tmux only) is a control for harness effects. Each Rui runs under the tap, which records every byte it receives and emits.

## Preview all screens

```sh
$V shots --out CANDIDATE --baseline BASELINE
```

Make a baseline with `shots` first and pass its directory as `--baseline`. With no build identifier, `shots` builds the current checkout, uncommitted changes included, and keys it by content tree; `VERIFY_RUI_CACHE` must then be outside the checkout. Review `index.html` (failures first) and `diff.json`, and inspect differences and capture failures before attributing them to a build. Shots need Linux libfaketime (or `VERIFY_RUI_FAKETIME_LIB`). Full captures with upgrade states need a dedicated non-root account in `VERIFY_RUI_UPGRADE_FIXTURE_USER`.

Large previews: `$V shots ... --shard i/n` (1-based), then `$V shots-merge OUT1 OUT2 ... --out MERGED --baseline BASELINE`. Use `--only a,b` to select states and `--no-png` to omit PNGs.

## Frames

```sh
$V frames FULLSHA [--scenario FILE] [--only NAME,...] [--sizes 140x40,46x30] [--out DIR] [--record] [--no-png] [--keep]
```

Runs each state in `scripts/frames.json` on a plain PTY, with libghostty-vt observing the committed cells. It needs a build with a screen library and no tmux. PNG needs Node, Playwright and Chromium; `--record` also needs ffmpeg. These are L1 synthetic PTY layout and transition captures, not physical-input proof. Scenario format, mouse steps and recordings: [features/frames.md](features/frames.md).

## Prove a UI PR

Put a line `Screens: state-a, state-b` in the PR body, with the changed screens' states from the [feature map](features/README.md). On every push of a ready PR from a branch of this repository (not a fork), CI's Screens workflow builds the head, captures those states (`frames --jobs`, each state in its own run) and publishes them as the comment admission reads. Editing the line recaptures. To look before pushing:

```sh
V=.claude/skills/verify-rui/scripts/verify-rui
$V build "$HEAD" --pkg-dir "${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}"
$V frames "$HEAD" --only <states> --sizes 140x40,46x30 [--record]
```

- Capture the PR head only; `--before BASE` is for diagnosing a regression.
- Selected media totals at most 20 MB per publish. Admission rules are enforced by `tests/ci/pr_shape.py`.
- Show the PNGs to the requester when possible.

## Doctor

```sh
$V doctor "$RUN" --expect-sha FULLSHA
```

Run it first and again whenever anything looks off. It is read-only. Any `BAD` line means do not drive the run. Empty runs made before the `--no-sessions` intent flag was recorded must be recreated with `new --no-sessions`. The macOS Accessibility and Screen Recording lines are informational.

## Drive

| Action | Command |
| --- | --- |
| Type text | `$V send "$RUN" NAME --text 'hello'` |
| Keys | `$V send "$RUN" NAME --keys Enter` (names: `$V send --help`) |
| Raw bytes | `$V send "$RUN" NAME --hex 1b5b4d2069730a` |
| Through the attached client | add `--via client` |
| Signal Rui | `$V signal "$RUN" NAME INT\|TERM\|HUP` |
| Wait for a frame | `$V wait "$RUN" NAME --marker 'TEXT' [--composer] [--after GEN] [--absent TEXT]` |
| Snapshot | `$V screen "$RUN" NAME --label 02-draft` |
| One-shot Rui | `$V rui "$RUN" request inspect --store STORE --key KEY` (STORE = `jq -r .store "$RUN/run.json"`) |
| Replay input | `$V replay "$RUN" SRC NEW [--from-run OTHER] [--skip-reports]` |
| Physical terminal | `$V physical FULLSHA` (guided L4 session; `--smoke`, `--rehearse`); `$V gui "$RUN" NAME --open` attaches Terminal.app by hand |

Through tmux, keys are sent as exact bytes with `send-keys -H`. Mouse wheel names inject reports that Rui's mouse reporting consumes; that is byte replay, not physical-wheel proof.

`wait` matches committed frames only; raw bytes are not evidence. Always pass `--after GEN` from the previous step so the match is a new frame. `--composer` requires the cursor on the composer box.

The journey runs the scripted proof (compose, submit, one provider request, Ctrl-C restoration): `$V journey "$RUN" j1 --surface tmux-detached` (or `pty` or `tmux-attached`).

Fixture scenarios are chosen by the latest user text; they are defined in `scripts/verify-rui` and `scripts/frames.json`. The fixture never runs out of replies, so an extra submission shows as an extra request, not a failure. Settings and Keys navigation: [features/app-settings.md](features/app-settings.md).

## Evidence

`$V evidence "$RUN"` exports requests, inspections and a merged `timeline.txt` under `$RUN/evidence/`. It saves a full report in `export/` for each Session registered in `run.json`, including those added after `--no-sessions`.

Check `exports_rc` in `summary.json` for report names and exit codes. Append `.json` to the name, for example `demo-inspect.json`. A name starting with `@` uses the label's UTF-8 bytes in hex to keep filenames distinct and local. Each request has an `inspect_rc` in `captures`.

An empty `sessions` map requests no Session inspections. If startup leaves `run.json` without a `sessions` map, `summary.json` reports `registry_error`. A timed-out command has status `124` and may leave partial output. In either case, `evidence` continues the other exports and exits nonzero, as it does for a failed inspection.

Proof standards:
- Drive the real `session resume` path. Never use internal setters or test endpoints.
- Capture the action and the resulting state, before and after, by generation.
- Verify side effects: provider request count and text, capture keys with their saved text and `request inspect`, saved results.
- The provider is the only mock, and it sits at the production HTTP boundary.
- A surface you did not exercise is not covered by one you did. PTY, tmux-detached, tmux-attached and physical terminal are different surfaces.
- Name the input layer: L1 FIFO bytes; L2 tmux `send-keys`; L3 bytes typed into an attached client PTY (`--via client`); L4 a physical keyboard or wheel in a GUI terminal. Hardware claims need L4; L1–L3 replay is not hardware coverage. A missing human or permission makes the result BLOCKED.
- Report `PASS`, `ISSUES` or `BLOCKED` with the SHA, binary sha256, run path, method, first wrong state (or what was observed), controls and limits. Non-reproduction is not PASS for a reported bug.

## Cleanup

```sh
$V cleanup "$RUN"
```

Run cleanup after failed attempts too. Cleanup exports evidence, stops the private tmux server and checks Host retirement. It pauses the current instance only if the Host is ready. It stops owned processes whose start times still match and archives the Store even if export fails. Evidence under `~/.cache/verify-rui/runs/ID/` survives. `$V list` shows `LIVE`, `cleaned` or `cleanup failed`.

If export or teardown fails, cleanup exits nonzero and keeps scratch. Check `export`, `retirement`, `teardown` and the action details in `$RUN/cleanup.jsonl`. A Host can acknowledge a pause while it still holds the Store. If retirement is `unconfirmed`, check `$V rui "$RUN" host status --store "$(jq -r .store "$RUN/run.json")"` before retrying.

Copy the original request captures out of the synthetic `home` listed in `$RUN/run.json` before running `$V cleanup "$RUN" --no-export`. This skips export and can remove scratch even when the Host has already stopped.

## Gotchas

- Opening a terminal in tmux makes Rui receive DECRPM replies (`ESC[?2027;0$y ESC[?1007;0$y`). These are terminal reports, not typed input. A PTY run receives none.
- Esc completes only after the decoder's lone-Esc deadline. Wait for the next frame before sending more bytes, or they join it as Alt-key input.
- PENDIN can be set after exit when input is queued. It is kernel-owned, so `termios_restored` masks it; the raw `stty_after` is kept.
- The tap's wrapper shell (`/bin/sh -c`) is the session leader. Rui is its only child, and `signal` resolves and verifies that child.
- Parser-level decode events are not exposed. Use received bytes, committed frames and `replay`, and say so.
