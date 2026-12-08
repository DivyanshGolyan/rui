# Synthetic direct-PTY key matrix

This area supplies the primary direct key/escape/paste/wheel/mouse matrix;
workflow owners apply the gate wiring.
Other qualification gates are unchanged. Physical checks are post-landing,
Ghostty first. Injected bytes establish neither physical-human nor emulator
qualification.

## Commands

The runner requires Python 3.11 or newer, the libghostty-vt that
`zig build screen-emulator` installs, named in `RUI_TEST_GHOSTTY_VT`, and a
native built Rui binary.
Each worker sets its soft `RLIMIT_NOFILE` to 256 without changing the hard limit.
The controller runs up to `--jobs` independent worker processes, each with its own
HOME, Store, Host, provider endpoint, caller, and PTY.

```sh
zig build -Doptimize=ReleaseSafe install screen-emulator
export RUI_TEST_GHOSTTY_VT="$PWD/zig-out/lib/libghostty-vt.so"  # libghostty-vt.dylib on macOS
python3 tests/qualification/direct-pty/test_driver.py -v
python3 tests/qualification/direct-pty/matrix.py "$PWD/zig-out/bin/rui" --output .amp/td4/matrix --jobs 4
python3 tests/qualification/direct-pty/controls.py "$PWD/zig-out/bin/rui" --output .amp/td4/controls
python3 tests/qualification/direct-pty/matrix.py "$PWD/zig-out/bin/rui" --output .amp/td4/ghostty --jobs 4 --vectors tests/qualification/direct-pty/ghostty.json
```

Output directories must be fresh. `--row NAME` is repeatable.
`--list` lists the selected stable row names.

The default inventory covers editing, graphemes, unbound modifiers, Kitty keys,
double ESC, marked paste, explicit fragmentation, bare ESC expiry, incomplete
input, rejection, resize, and raw Ctrl-R recovery. Seeded-history rows cover
PgUp/PgDn, Shift-PgUp, Shift-Up, three End forms, Esc return, CSI/SS3 Up
recalling the seeded message, and chat info (clicking the footer opens its fields and footer; Esc returns to the feed).
Unsolicited SGR/X10
wheel and split-X10 reports must leave submitted text unchanged.
The bare ESC expiry row first sends a real `TD4 saved conversation` Message
through the same resumed chat and waits for its answer. This makes its only
Session a populated conversation: a Configure-only empty Session intentionally
disappears from the overview on departure. The row waits 150 ms after Esc and
requires the chat box's "esc again to clear" notice before sending anything else: only an Esc
that expired alone shows it, since an Esc joined to a later key reads as Alt+that key.
It then sends three Lefts: two move the caret to the draft's start and the third leaves
with the draft kept. The row then observes that known conversation
name, the pinned New Session and Settings rows and the overview footer with no editor,
then selects the sole conversation with Home, Down, Enter (the pinned New Session action
may remain selected). It requires the exact restored `ab` draft with its caret at the start
before typing `Z` and submitting `Zab`; a replacement empty Session cannot satisfy that check.
Provider requests must be exactly the seed Message followed by `Zab`.
Navigation moves the continuous-feed anchor without switching documents; its
reserved chip row never changes feed height. Checks cover exact seeded-history
ranges after entry, intermediate Down/PgDn steps and End/Esc return,
distinguishing one-line movement from page movement. At 80×24, the feed shows
18 numbered lines away from end, or 17 plus the answer’s last line at end.
It observes a later printable composer marker before checking each range, then
clears that marker with Ctrl-U. The ordered marker prevents an intermediate
frame from crediting an overshooting key batch; it never submits a Message.

**A green default run is not complete Ghostty conformance.** `ghostty.json` is a
separate mandatory conformance workload with no expected-failure conversion.
It checks Kitty and legacy case27 Shift-Enter, Ctrl-Enter ignored with the draft kept, and encoded
Ctrl-R recovery. On the unchanged renderer base, the Kitty modified-Enter
probes pass; legacy case27 modified Enter and both encoded recovery probes
remain runtime failures until the renderer owner supplies a separately approved
fix. Ghostty v1.2.3's default legacy modified Enter encodings
are `ESC[27;2;13~` and `ESC[27;5;13~`; this runtime does not negotiate Kitty or
modifyOtherKeys. TD2 owns the exhaustive split-vector and editor-policy matrix.

The direct key workload does not replace the pinned renderer campaign's
submitted-frame, tool-row, status-freshness, consent-context, external-decision,
or restoration witnesses. Keep those owning checks; do not credit them from a
key result. This harness does not prove rendering-delay precedence or physical
terminal behavior.

## External byte sequences

`--vectors FILE` accepts a JSON array. Every row has a unique filesystem-safe
`name`, a `scenario`, and `chunks`. An input chunk contains `hex` and an optional
`delay_before` in seconds. A resize chunk contains `resize: [columns, rows]`.
An `editor` row supplies `expected`, the exact submitted Unicode text.
With `reopen_draft`, it first checks that `chunks` returned to the overview,
reopens the sole populated Session and checks that restored draft (caret at `reopen_caret`, default its end), then runs `submit_chunks`.
With `esc_notice`, it waits for that text after `chunks` and then sends `leave_chunks`.
Such rows first admit the seed Message described above; unsent empty chats are
not expected to remain in the overview.

```json
[
  {"name":"split-left","scenario":"editor","chunks":[
    {"hex":"61631b5b"},{"hex":"44620d","delay_before":0.02}
  ],"expected":"abc"},
  {"name":"original-recovery","scenario":"recovery","chunks":[{"hex":"12"}]}
]
```

The `recovery` scenario loses the first real Message reply. It waits for the
optimistic original Message with its attached `Not confirmed · ctrl+r retries original`
note, then checks that recovery clears the note without adding a success status
or duplicate Message band. It checks a replay of exactly the original key and
wire bytes (also retained unchanged in the saved record), a separately edited next draft
`next cafXé!` with caret column 11, and then `next cafXYé!` after `Y` and Enter.
The original is `original éZ`. Provider requests must show exactly these two
Messages, with no duplicate provider execution. Encoded recovery probes can
replace the raw `12` chunk without changing those assertions.
The provider hold is released and the original answer observed before recovery
input; a failing recovery wait therefore cannot expire that hold and trigger a
confounding provider retry.

The `rejection` scenario
requires a visible refusal with no capture or request, then successful fresh
`valid` input. Fixture Configure's pre-existing capture is the baseline.

## Evidence and limits

Each row retains `input.bin`, `output.bin`, `stderr.bin`, timestamped
`events.jsonl`, its input JSON, result, and cleanup receipt. Direct output is
saved before the shared `ScreenCapture` observer parses committed frames.
Observed events include the committed screen and caret, not just a mode label.
Recovery also retains exact Message exchanges. Provider requests are synthetic.
HOME, Store, credentials, and scratch are never copied into evidence.

The manifest records the source commit and tree, native platform, interpreter,
binary SHA-256, and runner source hashes. A row reports `passed`, `assertion`,
`setup`, `timeout`, `error`, or `interrupted`. Worker exit codes distinguish
assertion 1, setup 2, timeout 3, and other error 4. The controller exits nonzero
for any failed row. INT, HUP, and TERM retain exits 130, 129, and 143 after cleanup.
Controls require an intentionally wrong exact-byte expectation to fail at the
Message assertion and prove owned Host and caller retirement after each signal.
Wrong page, Shift-Up distances and overshoots must fail at the exact
history-anchor assertion, rather than merely entering and leaving Browsing.
They also inject setup interruption before/after provider start, after Host
start, PTY acquisition and caller launch. The controller
requires both a matching passed receipt and zero worker exit; a late crash or
signal cannot turn green.

Send timestamps record the test driver's calls, not kernel arrival or frontend
processing times. Zero-delay chunks need not produce separate reads. The 20-ms
fragment splits, 150-ms bare ESC wait, and two-second incomplete-input checks do
not prove precedence when rendering delays input service. PTY output checks do
not establish physical key delivery or native emulator cursor placement.
