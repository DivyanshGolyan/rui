---
name: verify-rui
description: Drive Rui's full-screen interactive terminal (the renderer) the way a user does, on a pinned build, in a synthetic HOME/Store with a deterministic provider, through a plain PTY or tmux (detached or with an attached client), and capture byte-exact evidence. Use to prove or diagnose the overview, compose/submit, consent, chat info, scrolling, exit/signal restoration, tmux and hardware-input behavior on macOS or Linux.
---

# verify-rui

Drives the real `rui session resume` terminal. You never touch the user's default Store, credentials or tmux server: every run gets a fresh synthetic HOME, a private Store under it, an owned fixture provider, an owned Host and a private tmux socket. Every Rui call passes `--store` explicitly. `request list` is the one exception: it takes no `--store` and lists captures under the run's synthetic HOME.

The helper is `scripts/verify-rui`. Set `V=.claude/skills/verify-rui/scripts/verify-rui` from the repo root. Every subcommand has `--help`. Read the [feature map](features/README.md) before driving a feature.

## Launch

1. **Build once per pinned head.** Use a full SHA. Make a clean detached worktree for it, or let `build` create one under `~/.cache/verify-rui/src/SHA`:

   ```sh
   git fetch origin && git worktree add --detach ../rui-verify-pin-SHORT FULLSHA
   $V build FULLSHA --source ../rui-verify-pin-SHORT --pkg-dir "${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}"
   ```

   If packages are missing, run `src/fetch_dependencies.sh` for the shared package directory and run each pinned worktree’s `src/fetch_screen_dependencies.sh` before building it. Keep its `screen-emulator/zig-pkg` local to that worktree: symlinking it elsewhere breaks relative generator paths in Zig.

   The build refuses a dirty or mismatched checkout. Set `RUI_BUILD_JOBS` to a positive integer to control parallelism for both builds (default: available CPUs; use `1` on constrained containers). It runs `zig build -Doptimize=ReleaseSafe` and copies `zig-out/bin` to `~/.cache/verify-rui/builds/SHA/bin`. A pinned build then deletes its checkout's `.zig-cache` and `zig-out` (about 0.8 GB), so many builds fit on one box; the checkout stays for recipes. It then runs `zig build screen-emulator`, which installs the libghostty-vt that decodes committed frames into `~/.cache/verify-rui/builds/SHA/screen`. It also writes `manifest.json` with the SHA, tree and binary and library sha256 values. A cold build takes about 5 minutes on an M-series Mac, plus about 5 for libghostty-vt. A line saying `failed command: sh ./src/build_transport.sh` in the log is normal when rc=0. Use `build FULLSHA --no-screen` to skip libghostty-vt: the manifest records `screen_library: null`. The tap, tapped `term`, `wait` and `frames` refuse such builds with one line; direct untapped tmux terminals still work. A cached build without the library is rebuilt when a screen-enabled build is requested.

2. **New run, one per experiment.**

   ```sh
   RUN=$($V new FULLSHA --seed 3 --label my-check)
   ```

   This prints the evidence root `~/.cache/verify-rui/runs/ID`. Scratch lives under a short temp root (`/private/tmp` on macOS, `/tmp` on Linux) for Unix socket paths, and contains `home/` (with synthetic Codex credentials), `store/`, `project/` and `tmux.sock`. The run then:
   - starts the fixture provider and `rui host serve --store STORE --set 'providers={}' --set providers.codex.endpoint=FIXTURE --set providers.codex.unauthenticated=true`;
   - waits for `host status` to report `ready`;
   - starts Session `demo` (bypass) and Session `approve` (ask), each labelled with its name, and records their IDs in `run.json` under `sessions`;
   - seeds N answered messages into `demo`. Use `--seed 3` or more when you need PgUp history.

   `--host-setenv NAME=VALUE` (repeatable) adds a variable to the Host's own environment, for example a Host-only secret Bash must not see.

   `--answers echo|realistic` selects the fixture prose and is saved in `run.json`; `echo` is the default and preserves journey handles. `realistic` uses believable fallback answers and tool summaries from the same fixture.

   `--no-sessions` skips `demo` and `approve` for an empty Store. The helper's `new --active-capacity N` sets the Host's Active Capacity; it defaults to 2.

   For a bare-`rui` saved-settings startup proof, `new` has already started a Host: pause it with `$V rui "$RUN" host pause --store STORE`, save settings with `$V rui "$RUN" host set --store STORE PATH VALUE`, then open `--session overview` below. This exercises bare Rui's starter instead of attaching to the prestarted fixture Host. Record the replacement Host's status and settings; `doctor`'s original-instance check intentionally no longer applies to this replacement.

   Ready means `host status` reports `"status":"ready"` and the configured fixture Sessions exist. A new `--no-sessions` run has no Sessions. Teardown is `cleanup` (see below). `$V restart-host "$RUN"` stops the Host (when it is running) and starts a fresh one on the same Store, fixture and `--host-setenv` options.

3. **Open a terminal: one Rui client per name.**

   ```sh
   $V term "$RUN" NAME --surface pty|tmux-detached|tmux-attached [--session demo|approve|overview] [--size 80x24]
   ```

   - `--session demo` or `approve` opens that Session with `rui session resume ID`, inside the overview, so Esc returns to it. `--session overview` runs bare `rui --store STORE` in the project directory: the overview of every Session.
   - `pty`: headless PTY. Input arrives through `send` into a FIFO.
   - `tmux-detached`: Rui in a window of the run's private tmux server, with no client attached.
   - `tmux-attached`: the same, plus an owned tmux client attached through its own recorded PTY, recorded as terminal `NAME.client`.
   - `--setenv NAME=VALUE` (repeatable) sets a variable in that terminal's environment. In a PATH value, `{PATH}` stands for the run's PATH.
   - `--no-tap` (tmux only): runs Rui directly in the pane, as a control for harness effects. It records no input bytes.

   Each Rui runs under the tap: an inner PTY proxy that records every byte Rui receives and emits.

## Preview all screens

Use `shots` to preview every state in a build's recipe at its own sizes and compare it with a baseline:

```sh
$V shots --out CANDIDATE --baseline BASELINE
```

With no build identifier, `shots` builds the current checkout, including uncommitted changes, in ReleaseSafe and keys it by its content tree, HEAD and release tag (`tree-...`). It defaults to available CPU parallelism; `RUI_BUILD_JOBS` overrides that. Pass a build identifier to `shots` to use an existing build: a full 40-hex commit SHA or a `tree-...` content ID. Set `VERIFY_RUI_CACHE` to an absolute path to override the default `~/.cache/verify-rui`; the build cache must be outside the checkout for current-checkout builds. Pass `--scenario FILE` to use a trusted recipe instead of the build tree recipe. Make a baseline with `shots` first, and pass its output directory as `--baseline`. Use `--only a,b` to select states or `--no-png` to omit PNGs.

Open `index.html` to review changed and new screens and failures first. `diff.json` lists changed, new and removed entries, the same count and failures. Changes alone succeed; capture failures exit 1. `shots.json` retains each name, size, status, reason, fingerprint and files. The fingerprint covers committed cells, styles, dimensions and terminal colours, excluding cursor and timing.

Full captures include upgrade states and require a dedicated non-root account with `VERIFY_RUI_UPGRADE_FIXTURE_USER` set to its login. Shots require Linux libfaketime; install it or set `VERIFY_RUI_FAKETIME_LIB` to its library path. Inspect reported differences and capture failures before attributing them to a build.

For a large preview, use `--shard i/n` to partition states by index modulo n (i is 1-based), then combine the output directories:

```sh
$V shots-merge OUT1 OUT2 ... --out MERGED --baseline BASELINE
```

Review failures and fingerprint comparisons in the merged output. See [frames and previews](features/frames.md) for targeted captures and publication.

## Frames

```sh
$V frames FULLSHA [--scenario FILE] [--only NAME,...] [--sizes 140x40,46x30] [--out DIR] [--record] [--no-png] [--keep]
```

Runs each named state in `scripts/frames.json` on a plain PTY, with libghostty-vt answering terminal queries and observing committed cells. Requires a build with `screen_library` (`build` without `--no-screen`); no tmux. Text, re-encoded ANSI, HTML and 2× PNG share those cells, including terminal theme, styles and cursor. PNG requires Node/Playwright/Chromium.

`--record` (or state `"record": true`) rebuilds first-size transitions from `frames-pty/STATE/output.{bin,jsonl}` after the run as an inline-PR GIF, plus optional MP4. Every state writes that timed byte log; replay stops at the first resize and sends no replies. Recordings use the same HTML renderer, deduplicate unchanged pictures, coalesce playback into 80 ms buckets (latest wins), bound frame delays to 60–1500 ms and hold the last frame for 2 s. Requires PNG rendering and ffmpeg; recordings refuse missing ffmpeg before allocating a run. The index displays GIFs when present.

Prints `RUN/evidence/frames/` (or `--out`), with ordered `index.html`, `frames.json` results and failure captures. Cleans up unless `--keep`; PTYs always close. `expect`/`absent` apply to every size unless the state's `expect_viewport` gives a size its own checks, which replace the state's for that size (model-refused-picker expects the full `refused earlier` note at 140x40 and the cut `refused` at 46x30). These are L1 synthetic PTY layout/transition captures, not physical-input proof. See [scenario format and selection](features/frames.md), including mouse steps: emitted mouse bytes wait for changed committed cells; top-level `"repaint": false` declares an intentional no-op, and no emitted bytes skips the wait.

## Prove a UI PR

Set `HEAD` to the PR head's full commit SHA and select the changed screens' states from the [feature map](features/README.md).
A PR's screens show its head only: build that one revision and capture the states at both sizes (Divyansh, 2026-12-02: a before build doubled every capture and the reviewer reads the after screens).

```sh
V=.claude/skills/verify-rui/scripts/verify-rui
$V build "$HEAD" --pkg-dir "${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}"
$V frames "$HEAD" --only <states for the changed screens> --sizes 140x40,46x30 [--record]
$V publish DIR --pr N --all
```

Replace the angle-bracket placeholder with comma-separated state names, omit the brackets around optional `--record`, and use the printed frames directory for `DIR`.
In this container, prefix builds with `zb` and set `RUI_BUILD_JOBS=2`; fetch dependencies as described in Launch and `.agents/setup` if needed.
`--before BASE` remains for diagnosing a regression against an already-built revision; PRs do not need it. Comparison captures live in `before/` and `after/`; `index.html` and `pairs.json` list changed pairs first and mark identical committed cells `same`.
A pinned capture's recipe, and both comparison recipes, come from their pinned revisions through one reader (`git show SHA:.claude/skills/verify-rui/scripts/frames.json`), including HEAD. Historical HEAD captures ignore the checkout’s newer or uncommitted recipe, and states added after HEAD are unknown. Explicit `--scenario FILE` uses that recipe on both builds. A selected state absent from BASE is `new` with only an after capture. A failure under BASE’s own recipe still fails the comparison.
Both builds must already exist; ordinary `frames` without `--before` keeps its single-build flow.
The publisher selects changed/new pairs by default, so an after-only capture needs `--all` to publish every state (`--states a,b` filters states).
`publish DIR --pr N` checks that the captured head matches the PR head, pushes the selected media and manifests to `pr-screens`, and dispatches a workflow that posts the screens in a sticky comment. Captures for closed PRs are swept on close and on every publish. Selected media must total at most 20 MB. The command needs repository push access and permission to dispatch the workflow.
Open the PR to obtain `N`, then publish the frames before marking it ready. See the [landing procedure](../../../docs/agents/landing.md#publish-and-merge) for screenshot preflight and recovery after late attachment.
Show the PNGs to the person who requested the work in your own conversation when possible.
Admission accepts the GitHub Actions sticky screens comment when it contains an image and its head is the PR head, or an earlier head the PR head only extends with commits touching no file under `src/`; a push that changes only docs or files outside `src/` keeps its screens, but a test edited inside a `src/` file does not, so capture after the last Codex fix. It also accepts a body media line when, after leading whitespace, it starts with `![`, `<img` or `<video` and contains a `https://github.com/user-attachments/` URL outside fenced code and HTML comments. Inline-code examples, reference images, other image hosts, bare URLs and repository page links do not pass.
A UI-path change that provably draws nothing different may instead carry a line `No screen change: <nonempty reason>`.
Humans with browsers may also upload `github.com/user-attachments` images or videos.

## Doctor

Run it first, and again whenever anything looks off:

```sh
$V doctor "$RUN" --expect-sha FULLSHA
```

Doctor is read-only. It checks:
- the binary sha256 against the build manifest;
- the source HEAD against the run SHA (`--expect-sha` checks the intended head);
- the synthetic HOME/Store, which must not be the default Store;
- that the owned fixture and Host PIDs are alive with unchanged start times;
- that the fixture answers with this run's ID;
- that the Host is `ready` with the instance ID recorded at launch, and holds this Store open (`lsof`);
- that every registered fixture Session is present by its exact reference, including `demo` and `approve` for normal runs; an empty registry requires explicit `--no-sessions` intent and an empty Session list;
- that the tmux server is on the private socket.

Empty runs created before the helper recorded `--no-sessions` intent must be recreated with `new --no-sessions`. Doctor treats a missing intent flag as a normal fixture, not permission to skip Session checks.

It also prints macOS Accessibility and Screen Recording status for information only. Any `BAD` line means you must not drive this run.

## Drive

Typing `/` in a chat shows the listed chat commands with one-line descriptions beside loaded skills; option and fixed-choice rows have no descriptions or argument placeholders. The overview has no input. Use the app settings **Version** row for Upgrade, and `C-c` to leave; `/upgrade`, `/exit`, `/login`, `/wait`, `/inspect-action` and `/help` are ordinary unknown commands. A typed `?` stays in the draft.

For the full keys-only reference, open the overview and press End then Enter to open the pinned Settings row. Press Down six times to select the **Keys** row (the second last) (after Version), then Enter. In a wide conversation, click the pinned Settings row instead, without leaving the chat. The `keys` frame checks this at 140 and 46 columns. Check eleven strong key names with short meanings: aligned row-major pairs at 140 columns, one column at 46, including `ctrl+x` → `stop`; no title, footer, instructions, command list or stale help text. Esc returns to Settings, and another Esc returns to the original screen.

| Action | Command |
| --- | --- |
| Type text | `$V send "$RUN" NAME --text 'hello'` (tmux: `send-keys -l`; pty: FIFO) |
| Keys | `$V send "$RUN" NAME --keys Enter`. Names: `Enter Esc C-c C-g C-r C-x M-i M-d BSpace PgUp PgDn S-PgUp Up Down Left Right End Home Tab SGRWheelUp SGRWheelDown`. Through tmux these are sent as exact bytes with `send-keys -H`. The SGR names inject mouse wheel reports; App enables mouse reporting. This is byte replay, not physical-wheel proof. |
| Raw bytes | `$V send "$RUN" NAME --hex 1b5b4d2069730a` (tmux: `send-keys -H`) |
| Through the attached client | add `--via client` (bytes enter tmux as terminal input, not `send-keys`) |
| Signal Rui | `$V signal "$RUN" NAME INT\|TERM\|HUP` (verifies the PID is this terminal's Rui) |
| Wait for a frame | `$V wait "$RUN" NAME --marker 'TEXT' [--composer] [--after GEN] [--absent TEXT]` |
| Snapshot | `$V screen "$RUN" NAME --label 02-draft` (committed frame; tmux also gets `capture-pane` plain/ANSI and pane flags) |
| One-shot Rui | `$V rui "$RUN" request inspect --store STORE --key KEY` (STORE = `jq -r .store "$RUN/run.json"`) |
| Replay input | `$V replay "$RUN" SRC NEW [--from-run OTHER] [--skip-reports]` (re-feeds SRC's received bytes, with original gaps, into a new PTY) |
| Physical terminal | `$V physical FULLSHA` (guided, auto-graded L4 session for a present human; `--smoke` launch check, `--rehearse` tooling check). `$V gui "$RUN" NAME --open` attaches Terminal.app to one tmux window by hand |

`wait` matches committed frames only. A committed frame is the cells at a synchronized-update close, decoded by the repo's `tests/integration/terminal_screen.ScreenCapture`. Raw-byte markers are not evidence. Always pass `--after GEN` from the previous step, so the match is a new frame and not history. `--composer` additionally requires the cursor to sit on a row of the composer box, in the chat or the overview's launch chat; `--marker` may then be left out to wait for the composer alone.

Stable handles from the product:
- The composer box: a top rule closing in `╮`, typing rows closing in `│`, and a bottom rule closing in `╯` that carries the footer (`+`, `|`, `+` in ASCII). Typing starts at the box's left edge, with no prompt. `terminal_screen.composer_box` finds it.
- `Browsing · Esc returns`: an inspection or scrolled view.
- `Effort`, `Permissions` and `Copy last answer`: natural-height chat info above visible feed, opened with Alt-I (`--keys M-i` or `--hex 1b69`) or a click on the chat’s own Session/model/effort line or `alt+i info`.
- `alt+d details`: separate submission repair/identity page while an original is held unresolved or rejected (`--keys M-d` or `--hex 1b64`).
- `Start of conversation`.
- `Your chats keep working while you are away.` and `Resume: rui session resume …`: shown after exit.
- `Run Bash`: the consent prompt.
- `Fixture answer N: received "…"`: the fixture echoes the exact received text.

Fixture policy, chosen by the latest user text:
- `tool demonstration`: three Bash calls (`ls`, `exit 127`, stderr plus `exit 1`), then a summary.
- `image consent check`: one built-in `read_image` call for `design/checkout.png`, which needs consent in ask mode; no file is read before approval.
- `consent check`: one 32-line Bash command, which needs consent in `approve`.
- `long bash`: one Bash command that sleeps 8 s, so a Session runs Bash long enough to stop.
- `show environment`: one Bash call that prints `CLIENT_MARK`, `HOST_SECRET`, `command -v brew` and `PATH`, so a run can show which terminal's environment Bash got.
- `start a child`: one Bash call that starts Session `child` with `show environment` through `rui session start`.
- `relay to ID: TEXT`: one `message_agent` call that sends `TEXT`, everything after the first `: `, to Session ID, so the recipient's Turn starts from a peer Message. Without `: ` it sends `show environment`. Text that itself contains `show environment` runs that policy instead.
- `hold answer`: no reply until the fixture closes at run cleanup, so the Turn stays working however long the run takes.
- `parallel bash`: two Bash commands issued together that sleep 12 s and 20 s, so two calls run side by side.
- `slow`: the answer streams for about 10 s.
- `rate limit`: HTTP 429 with `Retry-After: 8` the first time that text arrives, then an echo. The Session retries for 8 s.
- `model gone`: HTTP 404 with a `model_not_found` error the first time that text arrives, so the Turn fails as `Model not served` and the Host records a refusal for that connection and model. Later text echoes normally.
- `retry after refusal`: HTTP 422 on the first request for that text, then the normal answer when the Session retries.
- `invalid output`: a stream that is not JSON, so the Turn fails.
- `compact rich answer`: a short markdown answer that fits a heading, inline code, a fenced block (including a blank and wrapped row), table and link in both frame sizes; used by `markdown`, `day-chat` and `no-color`.
- `rich answer`: a markdown answer with a heading, list, code block, table and link, in both answer modes.
- `long answer`: the fourteen-step Host explanation, in both answer modes.
- Anything else: an exact echo by default, or believable prose with `--answers realistic`. Tool summaries follow the same answer-mode choice.

The fixture never runs out of replies, so an extra submission shows up as an extra request and doesn't fail.

The scripted proof journey (compose → draft cells → submit → answer → exactly one provider request and one new capture key whose saved text is exactly the draft → Ctrl-C restoration):

```sh
$V journey "$RUN" j1 --surface tmux-detached   # or pty / tmux-attached
```

## Evidence

Everything lives under `$RUN/evidence/`:
- `commands.jsonl`: every Rui CLI call, with argv, rc, stdout and stderr.
- `injections.jsonl`: every injection. Records the mechanism (`fifo`, `tmux` with exact `send-keys` argv, `client`, `kill`, `replay`, `gui-open`), the payload hex and text, and monotonic `t_ns` and `t_end_ns`.
- `terms/NAME/input.jsonl` and `input.bin`: the bytes Rui actually received, with monotonic `t_ns` and offsets. In tmux they include terminal replies such as `ESC[?2027;0$y`.
- `terms/NAME/output.bin` and `output.jsonl`: every output byte.
- `terms/NAME/frames.jsonl`: every committed frame, with `t_ns`, generation, cursor and output offset. Use it for initial and draft cells and for timing.
- `committed.txt` and `display.txt`: the latest committed frame and the latest screen, frame or not.
- `meta.json`, `exit.json`: the wrapper and Rui PIDs, target rc, `stty -g` before and after with PENDIN/FLUSHO masked like `terminal_restoration_integration.py`, whether the alternate screen was active at exit, and the main-screen tail (resume hint).
- `shots/`: snapshots.
- `provider.jsonl` and `provider/request-NNNN.json`: every model request, with the exact user text, kind, headers (minus Authorization) and the full body.
- `$V evidence "$RUN"`: exports `request list`, each key's `request inspect`, and Session inspects into `export/`. Writes `timeline.txt`, which merges injections, received bytes and provider requests on one monotonic clock, and `summary.json`.

Proof standards:
- Drive the real `session resume` user path. Never use internal setters or test endpoints.
- Capture the action and the resulting state, before and after, by generation.
- Verify side effects: provider request count and text, capture keys with their saved text (`HOME/.config/rui/requests/KEY.json`) and `request inspect` result, saved results.
- The provider is the only mock. It sits at the production HTTP boundary.
- A surface you did not exercise is not covered by one you did. PTY, tmux-detached, tmux-attached and physical terminal are different surfaces.
- Name the input layer of every input claim:
  - L1: FIFO bytes;
  - L2: tmux `send-keys`;
  - L3: bytes typed into an attached tmux client PTY (`--via client`);
  - L4: a physical keyboard or wheel in a GUI terminal.
- Hardware claims need L4. L1–L3 replay is not hardware coverage. A missing human or permission makes the result BLOCKED.
- Report every result as `PASS`, `ISSUES` or `BLOCKED`. Include the SHA, the binary sha256, the run path, the method, the first wrong state (or what was observed), controls and limits. Non-reproduction is not PASS for a reported bug. Say what was tried and at which layer.

## Cleanup

```sh
$V cleanup "$RUN"
```

Cleanup runs `evidence` first, then:
- kills the private tmux server only (`-S RUN/tmux.sock`);
- runs `rui host pause --store`;
- stops each PID in `owned.jsonl`, but only if its start time still matches;
- archives the Store to `evidence/store-after.tgz`;
- removes the scratch tree.

It never kills by process name. Evidence under `~/.cache/verify-rui/runs/ID/` survives. Check with `ls "$RUN/evidence"`. Run cleanup after failed attempts too. `$V list` shows runs that are still `LIVE`.

## Gotchas

- Opening a terminal in tmux makes Rui receive DECRPM replies (`ESC[?2027;0$y ESC[?1007;0$y`). These are terminal reports, not typed input. A PTY run receives none.
- Rui exits 0 after Ctrl-C and SIGTERM, and prints `Your chats keep working while you are away.` on the main screen.
- Esc completes only after the decoder's lone-Esc deadline. Wait for the next frame before sending more bytes, or they join it as Alt-key input.
- PENDIN can be set after exit when input is queued. It is kernel-owned and masked in `termios_restored`, and the raw `stty_after` is kept.
- The tap's wrapper shell (`/bin/sh -c`) is the session leader. Rui is its only child, and `signal` resolves and verifies that child.
- Parser-level decode events are not exposed by the product. Use received bytes plus committed frames plus `replay`, and state that limit.
