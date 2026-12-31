# Session UI and terminal lifetime

Code and tests own the Session UI and terminal lifetime; this file keeps only decisions, platform facts and rules no check enforces yet.

### Human entry and authentication

The Session overview is a client view over Session listing and host information, not a Host entity.

Clipboard feedback says the copy request was sent, not that the terminal accepted it.

An existing API endpoint without a reversible `/responses` suffix stays byte-for-byte unchanged unless edited.
Catalog availability and remote key acceptance of a custom service are not promised.
The API binding applies only to prospective Sessions in this terminal.
The API save's supersession check protects settings pairing, not external edits to a user-owned key file.
Old immutable key files and their locks stay for lockless startup readers; each attempt keeps at most one max-key-size file plus its lock, with no eager garbage collection.
A ready API or named connection uses the invocation's Model ID, then a remembered or saved Model ID for that connection.
When neither supplies a Model ID, Rui starts or attaches the Host and opens the Model picker for the selected connection.
The Model picker accepts a typed ID even if the Host lists no models.
Choosing an ID opens a local composer on that connection.
No Session is created while the picker waits for a choice.
A Settings save changes the terminal binding only if the edit changes the connection or Model ID.
A refused replacement is reported but does not fail an otherwise successful login.

The overview caches no last-seen list.
The magnifier immediately left of `+` and Alt-S open corpus search in the overview. The overview shows one result per Session, with the newest matching Activity and an Archived label when applicable. Arrow keys move the highlight; Enter and clicks land on the exact matching Activity in the feed, a tool call on its tool row. An Activity with no row of its own lands on the row before it, with a notice. The search stays open while results are browsed, Escape closes it, and unsent drafts are retained. A narrow terminal gives the overview the full width and Alt-S returns to it from a conversation. Search identifies an index that is still catching up, and Ctrl-R starts a fresh search. At most 1,024 distinct Sessions are exposed in one search; the limit is shown when reached.
`overview_view.Carry` owns archive and restore gestures through ordinary pointer routing.
The sidebar width preference belongs to the current terminal run and applies across chats.
Quietness is never stored or on the wire.
The Host serves the work state and valid actions, never a second copy of the standing; a reader outside Zig derives it from the [Session work](inspection.md#work-state-and-wait-conditions) table.
The creator tree replaced needs-you groups (#1609).
Fold state lives in that terminal, never in the Store.
An automatic in-place Upgrade continues the same terminal run. When both builds support it, the private one-use handoff carries the preferred sidebar width, explicit expanded and collapsed nodes, Chats or Archived, the independent list highlight and viewport, and list, composer or feed focus from before Settings opened.
The replacement resolves these against fresh rows and the current terminal size. User input takes precedence. Missing or invalid window data falls back to normal presentation without invalidating drafts.
Search text and results, open tool details, temporary selections and marks, gestures, confirmations and popups do not transfer. A separate launch starts with fresh window state.

Esc after an Option/Alt-Up or Option/Alt-Down switch returns to the chat just left, before the overview.
While a stop is in flight or unconfirmed the row reads `Stopping…` until a later accepted observation shows changed Host work.
One Ctrl-X stops the open Session from the conversation without asking, because stopping loses nothing.
Keys are read while output waits for terminal credit, so Ctrl-C still leaves.

The overview paints its own look; the conversation and the shell keep the terminal's.
The background query sends DA1 after OSC 11, so a terminal without OSC 11 ends the wait.
Without `COLORTERM`, which SSH and WSL drop, RGB colour needs a `TERM` or `TERM_PROGRAM` that names a terminal drawing it, or Windows Terminal's `WT_SESSION`; anything else gets 256 colours.
Leaving resets the terminal's background with OSC 111.

Empty-Session creation captures `require_model` rather than binding to an observed Host instance, because the receiving Host and Store own capability admission and replay.
Low-level configuration without that capability condition stays available for offline setup.

The footer's model choice waits for the model-list answer before it opens.
A failed default save shows on the Model field and is not retried.
A new composer uses explicit launch selectors, then the last confirmed connection, model and effort for this Store, then saved defaults. If the remembered connection is unavailable, the composer requires a replacement before it can send.
Usage is shown only for device-code sign-ins: a browser sign-in's route sends no usage headers, and an API key or plain endpoint bills per use.
Scripts use `session start` with stdin.

`rui session resume` validates the existing Store before attaching to or starting its Host, and never creates an alternate Store.
Resume never guesses a Session: without its ID, run bare `rui` and press Enter on its row.

Codex owns the model identifier syntax; a bad ID fails at the provider's first request, whose remedy is the Model field in app settings.
"codex" survives in three names that are not ours to rename: the device-code page `auth.openai.com/codex/device`, ChatGPT's own "device code authorization for Codex" setting, and `--connection codex`.

`rui defaults inspect` never refreshes, contacts a provider, creates a Host or Session, or imports another CLI's credentials.
Local usability is not proof of remote acceptance, and existing Sessions keep their exact saved binding despite changed preferences, recommendations or credentials.
Authentication stays an explicit shell operation separate from the conversation.
Logout leaves the saved default provider and model selected for repair until the next login.
The device code and a post-install future-default failure (missing HOME or failed save) go to the verified terminal stdout, independent of redirected stderr.

Interactive input uses the single conversation-first frontend under [staged persistent input](#staged-persistent-input).
`--output-schema -` reads terminal stdin, except beside `--instructions -` or in a live Session, and re-entry uses Host facts, not local saved-request guesses.
Exit, interruption or a disconnected caller never cancels Host work.

Ctrl-D exits only when the draft has neither text nor an image.
An incomplete CSI or SS3 sequence times out and ends the caller rather than becoming Message text, and a bare ESC alone may expire without rejecting the draft.
The persistent UI restores the terminal even after a Zig panic, and Rui does not attest restoration through its exit status.
No Host input policy or configurable keymap exists.
Recall passes over a Message the draft cannot hold as typed text, or with parts, with a notice. Recall copies the stored text verbatim. Enter handles it exactly as typed: `/new` runs the command and `//new` sends both slashes.
Alt-Enter adds a line and never sends, because Ghostty sends Shift-Enter as ESC CR.
A bare Esc that expires (80 ms) before Enter is Esc, then Enter, which sends.
ESC before P, X, ], ^ or _ begins a terminal string, never text, and a pending ESC before Ctrl-C or Ctrl-D is discarded so those still interrupt or end input.
Ghostty's legacy table sends modified Enter as an xterm modifyOtherKeys key unasked.

### Desktop notifications

Divyansh decided on 2026-11-10 that Rui tells the terminal about its Sessions only through Mitchell Hashimoto's program status protocol, OSC 7501 (https://www.superlogical.com/rex/docs/build/program-status), and the terminal chooses how and how often to tell the person.
A terminal that does not take the records ignores them.
The clear `state=clear:id=rui` removes Rui's records and no other program's.
Leaving clears Rui's records although the spec lets `done` and `error` outlive the program, because a record of a Session no Rui watches would not change again.

### Staged persistent input

`rui session resume` has no compatibility alias.
New Sessions use the available default tools unless configured otherwise.
Existing Sessions keep their saved bindings and permission modes.
A launch naming `--connection` or `--model` uses the resolved binding for a new composer. A bare wide launch can reopen the newest active empty Session left by an earlier client.
A new composer stays local until the Host accepts its first Message.
The capture carries the selected connection, model and effort, saved creation preferences and the original text or parts.
It requires model admission and carries no working directory or caller environment.
While the result is uncertain, the composer holds its choices and input.
Recovery uses the [original compatible capture](cli.md#caller-capture-and-recovery) and takes the Session ID and original configuration from the receipt.
A definite refusal or failure before capture returns the input to the editor, where it can be edited or sent again.
The admitted chat keeps its connection in the TUI. Its model and effort remain editable on that connection. Rui remembers the tuple after first Message admission or an acknowledged model or effort edit. For edits, the direct or recovered Configure receipt supplies the exact accepted choice, even if Current has moved on or the terminal leaves before refreshing. `/effort LEVEL` also saves the explicit level for new chats, and `/effort default` clears that override. The accepted chat may still have a resolved effort, which remains part of its remembered choice. Chat model and effort pickers leave the explicit default effort alone. An explicit edit to the default Store, connection, model or effort supersedes the remembered tuple, whether saved in Settings, through `rui defaults configure` or through `/setup`. A confirmation from before that edit cannot restore the superseded choice. If reading or saving preferences fails, Rui reports it in the terminal, including when it joins the admitted request on detach.
On detach the caller restores the terminal, then the frontend joins its borrowers and writes guidance, then the notice prints.
Stopping the frontend never cancels Host work: a received Message, Decision or command keeps running.
No borrower is joined while the terminal is raw, except a returned conversation's reader, which waits at most for the transport's cancellation poll.
`keypress.zig` is the one classification of a terminal key.
Incomplete input stays fatal after terminal cleanup.
Exit cancels both borrowers, the caller restores the terminal, then the frontend joins both and acknowledges output; joining alone is not final disposal.
A refresh never asks a selector naming a different Store about a held accepted Message, and sending stays held until that Store is reopened.
The Host is asked before the page, so a Turn taking the Message afterwards still finds its row.
Each Client borrower has one join and, for streaming activity, one acknowledged 4-KiB delivery window; workers never write the terminal.
Read errors grant no admission or absence certainty.
Optional stderr diagnostics are bounded and nonblocking.

The conversation frontend is one full-screen libvaxis interface; there is no inline renderer or renderer selection.
Interactive entry requires a terminal and refuses `TERM=dumb` with guidance before changing any Host or Session state.
Bypass mode keeps its safety warning.
Routine capture, reserved keys, proposal fields, resize notices and repeated attention prose stay out of the transcript; unconfirmed or rejected submissions keep actionable notices.
The client fails an image Message read when a Text part misses its certified length or digest.

Tool activity's tail row never counts calls.
A locally held submission uses the faded bubble at once and keeps its recovery or rejection notice below it.
A Host queue not yet matched to the local key shows as a Host queue summary rather than guessing whether its newest line is the local Message.
A stop finds excluded Messages by walking Admission-only pages backward from itself, with no previous read's state deciding placement.
A page asking for every kind carries `aggregates`; any other page carries `aggregates: null`, meaning not read, never an empty queue.

Observing a Host on another wire never grants ordinary client readiness.

The interface preserves the shell's previous screen; conversation output enters no native scrollback, so terminal search covers only the shell.
This is accepted for one library-owned renderer.
There is no history mode, frozen transcript or seam listing.
Sending invalidates a page requested before it.
The feed prefetches about one screen above and below the viewport.
When the window fills, an explicit scroll can evict rows at the opposite edge even if the viewport still has room.
Inspection and Action pages remain separate bounded documents.
There is no Message page: every message and tool output opens in place in the feed, and a search hit lands on its row there (or the row before an item the feed shows no row for).

A turn still working folds its finished steps like a finished one.
A step heading too wide for its row drops the duration and wraps under its text, and its rows are one target: the pointer on any of them lights them all, as it does for any wrapped heading.
The Host returns the range, count and first and last times of adjacent steps. The feed draws the count and duration and fetches pages of steps when the group opens.
Drag copy and Alt-drag quote include visible step details. Both skip closed groups and generated step counters.
Opening tool output, or a long sent message's whole text, changes neither the Store, model-facing text nor the wire protocol.
A collapsed message opens in place under the same open set as tool rows, and ends in a mark that closes it; a row past the feed's row limit reads whole in pieces as it scrolls.
Row text is a function of its Activity row and the open facts.
The open sets change only when a toggle's read lands: a failed, cancelled or superseded read leaves the row as it was.
Neither open set nor any output is saved.
Left on an ordinary feed item or at the very start of a draft focuses the overview. The draft may contain text. At a later line or wrap, Left still moves the caret. A foldable item keeps both arrows, including Left when already closed. Right on an ordinary item returns to the composer. F6 switches between chat and overview without activating a row.

The overview starts on the open Session when its row is visible in the list. Right opens the highlighted Session. In a narrow terminal the overview fills the screen while the chat stays open. Returning to the same chat preserves its focused field. Switching chats saves the draft and caret for each Session.

A tool group or tool opens or closes from a click anywhere on its heading row, a long part or message from a click on its "more lines" or "show less" row, and any feed row from Enter once Shift+Tab has put the keys on it. A click anywhere else on a row selects it and puts the keys on the feed. A long tool part has one control, its "more lines" row; the Input and Output labels are plain.
NO_COLOR removes colours and backgrounds, not the indent.

The app does not enable alternate scroll mode 1007.
Every visible chooseable row or control has a click action matching its keyboard activation.
New Session starts an existing task draft as Enter does; with a blank draft it selects the composer without creating a Session.
Rui's pinned libvaxis patch keeps wide clusters, window-wide words and words crossing a style change off the row edge.
The renderer neither enables Unicode mode 2027 nor requires Kitty graphics or a particular emulator.
There is no cell-count ceiling and no minimum window size: shrinking to one cell keeps the draft, caret, any held original and a waiting request, which stays answerable after growing.
Widgets clip or omit lower-priority rows.
32 MiB is a regression target measured by the `App memory` test, not a runtime allocation ceiling.

A printable key outside an editor owned by Settings closes Settings and inserts it at the retained draft caret.
An approval arriving while a panel is open does not steal focus; closing the panel restores it.
Chat info omits a missing context estimate, since neither `unknown` nor an invented zero is a measurement.
The allowed tool set is distinct from each Operation's frozen effective offer, and an edit never rewrites an admitted Operation.
While a post-Configure Current read is pending, the footer shows `Updating…`; the composer can still send.
Configure recovery uses `rui request recover KEY`; chat `/recover KEY` owns only its original Message.
Departure guidance warns that recovery can apply an old Configure after a newer edit.
`src/chat_info.zig` never imports `SessionFrontend`.
Chat info shows no Session IDs, Store paths, recovery records, raw errors or process counters.
Scripts keep `rui session inspect` and `rui session configure` for the settings the panel omits, including compaction overrides.

Complete Action inspection is staged in an independent unlinked file before choice readiness.
The decision uses the current Action ID and the tool arguments inspected for that same ID.
A request starts at its top.
Returning to a paused Action requires fresh input.
Typed chat info configuration, `/setup` and `/result KEY` run on the reader worker once the current read finishes; editing continues, but a Message waits.
One conversation command runs at a time.
Slash completion offers built-in commands only.
`/reload-skills` reports that the command is no longer available.
Rui does not expand skill names in Message text.
`/effort LEVEL` also saves LEVEL as the effort new Sessions start at, as `rui defaults configure --reasoning-effort` does.
`/rename NAME` takes the rest of the line as one value, and the next listing shows the new label at once.
A `/requests` row offers only what applies; a rejected original is released by `/discard` and has no row.
Typed `/recover`, like Ctrl-R, retries nothing while an Action waits.
A quote or backslash ends the slash list, because that text is the shell grammar's.
The footer shows the keys available now.
Esc closes the keys reference back to Settings before any other close, and never leaves a conversation on that first press.

`/copy` reads the newest assistant answer after the current read.
Rui cannot see whether the terminal took the clipboard bytes.
`/copy file` replaces an earlier file or a link at its name, never following or changing a link's target.
A failed `/copy file` read removes the temporary file and leaves the name as it was.
Non-TTY conversation invocation is refused; one-shot and pipe commands keep their contracts.

Sent user Messages, received peer Messages and assistant text share one Markdown renderer. Typing and pasting have identical semantics.
The composer shows source. Tool inputs and outputs stay literal, including the arguments to `message_agent`.
Search snippets show the original text so a match inside a link destination stays visible.
The whole-message copy mark copies the source. Drag copies the visible selection and Alt-drag quotes it.

A peer's label is looked up per row and never copied into the Message, so a rename shows on every row.
Received rows group with successful tool rows and other received rows with no blank line. A failed send keeps block separation.
Opening a group shows each received Message as a collapsed sender summary. Standalone received Messages start collapsed too.
Open the row like a tool to read the Message. Clicking the sender follows the Session link.
When the first Message comes from a peer, the unlabelled Session title shows the sender summary with its Session ID.

Alt-left-drag is Option-left-drag on macOS Ghostty.
Rui changes no terminal preferences or mouse-modifier modes; terminals that intercept the chord cannot offer quoting, and ordinary drag still copies.
No undo history or quote-selection mode is introduced.

Denied and rejected calls use neutral presentation with explicit outcome wording, distinct from execution failure.
Each call gets one permanent contextual outcome and no permanent start line.
Full-group Tool Result publication and original call order are unchanged, so a settled sibling can stay visible while another is unresolved.
Reopening reconstructs presentation from saved facts; call identity, never matching description text, correlates updates.

A failed opening draws none of its content.
Session listing rows derive the same work value as Activity pages.
Every input of the context estimate takes a Session position and every settings change a revision, so the Session line follows each without reading Current when nothing changed.
A page delivered after a later change still applies whole, and the next page supersedes it.
The Store assigns admission IDs in Session position order, so a page that ends before a Message, or one read before its acceptance, does not clear it; a page delivered before its acceptance joined does.

### Chat input and User message bands

Renderers never choose RGB values; only the theme owner does.
An answer revealed with no Activity acceptance time shows only the copy mark.
A reveal draws nothing while the blank row below its message is off screen.
A collapsed message reveals its time without the copy mark, because the feed does not hold its whole text.
The footer is never animated.
Attached child Sessions are not counted in `& N`, because the sidebar already lists them (Divyansh, 2026-12-02).
No overview owns a copy of an empty chat's model and effort.
`▪ stop` shows only while Ctrl-X would ask to stop the work the conversation shows, not while a stop of that work is open (Divyansh, 2026-10-31, front-end plan PR 5).
Footer notice priority: an unresolved Permission Decision, then the newest local notice, then the overview's state.
Opening and Permission Decision progress use the footer notice area.
Conversation text starts at the top of the screen, with tool rows and the live line after its last line (Divyansh, 2026-10-31, front-end plan PR 3).
CLI reads keep ANSI foreground codes matching the theme roles.
Content cannot select a style; escaping, exact permission text and terminal cleanup guarantees are unchanged.
The transcript is authoritative and the UI a projection of it (Divyansh, 2026-11-25).
A collapsed TUI tool row takes its canonical outcome heading from Activity metadata. The saved output is first authenticated on expansion, so a failed read leaves the heading closed. Plain rendering authenticates the Tool Result before emitting its heading.
Label-only observation uses admission-certified metadata under the public Session activity contract.
Opening tool output reads only that row again, without moving the feed anchor or live scan cursor; older headings stay reachable by scrolling.
A late content, integrity or rendering failure after visible output is fatal after terminal restoration, with no retry or rollback.
Feed reads use the public Activity and content reads, independent of Admission, with no history cache or new Host route.
Ordinary preparation failure exposes no row content and keeps the draft for an explicit retry.
The client does not interpret the server's schema.
Allow once acts even when some rows are off screen: there is no approval veto for content outside the bounded viewport.
Trusting the person using the tool, without requiring proof they read the command, follows Divyansh's 2026-11-09 decision.
Drawing is not a flush receipt: there is no one-frame delay, reading gate or per-key offer spending.
Plain Deny sends only that decision, with no Message or deferred denial on exit.
The Host revalidates the exact Action at admission even if an external decision resolved it while displayed.
`rui action inspect` shows the arguments and one-shot allow and deny commands for the exact Action.
A pending command or inspection waits for the current observation.
A read with no output yet is cancelled and repeated; once the UI owns a nonempty window, that read completes first, so output is never replayed.
Only a successful joined observation advances Current and the activity cursor.
A feed fill is eligible only after a joined opening establishes its edge; a null cursor before that join is not evidence of exhaustion.
Ordinary feed or tool-output preparation failure is recoverable while active but reportable on exit; rendering failure is fatal.
Started synchronous filesystem work cannot be preempted, so cleanup may await its return after restoration.
Cancellation affects local exchanges only and never stops Host work; the separate provider reader keeps its own drain/flush contract.
App opens `/dev/tty`, requires a controlling terminal and never falls back to stdin or stdout.
Restoration follows App's behaviour with no Rui-specific deadline or confirmation protocol: vaxis logs a failed termios restore, and neither exit code zero nor a saved request proves it succeeded.
The detached notice's resume command carries exact Store and Session selectors, which changed defaults cannot retarget.
SIGKILL, a fatal native crash or emulator loss cannot restore orderly; if the shell is left raw, run `stty sane; printf '\033[?2026l\033[0m\033[?2004l\033[?25h\033[?1049l'` or the terminal's reset command.
Host work and captured-request recovery are independent of terminal state; unsent drafts are invocation-local and lost on Ctrl-C, exit or crash.
Test Devanagari in Ghostty, iTerm and Terminal.app before showing the empty chat welcome; until then its title is Latin, since synthetic cells do not establish physical shaping.
