# Session UI and terminal lifetime

## Accepted contract

### Human entry and authentication

Bare `rui` on a terminal opens the **Session overview**, a client view over Session listing and host information, not a Host entity.
Listing alone neither creates nor resumes a Session.
It captures canonical cwd before starting or attaching the selected Host (default Active Capacity 100) and resolves only a locally usable supported provider for prospective Sessions.
An unavailable or ambiguous choice opens the sign-in dialog, as does app settings Sign-in, without creating a Session or Message.
Dialogs sit in the composer's closed box with their labels on its edges, and `Dialog.zig` owns that layout.
Root consumes a dialog's input, so nothing behind it receives a click or wheel.

Keyboard activation and editing require the last drawn control to still be the live focused control on the same page and attempt; mouse actions keep their exact drawn hit target.

Both authentication methods reuse the plain CLI login owners on one joined worker.
Paste alone never confirms a browser callback.
Copy URL and Copy code copy only the exact value in the last drawn frame, and only when it is fully visible; clipboard feedback says the request was sent, not that the terminal accepted it.
Change method and Back cancel through the publication gate and wait for worker settlement; a publication that wins cancellation still settles truthfully.
Under WSL, browser launch prefers the Windows browser, with the graphical Linux opener as fallback.

API form: paste custody cannot cross fields or become an action.
Base URLs reuse `endpoint_value`'s HTTPS Responses API admission, and an existing endpoint without a reversible `/responses` suffix stays byte-for-byte unchanged unless edited.
Custom services need an explicit valid model ID; catalog availability and remote key acceptance are not promised.
The binding applies only to prospective Sessions in this terminal.

API save reuses `host_start` and the private-document owner.
It validates the whole sparse document before the publication gate, creates a fresh immutable owner-only key file, then publishes endpoint and file source in one lock-held update.
Under that lock the saved endpoint, key source and authenticated mode must still match what the form froze; otherwise the attempt is refused as supersession, even if the new key would work, and Retry reloads current settings.
This protects settings pairing, not external edits to a user-owned key file.
Old immutable files and their locks stay for lockless startup readers; each attempt keeps at most one max-key-size file plus its lock, with no eager garbage collection.
An uncertain post-rename publication retains the key and offers a conditional durability recheck that never overwrites a superseding pair.

An already-chosen, locally usable binding reaches the starter without inspecting startup-only documents.
An already-chosen API binding with no explicit invocation model returns to guided sign-in even for a standard service, because Host facts name routes, not endpoints, so Rui cannot guess a custom service's model.

Connected requires the starter's fresh-launch evidence; adopted, racing or unverifiable Hosts remain Saved, not active, and recheck never restarts work.
A running Host that does not serve the chosen provider is reported, not restarted.

Credential publication, OAuth default saving and Host activation settle through one joined outcome, and a departure after restoration reports once.
Before another attempt changes page or frozen authority, the whole outcome moves to a private unlinked scratch file; `SignIn` caps that deferred prefix at sixteen receipts, so retries cannot grow without bound, and a failed append overwrites the same tail on retry.
Output failure is explicit, never inferred as zero-byte delivery, and the first retained operation error decides the exit status.
A refused replacement is reported but does not fail an otherwise successful login.
When all three selectors are explicit, unreadable future defaults cannot block the overview; otherwise the post-login choice rereads them.

When the Host goes away the overview stays open and says so on one line, `▪ Host stopped · start`; a click uses the same launch owner.
A Host that ended unasked (crash, SIGKILL) is started once by itself.
A stop by `host-stop` (pause, stop, an Upgrade's swap), by the launcher closing stdin, or by SIGINT, SIGTERM or SIGHUP is not restarted, nor while an Upgrade holds the Host.
The stopping Host leaves a stop record beside its Store lease, removed by every Host start; an unreadable record counts as asked.
At most one automatic start runs per overview, with no retry or backoff.

The overview refreshes about once a second with `session list` `since`; no last-seen list is cached.
On launch the first list request precedes the Host observation, and a first presentation that includes the list waits up to 150 ms from initialization for the live answer, then opens regardless.
A narrow resumed chat does not hold for its hidden list; a wide bare launch that reaches the deadline shows the overview, and the chat joins when the answer arrives unless the overview was already used or left.

The list's top row holds the `Chats` and `Archived` tabs and a new-chat `+` at its right end; search is not designed yet.
There is no separate New chat row.
`+` does what New Session does, and Home selects it, so Home then Enter still starts a chat.
New Session from a conversation follows the frontend's new-chat departure policy: retained drafts are preserved and unsafe departures are refused before the frontend retires.
Selecting a tab by keyboard never implies a filter change, and activating the current tab neither reloads nor toggles.
Alt-A archives the selected Session through the archive owner, stopping its work first when required, and leaves the draft, caret and retained original unchanged.
The overview core owns the archive and restore request ledger and worker effects; `/archive` and `/unarchive` in an open chat forward intents to it for the exact open Session, even if absent from the listing, and never run a separate CLI mutation.

Holding the button on a row and moving off it carries the chat to the tab that takes it (Archived for a live chat, Chats for an archived one); releasing there archives or restores through the same requests as Alt-A, and any other release or input ends the carry with no request.
vxfw sends each mouse event only to the widget under the pointer, so `overview_view.Carry` alone owns the gesture, and Root reports every press, free move and untaken release.

The Archived tab draws a window read from the Host one page at a time, newest archive first, flat (never nested under a creator, never pinned first).
The overview holds only the window plus a margin, never the whole archive, while the live roster stays held across tab switches.
A window row carries only reference, archive order, stop time, label and first Message, so it reads the same whichever path delivered it.
An accepted window row supersedes an older staged roster membership for that Session and Host; staged work still settles by its own read version, and a missing row proves only the window omission, not that the Session is Active.

While a conversation is open the refreshes continue without the screen or input, for [desktop notifications](#desktop-notifications).

Marks, ages, column alignment and tint come from one shared presentation owner for the full list and the conversation sidebar; neither renderer derives its own policy.
The selection is the tint alone: no row, tab mark or Settings is bold because it is selected.
Ages run from `WorkState.since` through the displayed-state projection, including queued rows, and rows show no Message excerpt, command, cause or Workspace detail.
The lit-row and control rules are enforced by the SUI-246 and SUI-247 tests; a control never takes the selection tint or reverse video.

The top line is the counts line, which replaces the headline and Host health line; `rui host status` keeps the full Host facts.
Memory is shown as totals only: `rui` is this TUI plus its Host, and `tools` is the processes below it.
Each process counts its physical footprint (`phys_footprint` on macOS, `RssAnon + RssShmem + VmSwap` on Linux), summed over the Host's process tree by the pure core `process_memory`; a tool that leaves the tree is not counted.

The list is a card at every width, alone or as the sidebar beside a chat, with page ground, not a rule, separating it from the chat.
The Settings row shows either the unlabeled quiet memory figure or a visible update control, and an available, running or failed update replaces memory completely, even when both would fit.
Chat info shows no app memory.
The update label is `Update to <version>`, `Updating…` or `Update failed` (click retries); the current version and success show no label.
The drawn update target carries its identity to the overview core, which decides whether to start the same Upgrade owner as the Version row; the shell does not decide.
Upgrade availability and progress belong to that owner, not the sidebar, and the chat footer carries only chat news, never update availability, progress or completion.

A Session with no `from_person_at` dims its whole row in the list and sidebar unless it needs a decision or failed, so even stopped rows recede in a chat the person never wrote in; the open empty New Session stays normal.
Quietness comes from `session_class.classify`, never stored or on the wire.
That call reads `session_work.standing` (needs you, working, queued, failed, done) and whether a decision is served, with an Archived row reading done; the quiet rule, needs-you navigation and counts line all start from that one result.
This viewer's own pending stop changes the mark and count bucket, never the standing.
The Host serves the work state and valid actions, never a second copy of the standing; a reader outside Zig derives it from the [Session work](inspection.md#work-state-and-wait-conditions) table.

The overview nests Sessions under their immediate listed creator, except in the Archived view; nesting is indent only, with no guide glyphs.
A missing or filtered creator leaves a Session at the root, and pinned Sessions form separate roots.
The Host provides subtree timestamps (ordering siblings) and descendant counts (collapsed badges, excluding pinned branches); an archived descendant and any live branch behind it contribute nothing to its former ancestor's badge, though the refresh still carries changed archived rows so they can leave the Active roster.
The creator tree replaced needs-you groups (#1609).

Alt+Left collapses and Alt+Right expands the selected Session (the legacy Alt-b and Alt-f reports too when the list has focus; in the composer they stay word motion).
A primary double-click on a parent within 300 ms toggles its descendants; a parent chat opens on release once the interval has passed, a childless one on first press.
Trees start expanded and only the person folds them; Rui never folds or unfolds on its own, and fold state lives in that terminal, never in the Store.
While the pointer is over the list, or for 3 seconds after the person's last key on it, the order holds; on release each moved row flashes once for 700 ms.
When rows that need the person sit outside the viewport, an edge pill reads `↓ 1 needs you · Alt-?`, and Alt-? opens the next such Session, even one hidden in a collapsed branch.

Exactly one blank noninteractive row separates pinned and unpinned Sessions when both show; selection and overflow counts exclude it.
Each drawn row keeps the name it was drawn with, so a click means what the person saw even when the list changed, and a Session gone by then opens nothing.

The list's input reaches `overview_view.step` as a semantic action from one key table; clicks carry the identity drawn in the frame.
Enter, Right or a click on a Session row opens it, or returns focus to its chat input without a Host request if already open.
Printable keys and bracketed paste are ignored: the overview has no editor, draft, command list or footer focus.
The core owns selection, opening admission and pending or uncertain creation; the shell applies effects.

Without an open chat the list uses the full width.
On bare launch at 100 columns or wider, Rui waits for the first listing and opens a chat with focused input beside the sidebar-width list; below 100 it opens the full overview.
If the listing fails, the Host is unavailable, or creation is refused or unconfirmed, it shows the overview and its recovery controls.
The choice is made only at launch, so widening later opens no chat.

Option/Alt-Up and Option/Alt-Down switch to the previous or next Session in the list's projected order at every width, even while typing.
Each draft, caret and rejection stays with its own Session, and switching sends nothing; the shortcut uses the existing opening and departure admission guards.
It anchors to the open Session, doing nothing if that Session is not in the projected list.
Esc after such a switch returns to the chat just left, before the overview.

At 100 columns and wider, keys go to the list or the chat beside it, one at a time.
Left on an empty draft gives keys to the list; a draft with text, even with the caret at its start, takes Left as an edit.
Below 100 columns Left on an empty draft leaves the chat as Esc does; Esc and Ctrl-G leave the chat at every width.
The inactive pane's text dims on focus change while both stay readable and clickable, and a click on either gives it keys.

Ctrl-X on the overview sends an ordinary `session stop` for the selected row, with the CLI's capture and recovery; the Host decides whether it may stop this work.
A second Ctrl-X confirms; Esc only cancels; any other input cancels before it acts.
Every creation and stop is an entry in the core's request ledger until a definite answer removes it; a full ledger refuses new requests and evicts nothing, and departure prints every entry left.
While a stop is in flight or unconfirmed the row reads `Stopping…` until a later accepted observation shows changed Host work, with the original request kept open and recoverable.

One Ctrl-X stops the open Session from the conversation at once and asks nothing, because stopping loses nothing.
The overview that lent the terminal decides it with the same ledger and worker, so a Session not yet listed stops too.
While a conversation is open the overview's worker runs stops and listing jobs, stops first, and a start waits for the overview's return.
A canonical Store failure in any overview read, request, step or job ends the overview after the terminal is restored, with no guidance to resume.
Keys are read while output waits for terminal credit, so Ctrl-C still leaves.
Ctrl-D or Ctrl-C leaves the overview; the exit notice says `Your chats keep working while you are away.` and `Come back with: rui`, and retains the exact command that reopens the chosen Store or Session.

The overview paints its own look; the conversation and the shell keep the terminal's.
The shell asks the terminal for its background with OSC 11 followed by DA1, so a terminal without OSC 11 ends the wait, and waits at most 200 ms before the first frame; a later answer still applies, and night is chosen unless the answer is light.
`terminal.zig` alone reads the terminal's environment and holds the table of known terminals.
Frames use 24-bit colour under `COLORTERM=truecolor` or `24bit`, or in a known terminal that supports it (Windows Terminal, recognised by a non-empty `WT_SESSION`, which WSL forwards when it drops `COLORTERM`), and the nearest 256-colour entries otherwise.
Frames end in an SGR reset so no exit path has colours to restore.
`widget_style.terminalGround` sets the terminal's background (OSC 11) to the ground the cells show, and leaving resets it with OSC 111.
`NO_COLOR` leaves it alone, and frames carry no colour: the band and selection are reverse video.

Enter on the `+` mark (Home then Enter) or one click on it captures Configure only, creates an empty Session with zero Messages and opens it through `SessionFrontend` with input focused.
The native owner reads saved preferences once and copies effort and permission mode (or the read failure) into the queued snapshot; neither a default-state cache nor the worker rereads them.
The Host resolves omitted tools, permission mode, effort and compactAt; the only saved defaults added locally are the personal choices.
No Message or Turn receipt is synthesized; only sending text from the chat admits a Message.
A capture failure creates no transmissible intent, and non-TTY entry rejects before any Store, Host or request mutation.

An empty human-created Session appears only while open, pinned, or needed as an ancestor of a visible Session, and is titled `New chat` until first Message admission restores normal naming.
Changing model or effort without admitting a Message does not make an unpinned row visible after leaving.
This is presentation only: Configure-created Sessions stay stored and available through CLI list, inspect and resume, and leaving deletes, archives and reconfigures nothing.
Pending creation is derived from the ledger entry, so Enter and clicks cannot duplicate it.
One settlement handles accepted (retain the reference before opening), rejected (report) and uncertain (retain the capture key, create no new intent) outcomes.

Empty-Session creation captures `require_model` on Configure rather than binding to an observed Host instance; the receiving Host and Store own capability admission and replay.
Scripted Message commands that create a Session keep their capability condition, and low-level configuration without it stays available for offline setup.
Bare `rui` accepts no initial Message operand.

App settings' Model field opens the shared `model_choice.zig` inline editor and match list, also used by chat info; `panel_editor.zig` is the sole refusal and recovery transition for the model filter and Rename.
The overview's worker reads the Host's [`/v1/model-list`](inspection.md#public-session-activity), so the screen never blocks on a model list, and the choice falls back to the compiled catalog when no live list is available.
Each open of the model picker asks the Host's list again; a held list stays on screen until the answer replaces it, and a read already in flight is not doubled.
A replacement that drops the focused row cancels the picker; one that still lists it keeps the picker open on that row, and a zero-match filter stays open with its filter editable.
The footer's model choice waits for the answer before it opens.
A pair the Host reports as refused shows a quiet "refused earlier" note beside its row and stays selectable.
Every successful pick saves the default for future Sessions through the same writer as `rui defaults configure` and leaves existing Sessions alone; a failed save shows on the Model field and is not retried.
Leaving without a pick writes nothing, and the prospective binding comes from the launch selectors and saved defaults, with no per-start override.

Sign-in labels come from provider facts: "ChatGPT" for both `codex` and `chatgpt`, "API key" for `openai`.
Every model list scopes to one sign-in: app settings and a new chat list the sign-in new Sessions use (the one logged in last), and chat info lists the Session's own, fixed for its life.
Typing filters by account: `chatgpt` and `codex` both keep a ChatGPT sign-in's rows and `api` keeps an API key's; `openai` stays a word of model IDs.

When the listed connection is at a usage limit (a window of its latest reading at 100% and not reset), each row ends with a quiet `limit reached on <name>` and, when another connection serves that model and is not limited, `· try <other>`; picking still uses the listed connection.
When a Session's connection changes, the conversation shows one quiet `→ Switched to <name>`; other settings changes draw nothing.

The **Connections** row of app settings opens a reference of served connections from the Host's `host_info`, one block per connection.
A bar fills with the part used and says so; only a window at its limit reads `100% used`, so a nearly spent window never rounds up to look spent.
Usage is reported only for device-code sign-ins: a browser sign-in shows none because that route sends no usage headers, and an API key or plain endpoint bills per use, so its block says it has no usage limits to show.
**r** restarts this Store's Host so it reads the saved settings, by the same policy as `rui host restart --all`; a restart still queued when the terminal leaves is run and reported on departure.
The reference asks the overview's Host-read worker for a new reading when it opens and whenever the reading is five seconds old; a window is named by its length in minutes, never by slot.
**c** asks the Host to read the selected connection's model list through the same refresh the model picker uses, and a row under the name says what it found; a new check clears the old row.
**u** and **d** move the selected connection up or down one place in the saved settings document's `connections` list, which is the Host's serving order; a connection the saved document does not list cannot be moved.
The write runs on the overview's worker, and a second ask waits until the first is answered, since a retried move would move twice; a move still queued when the terminal leaves is written first.
The running Host keeps serving the old order until it restarts, so the list does not reorder on screen.

A start the Host refuses for want of the start's sign-in (`model_capability_unavailable`) names the missing sign-in and its login command.
A chat Message to an existing Session captures `require_model`, so the Host refuses one while the Session's provider is unserved, and the chat names that provider and `rui host settings`.
Scripts use `session start` with stdin.

`rui session resume [--store PATH] ID` re-enters that exact six-character Session ID without changing its settings, validating the existing Store before attaching to or starting its Host, and never creates an alternate Store.
Resume never guesses a Session: without its ID, run bare `rui` and press Enter on its row.
It opens the Session inside the overview, so Esc at its latest view shows every Session.

Prospective new-Session provider resolution prefers an explicit supported provider, then a saved preference, then a sole locally usable supported provider, and otherwise requests a choice.
Non-interactive fresh configuration needs no choice or client-local credential and falls back to `product_defaults.provider` (`codex`).
An unavailable saved provider stays selected for repair and never falls back.
Within the provider, an explicit valid model beats its saved pin, which beats the recommended model.
Codex owns the model identifier syntax (1-256 printable non-space ASCII bytes, including `=`); syntax is the only check, so an ID that Rui's [list](cli.md#supported-model-ids) lacks runs with default limits (the picker offers it from the provider's live list), and a bad ID fails at the provider's first request, whose remedy is the Model field in app settings.
Old pins stay readable and clearable, never substituted.

Built-in providers are ChatGPT by device code (`codex`), ChatGPT in a browser (`chatgpt`) and OpenAI (`openai`), sharing one catalog and the recommended model `gpt-6.1-sol`.
A person sees one ChatGPT sign-in with two ways to log in: `rui auth login chatgpt` opens the browser, `--device-code` uses a code, new Sessions use whichever was logged in last, and open Sessions keep theirs.
The two stay separate providers on the wire, in the Store and in preferences, so `--connection codex` still selects the device-code route and saved device-code settings carry over.
"codex" survives in three names that are not ours to rename: the device-code page `auth.openai.com/codex/device`, ChatGPT's own "device code authorization for Codex" setting, and `--connection codex`.

`rui defaults inspect` never refreshes, contacts a provider, creates a Host or Session, or imports another CLI's credentials.
Local usability is not proof of remote acceptance, and existing Sessions keep their exact saved binding despite changed preferences, recommendations or credentials.
Authentication stays an explicit shell operation separate from the conversation; denial or expiry leaves preferences unchanged.

After secure credential installation, `rui auth login PROVIDER` fills its own provider when no default exists, and replaces a saved default only when the provider table says it is the other sign-in to the same account (browser replaces saved `codex`, device code replaces saved `chatgpt`).
It keeps the saved model for a change within one account, and every other saved choice stays, even an unsupported one; login never sets a model pin.
Failure of this independent preference save is reported without claiming credential rollback.
Choosing a provider in the bare-entry chooser saves it as the default the same way.

`rui auth logout chatgpt` ends both ways in and settles one outcome for each: ended, already absent, or not ended.
A sign-in ended locally exits 0 even when ChatGPT did not confirm browser revocation.
A way in that could not be ended gets one stderr line and exit 1 without stopping the other from being ended; only a bad invocation is refused before either is touched.
A running Host then refuses new work on either route, and open chats show the expired sign-in band on their next request.
Logout leaves the saved default provider and model, which stay selected for repair until the next login; `rui auth logout` with any other provider, `codex` included, is invalid.

`rui auth login chatgpt --connection NAME [--device-code]` keeps another ChatGPT account under a connection name in its own record (`RUI_<NAME>_CREDENTIAL_FILE`, else `HOME/.config/rui/<name>.json`) and touches neither the built-in sign-ins nor the saved default.
`rui auth logout chatgpt --connection NAME` ends only that record.

Setup observes local credential readiness once before a save and supplies it to provider and model resolution under the preference lock.
Edits resolve against the original saved pair: a provider change to another account clears the old model without persisting a recommendation, while a change between the two ChatGPT sign-ins keeps it.
An opaque token is renewal due eight days after its last successful exchange, and a token with known expiry at that timestamp; configured and renewal-due credentials are locally usable, and a pending refresh stays refresh-required and unavailable.
Inspection performs no refresh or remote call.

`--clear-model` on `rui defaults configure` and `/setup` removes only the saved model, is mutually exclusive with `--model`, keeps the saved provider unless `--connection` replaces it, and never persists a recommendation.
Only explicit choices are saved; an absent model inherits the recommendation when a Session is configured.

During a bare-entry device exchange the CLI owns SIGINT through credential installation and the prospective preference outcome, then restores the previous handler.
Cancellation and the start of publication compete at one atomic gate: an interrupt that wins leaves credentials and preferences unchanged, and once publication wins, a later interrupt cannot claim cancellation or rollback.
Only publication, after winning that gate, takes the exclusive credential lock.
The device code and a post-install future-default failure (missing HOME or failed save) go to the verified terminal stdout, independent of redirected stderr.

Interactive input uses the single conversation-first frontend under [staged persistent input](#staged-persistent-input), which captures each exact Message before transmission.
Permission presents one exact Action above an Allow once / Deny choice that a fresh Enter confirms: Bash shows its description and complete decoded command, and MCP its frozen tool name, server, description and original JSON arguments.
Queued chat, typeahead and marked paste authorize nothing, and the durable decision retains that exact target for Host revalidation.
One-shot `action inspect` JSON escapes every non-ASCII code point so control and bidirectional characters cannot disguise a proposal on a terminal.

Chat info changes Session settings through typed configuration; `rui session configure` keeps the full shell interface and the immutable Workspace check, and instructions need a separate one-shot `session configure --instructions -`.
Schema input takes a file path rather than terminal stdin, and re-entry uses Host facts, not local saved-request guesses.
Terminal input and output are required, and redirection rejects.
Exit, interruption or a disconnected caller never cancels Host work.

**Bounded CLI editor:** The editor owns draft bytes, grapheme cursor and rendering; App owns keyboard and paste decoding, and draft resets, bank switches and a permission card never replace its input runtime.
Each chat keeps its own draft, caret, recall anchor and rejection across list switches, returning to the overview or following a Session link, in memory only; quitting forgets all drafts except in the compatible inline-Upgrade handoff.
The overview has no draft.
The caller supplies storage of up to 65,536 UTF-8 bytes per Message, and [staged persistent input](#staged-persistent-input) owns sealing, next-draft custody and Admission.

A paste over the limit is rejected whole with a notice, preserving draft and caret; typed text over the limit, or malformed or unsafe input, rejects the draft at its line end even if later shortened.
If cursor placement cannot be established safely the edit is declined and the caller is directed to one-shot `session send --session ID < FILE`.
Ctrl-D exits only when the draft has neither text nor an image.

The composer negotiates terminal clipboard paste events when supported: the paste gesture can add one PNG or JPEG attachment or insert text, and losing the originating draft or focus discards a pending result.
Ctrl-V (Alt-V outside macOS) reads a local clipboard image (under WSL, the Windows clipboard before any WSLg display) and never sends a Message or decides an Action.
An attachment appears as `[Image 1]`; a new valid image replaces it, and an image may be up to 16 MiB.
Enter sends optional text followed by the image under one submission ticket; chat switches and inline Upgrade retain unsent images, and recovery of a held submission preserves its multipart identity and key.

App owns incomplete-input handling: an incomplete CSI or SS3 sequence times out and ends the caller rather than becoming Message text, and bare ESC alone may expire without rejecting the draft.
The persistent UI restores the terminal on every exit path, including a Zig panic, and Rui does not attest restoration through its exit status.
Input custody keeps pre-choice typeahead or marked paste from authorizing an Action while preserving the next draft.
No Host input policy, completion or configurable keymap exists.

Recalling sent Messages: Ctrl-P on an empty draft brings back the newest Message the person sent, for editing; Ctrl-P goes further back, Ctrl-N forward, and past the newest the draft is empty again.
Only Messages without a Session sender come back, and no history file is kept: each step asks the Host for a one-row `admission` Activity page and reads that Message's content alone.
A Message the draft cannot hold as typed text, or with parts, is passed over with a notice, and text beginning with `/` comes back with a second one so Enter sends it again.
Once a paste starts, any pending recall loses permission to replace the draft.

Any Ctrl, Alt, Super, Hyper or Meta chord with no binding is ignored without a notice and leaves the draft unchanged.
ESC followed by a key (Option as Meta, or a chord tmux re-encodes that way) and Kitty Alt chords never insert the bare key, reject the draft or send it.
Alt-Enter adds a line and never sends, because Ghostty sends Shift-Enter as ESC CR.
A bare Esc that expires (80 ms) before Enter is Esc, then Enter, which sends.
Every binding needs its exact modifiers, so Ctrl-Shift-J does not send and Ctrl-Shift-R does not recover.
ESC before P, X, ], ^ or _ begins a terminal string, never text, and a pending ESC before Ctrl-C or Ctrl-D is discarded so those still interrupt or end input.
At an Action's choice any chord is refused, spends freshness and authorizes nothing.
An xterm modifyOtherKeys key (`CSI 27 ; modifier ; code ~`, which Ghostty's legacy table sends for modified Enter unasked) decodes as the Kitty key with the same modifiers, so bindings mean the same.
Ctrl-R recovers in its raw, Kitty and modifyOtherKeys forms, never from pasted text.

The provider chooser is a shell prompt before App opens, reading one line through the terminal's canonical input with no terminal modes, keyboard decoder or bracketed paste.
Any line other than one provider letter or `d` (Esc then Enter included) is an invalid choice that changes no preference, and EOF defers.
Hidden API-key input keeps its own unechoed reader and secret cleanup.

### Desktop notifications

Divyansh decided on 2026-11-10 that Rui tells the terminal about its Sessions only through Mitchell Hashimoto's program status protocol, OSC 7501 (https://www.superlogical.com/rex/docs/build/program-status): Rui writes no OSC 9, OSC 777 or bell, inside tmux or screen too, and the terminal chooses how and how often to tell the person.
Records go out whether or not the terminal answered vaxis's query; a terminal that does not take them ignores them.
Each Session has one record, `id=rui/REFERENCE`, which follows the Session's state whether or not the terminal has focus.
Reads apply in order, so a slower read never sets a record back.
An outcome from before Rui opened gets no record, and a Session a full listing no longer shows has its record cleared.
`Overview.sendStatuses` owns the state mapping and its tests.
Each step rereads the preference, so `/setup --notifications off` applies at once.
With notifications off Rui wants no record: while any may be on the terminal it writes one clear (`state=clear:id=rui`, which clears Rui's records and no other program's).
Leaving clears Rui's records whenever one may be on the terminal, though the spec lets `done` and `error` outlive the program, because a record of a Session no Rui watches would not change again.

### Staged persistent input

`rui session resume` and a Session opened from the overview use one conversation-first `SessionFrontend`, with no compatibility alias.
The overview owns the terminal and lends it to the frontend; drafts stay with `session_drafts`, so the overview has no composer.
Fresh Sessions use Bash and `bypass`; existing Sessions keep their saved bindings and permission modes.
New Session creates a fresh empty Session, and the first Message is sent only from its chat.
A bare wide launch reopens the newest unarchived Session with no first Message; a launch naming `--connection` or `--model` reopens only an empty Session with the provider and model it resolves, else creates one, and waits for sign-in when a binding is not yet resolved.
Two clients may reopen the same empty Session, so launches do not accumulate empty Sessions.

The conversation reports `detached`, `interrupted` or `returned`.
It returns `returned` only when nothing would be lost or dismissed: no draft, pending Action, sub-view, running command, or original not yet saved (`not_started` or `submitting`).
The overview then closes the frontend and redraws without restoring the terminal or printing a notice.
A rejected original is released as `/discard` would; an unconfirmed one goes into the overview's request ledger, whose newest entry the status bar names until the overview ends (`! Not confirmed · rui request recover KEY`).
If that ledger is full the frontend leaves as Ctrl-C would and prints the line itself.
Otherwise the caller restores the terminal, then the frontend joins its borrowers and writes guidance, then the notice prints.
`TerminalApp` installs the SIGINT, SIGTERM and SIGHUP handlers; the caller owns and lends the terminal.
Stopping the frontend never cancels Host work: a received Message, Decision or command keeps running, and an unconfirmed one keeps its saved record and its guidance names its recovery key.
No borrower is joined while the terminal is raw, except a returned conversation's reader, which waits at most for the transport's cancellation poll.

One invocation owns two 65,536-byte draft banks with independent grapheme cursors and one same-size command snapshot.
Each bank edits through libvaxis's `vxfw.TextArea` behind Rui's `DraftEditor` adapter; Composer keeps the rules, prompt and hidden-line label; `keypress.zig` is the one classification of a terminal key.
Submission seals the original bank while the other stays editable through capture and Admission.
A second Enter cannot create replacement intent while the original is unresolved; only a joined, validated Host acceptance releases it, and a definite rejection is kept until explicit `/discard`.
Malformed or oversized completed input clears only the active composition; incomplete input stays fatal after terminal cleanup.
Exit cancels both borrowers, the caller restores the terminal, then the frontend joins both and acknowledges output; joining alone is not final disposal.
Capture publication, Admission and worker lifetime stay independent facts.

A refresh that reopens the latest conversation while an accepted Message still holds its presentation loan asks the Host once about that Message's key on the Store that took it: taken by a Turn (which releases the loan even when its row lies outside the loaded page), still waiting, or cancelled before any Turn (which releases as stopped).
A waiting, absent or mismatched answer releases nothing and says so.
A selector naming a different Store is never asked, and sending stays held until that Store is reopened.
The Host is asked before the page, so a Turn taking the Message afterwards still finds its row.
The next draft is never touched.

The caller reserves one key before asynchronous canonical capture, for the sealed Message, selected Decision or displayed retry offer.
If reservation, the first worker launch, or initial cancellation before capture entry fails, the intent is definitely unsent, and after restoration the caller says it may be submitted again.
Capture entry makes publication uncertain until confirmed; a still-open handle never confirms it, and failed or cancelled recovery cannot make an uncertain original definitely unsent.
Ctrl-R and `/recover KEY` use the original Store, Session, key and request inputs (for a Message, its complete bytes).
Recovery opens and validates a published record first; only absent publication permits capturing the same reserved intent.
Uncertain transmission cannot release the draft or permit discard.
Each Client borrower has one join and, for streaming activity, one acknowledged 4-KiB delivery window; workers never write the terminal.
Without an original, Ctrl-R or a click on the displayed retry hint submits the retry offer from that frame; the draft stays editable, and a stale offer triggers a fresh Session read.
An idle or rejected gesture creates no request.
After restoration and joined Admission settlement, detachment reports any unresolved original with its exact recovery key, even when local cancellation succeeds.
A current unresolved original takes precedence over the last accepted intent; a later fatal observation or failed detach reports that intent as `rui request inspect KEY` (accepted Message or Session retry) or `rui request recover KEY` (saved Permission Decision admission).
Read errors grant no admission or absence certainty.
Optional stderr diagnostics are bounded and nonblocking, and reporting failure never replaces restoration or the original error.

Opening reads the newest backward Activity page of at most 16 rows and paints at once.
Pending input comes from that page's `aggregates.queued` (the count and the newest Message's first line), not from Current; a refused line fails the read like a refused page.

The conversation frontend is one full-screen libvaxis interface with a composer; there is no inline renderer or renderer selection.
Interactive entry requires a terminal and refuses `TERM=dumb` with guidance before changing any Host or Session state.
Narrow terminals wrap, never omitting an approval command or decision label.
Bash bypass mode keeps its safety warning.
Routine capture, reserved keys, proposal fields, resize notices and repeated attention prose stay out of the transcript; unconfirmed or rejected submissions keep actionable notices.
Opening chat info does not release the current reserved recovery key.
A background Action's published values and final input draw no conversation row, queued or excluded included, though their delivery to the model is unchanged.
A Message over 1,024 bytes, 4 non-blank lines or 12 lines from first to last non-blank line shows its first two non-blank lines and a dim `┄ N more lines` row; Ctrl-O or a click opens it whole.
The client fails an image Message read when a Text part misses its certified length or digest.

Tool activity's tail row is decided by `ActivityBlock` alone and never counts calls.
A click on it opens its batch group, and a click on any row of the open group closes it.
While the feed is away from its end, the `↓` chip (`↓ N new` once entries arrive) sits centred on the input box's top edge in ink, a control like the edge's others (`SUI-249`); no feed row is reserved for it, so showing or hiding it never changes feed height.
Its count names newly rendered Activity entries beyond the scan's starting cursor, not invisible positions or replayed provisional entries (Divyansh, 2026-12-02).
A Message a person or script sends shows at once as a faded bubble, last in the feed, until a model Attempt takes it; then its User row replaces the bubble in the same frame, so the Message turns full strength where it already was.
An accepted receipt alone draws no User band.
A locally held submission uses the bubble at once and keeps its recovery or rejection notice below it.
A Host queue not yet matched to the local key shows as a Host queue summary rather than guessing whether its newest line is the local Message.
A Message a stop excluded shows `! Stopped before it ran · send it again to run it` before `! Session stopped.`.
The Host reports how many wait and the newest on each page (`aggregates.queued`), keyed by admission ID and never by text.
Forward replay replaces the provisional suffix, so an applied Message appears once at its user row and an excluded one once at its stop.
A scroll fill attaches rows without the queue aggregate, so the window keeps one position, `through` (`queue_horizon.zig`): the newer of the held aggregate's cutoff and the newest attached applied person-Message or Stop row.
An aggregate taken before `through` is not adopted, and an attached row beyond it clears the faded bubble until a later aggregate arrives.
A stop finds excluded Messages by walking Admission-only pages backward from itself, with no previous read's state deciding placement.
A page asking for every kind carries `aggregates`; any other page carries `aggregates: null`, meaning not read, never an empty queue.

A client and Host on different wire versions refuse each other as incompatible.
Enforced by `tests/ci/test_wire_version.py`.
Upgrade and restart-all control observe a Host on another wire through its own executable's `host status --store DIR`, with no per-wire decoder; that observation never grants ordinary client readiness, and exact-instance shutdown runs the same executable's `host pause --instance` before the new build starts it.
Pinning a Session (wire 18) changes only the shared presentation order; Session list pagination stays creation-ordered.

The interface preserves the shell's previous screen; conversation output enters no native scrollback and does not remain after exit, so terminal search covers only the shell.
This is accepted for one library-owned renderer.
The conversation is one continuous Activity feed: `feed_window.Window` owns a contiguous run of keyed rows and page-edge facts, and `Feed` owns an anchor, either `end` or a (row key, logical line, wrapped row) position.
At `end` the last entry sits just above the input, even in a short conversation.
Scrolling moves the anchor and never switches documents; prepending, appending and resize preserve the anchored line.
There is no history mode, frozen transcript or seam listing.
Esc, Ctrl-G, clicking the `↓` chip and sending return to `end` or to a pending Action.
At the end, Esc or Ctrl-G returns to the overview when nothing would be lost or dismissed; a draft keeps the conversation open, and the status line says to clear it first.
Ctrl-X stops the Session, and with a command list drawn Esc first closes it.
Sending also invalidates a page requested before it.

Owner: `src/feed_reads.zig` (`nextRead` orders opening, due scans, pending permission, then fills).
A failed historical fill blocks only its captured edge until a user scroll toward it or a changed loading demand rearms it.
A press or drag selection holds fills, not live scans or permission.
A fill applies only while its starting edge still matches; a stale result never moves the window.
Opening reads backward with all kinds, paints bottom-aligned at once, then fills with filtered pages of 16 visible rows toward a three-screen margin above and below.
The margin is a loading target, not a promise at arbitrary terminal sizes.
The live scan owns its cycle progress and its work, call and queued facts, independently of the window's high edge.
A frozen paginated scan keeps its initial novelty watermark until exhaustion, so replayed rows never count as arrivals.
The window alone owns the first provisional replay boundary; exactly one forward-attach owner appends scan rows, when the window's high edge equals the scan's starting cursor.
Settled rows render identically in either direction and across page splits.

The window stays within the former 256-KiB text ceiling, with separate entry-count and per-row caps; it trims the side farther from the view and reloads on demand.
An oversized row retains a bounded head, not its tail; its complete saved source stays reachable through its exact Message target.
Summary text and targets share one retention decision: at most 16 pairs per reader row, the rest one final non-actionable aggregate.
A complete row is admitted with all its targets or rejected for trim-and-retry at its 512-target bound; a visible summary's target is never silently dropped.
Tool open state is the window's set of at most 64 row keys and survives trim and reload; at 64 another opening is refused, so no open row is forgotten.
Inspection, Action and Message pages remain separate bounded documents.

Ctrl-O opens the lowest collapsed Message the latest frame drew, as a Message page read from the Store and shown only if its length and digest match.
When a peer's name is drawn below that Message, Ctrl-O follows it instead, under a click's rules and refusals, so every link has a keyboard path.
The page shows up to 256 KiB, then says how many lines it did not show in full.
Esc, Ctrl-G or Ctrl-O returns to the same view and rows.
Ctrl-O targets and selection use `(row key, offset)`, never offsets counted from the end, so a row reloaded after eviction keeps its identity.
A page asked for before a send, Esc, Ctrl-G or a newer Ctrl-O never opens.
A Message page never shows or decides an Action.

Consecutive finished tool steps fold into one group row, `✓ N steps · Xm` (ASCII `+` closed, `v` open), including failed and stopped steps without a failure count.
A turn still working folds its finished steps the same way.
A click on the group row, or Ctrl-O on it, opens one row per step, each with its duration; a click on a step opens that step's output.
A step heading too wide for its row drops the duration and wraps under its text, and its rows are one target: the pointer on any of them lights them all, as it does for any wrapped heading.
The count and duration are derived at draw time, never stored.
Open groups change only through `Folds.update` (`src/tool_fold.zig`).
Copying across a closed group copies its hidden text.
A click on a tool heading, or Ctrl-O on the lowest openable heading in view, toggles its output directly below it; several rows may stay open.
A toggle rereads only that Activity row, checking length and digest, and shows a bounded prefix: at most 20 indented rows (long lines cut with `…`, then `… N more lines`), and at most 8,192 raw bytes and 8,192 bytes after terminal-control escaping (`src/tool_fold.zig`).
Output that still has no room is refused and changes nothing.
The fold shows the stored Tool Result literally, with no envelope or stdout/stderr parsing that changes, omits or styles a line.
Opening changes neither the Store, model-facing text nor the wire protocol.
Whether a row is open is one fact with one owner, the window's set; whether a step group is open is one fact with one owner, the window's group set, keyed by the group's first step.
Row text is a function of its Activity row and those facts.
The sets change only when a toggle's read lands: a failed, cancelled or superseded read leaves the row as it was.
Neither set nor any output is saved.
An open row is marked by its heading's selection background alone, and the footer names no close key, because Ctrl-O acts on the lowest openable row in view, which need not be the open one.
NO_COLOR removes colours and backgrounds, not the indent.
The feed, its activity strip and the composer share one column at most 84 wide, centred in the pane, so no band, bubble, highlight or hover passes its edges (`ConversationViewport.feedColumn`).

App enables mouse reporting; wheel events scroll the visible widget.
It does not enable alternate scroll mode 1007.
Every visible chooseable row or control has a click action matching its keyboard activation.
Hover never changes keyboard selection or focus; any key press hides every hover until the mouse is used again, so only the keyboard's row stays lit, and a selected row keeps the selection look.
Only drawn, clipped action regions take clicks, and their paste, consent, stale-content and availability guards still apply.
Headings, fixed status fields and unkeyed summary aggregates are inert.
New Session starts an existing task draft as Enter does; with a blank draft it selects the composer without creating a Session.
Rui's pinned libvaxis patch keeps wide clusters, window-wide words and words crossing a style change off the row edge.
One `vxfw.App` owns terminal input, modes, output and cell allocation for the Root and its screens; switching screens never restores or lends the terminal.
Resize keeps the first browsed line in view and preserves draft bytes and logical cursor; an Action restarts from its top.
Text uses existing width behavior unless a terminal reports Unicode mode 2027 already enabled; the renderer neither enables it nor requires Kitty graphics or a particular emulator.

There is no cell-count ceiling and no minimum window size: shrinking to one cell keeps the draft, caret, any held original and a waiting request, which stays answerable after growing.
Widgets clip or omit lower-priority rows.
32 MiB is a regression target measured by the `App memory` test, not a runtime allocation ceiling; crossing it never terminates the app.
Standalone zero-width clusters, clusters wider than eight cells and clusters longer than 64 bytes show as Unicode escapes in the display copy; canonical bytes and accepted composer offsets are unchanged.
Unrepresentable input edits are declined, and an unrepresentable marked paste rolls back to the preceding draft and caret.

**Chat info.** Alt-I (`\x1bi`) or a click on the chat footer's non-control area opens it; clicking while open changes nothing.
The command list and chat info open inside the input box's two edges through one placement owner: the top edge lifts above the panel, its content sits directly above the typing row, and the bottom edge stays below.
They take their natural height and leave the latest feed rows visible whenever space remains; when space runs short they take feed space, never the retained input or footer.
Chat info's footer sits on the box's bottom edge.
Settings is a dialog instead (Divyansh, 2026-11-22): Root draws it as Sign-in's card, centred and at most 72 columns wide (`src/Dialog.zig`), on the cleared screen; the retained chat and its draft stay unchanged but hidden.
Sign-in opened from Settings replaces it, one dialog at a time, and closing returns to Settings.
A printable key outside an editor owned by Settings closes Settings and inserts it at the retained draft caret; Escape closes only the topmost panel or choice.
The Model filter keeps its typing and paste.
An open Settings or chat info (including a nested choice) takes input precedence over an active approval without changing it; behind the Settings dialog the approval is kept but not shown, and takes no input.
An approval arriving while a panel is open does not steal focus; closing the panel restores it.
Account appears only while the Host serves another connection, and Context only while Current supplies a non-null estimate.
A missing estimate omits its row, since neither `unknown` nor an invented zero is a measurement; a real zero shows as zero.
Account lists the connections of the Host's model menu, the chat's own first and marked current; choosing another sends one Configure.
The panel never asks the Host whether the move is possible: a connection of another wire format is refused by the Host and the row shows `couldn't save`.
Folder and Context are read-only.
Folder truncates long paths from the left, keeping the true right edge.
Focus follows what is drawn (`src/chat_info_focus.zig`); Folder and Context take none, and moving focus never opens a choice.
`Copied` clears on the next key, a newer reply or the notice's expiry; a refused copy keeps `Copy last answer`.
Permissions edits only the built-in part of the allowed intent, keeping unrelated MCP names and valid loaded intent.
A no-op or cancelled choice changes neither set; an invalid or unreachable membership is refused with an explanation.
The allowed set is distinct from each Operation's frozen effective offer, and an edit never rewrites an admitted Operation.
Model edits this Session's model for subsequent requests through the typed Session configure request.
It sends no composer text and never changes the provider.
While a post-Configure Current read is pending, the footer shows `Updating…`; the composer can still send.
An unconfirmed Configure keeps its saved key and intended setting in the overview request ledger.
A later deliberate edit gets a new key, so earlier uncertain requests stay recoverable; the failed choice says `enter edit`, not `enter retry`, because it opens a new choice.
`/requests` lists only keys whose captured Store identity matches the selected Store: an accepted or rejected receipt releases its entry, and an absent or unavailable one stays unconfirmed.
Recovery uses `rui request recover KEY`; chat `/recover KEY` owns only its original Message.
Departure guidance warns that recovery can apply an old Configure after a newer edit.
`src/chat_info.zig` owns only the widget and its borrowed typed backend and never imports `SessionFrontend`; `SessionFrontend` supplies the facts and submits configure edits, Archive and Copy through their existing owners.
New reads refresh the panel without resetting a choice or reopening a closed panel.
A pending change shows on its own field until a definite answer; a refusal stays on that field rather than consuming the draft or pretending a save succeeded.
The panel shows no Session IDs, Store paths, recovery records, raw errors or process counters.
While an original submission is held unresolved or rejected, Alt-D (`\x1bd`) and the footer's clickable `alt+d details` open its separate repair and identity page.
That page has its own scratch, so it cannot overwrite in-flight feed rows or unshown command recovery output.
An environment-too-large notice has a clickable `details` that opens the page owning the refused capture.
Session-wide detach, stop, archive and original-recovery keys keep their conversation owner while a panel is open; navigation and editing never reach the hidden draft.
Scripts keep `rui session inspect` and `rui session configure` for the settings the panel omits, including compaction overrides.
`/status` and `/configure` stay absent from conversation parsing, the slash list and completion.

Complete Action inspection is staged in an independent unlinked file before choice readiness.
Approval needs every Action row drawn by a delivered frame since adoption or the last resize or width-mode change, so paging or wheel input between frames cannot pass an unseen row.
A request starts at its top.
When it overflows, its last row reports `… N more lines` with no key hint; Ctrl-O or a click on that row reveals the rest in the same panel from the staged document, opens no second page and never authorizes.
While approval is paused the input row is the draft: typing edits the retained draft, inspection commands stay available, and Enter says the Action needs a decision.
Returning to the Action requires fresh input.
Nothing typed while paused can authorize.
Marked paste never grants permission.
A preview over 256 KiB cannot authorize an Action in this UI; exact one-shot inspection and decision commands remain available, including in the restored main-screen detach or fatal-renderer notice.
Typed chat info configuration, `/setup` and `/result KEY` run on the reader worker once the current read finishes; editing continues, but a Message waits.
Their CLI owners write output to the inspection scratch file, which the UI shows as a notice or an inspection page.
No command reads terminal input.
One conversation command runs at a time.
`slash_commands.zig`'s `draftOf` alone classifies a draft: a command line (first word exactly a command's name, listed or not), one unfinished `/word`, or a Message (every other draft, `/review this change` and `//literal` included).
Enter, Esc, Ctrl-G, completion and the list all ask it.
The Host resolves skill references against the Session's complete saved catalog; a name absent from it stays literal agent text, not an unknown-command notice.
Deleted app command names (`/upgrade`, `/login`, `/wait`, `/inspect-action`, `/exit`) follow the ordinary unknown-command path in a chat.
There is no `/help` or `?` shortcut: a question mark is draft text.

`/new` and `/clear` are identical no-argument navigation: they retain the old chat and start a New Session, creating no Message and deleting no history.
`/model` opens the footer button's model choice; choosing it calls chat info's typed Configure edit and re-reads Current, with no model CLI path or second worker.
The slash list comes from the table the parser reads (`src/slash_commands.zig`).
`/requests` and `/result KEY` are listed; `/recover KEY` and `/discard` stay unlisted behind the failed-send line.
Suggestion reads, including absent, failed or truncated previews, never decide whether a line is a Message.
The Session catalog alone owns skill membership.
Command grammar, including unlisted names, takes precedence over same-named leading skills.
`skill_completion.enter` decides what Enter, Tab on a nonempty draft or a click does with the highlighted row: a row runs only where its word ends the draft, so the line run is the line shown; elsewhere it only fills the word in.
`/effort LEVEL` also saves LEVEL as the effort new Sessions start at, as `rui defaults configure --reasoning-effort` does.
`/rename NAME` takes the rest of the line as one value through the configuration argument decoder, and the next listing shows the new label at once.
`/requests` writes its page of every recovery handle.
Over an empty draft its rows are the commands they run: `/recover KEY` for this conversation's own original, only while a retry would go now and could only send a Message (plain Message, Admission unconfirmed, nothing in flight, no Action waiting); then each saved Message's `/result KEY`, newest first.
A row offers only what applies; a rejected original is released by `/discard` and has no row.
Rows that change under an unchanged draft form a new list, which no key acts on until a frame draws it.
Typed `/recover`, like Ctrl-R, retries nothing while an Action waits.
The list shows while the draft is one line starting with `/`: a row per matching command, or after a command's name a row per fixed choice (`/copy` `code` or `file`; `/effort` levels for the Session's model, the one in force marked `current`; `/setup` options and the words each option's shape names, every level offered).
Choices are fixed words, never free text.
A quote or backslash ends the list, because that text is the shell grammar's.
The panel floats above the input without moving it or reserving feed rows, at most a third of the screen tall including its border.
`slash_menu.Menu` alone owns the shown list, selection, visibility and drawn-row pick identity.
Tab and pointer picks reuse the drawn pick and refuse a changed draft revision or row source, including the model behind effort rows, until repaint.
Enter keeps its current-draft behavior.
One row is highlighted: the first, until Up or Down moves it.
An edit returns it to the first, and a list that narrows under it highlights its last row.
With input focus and a nonempty draft, non-pasted Tab takes the drawn, nonstale highlighted row through the same acceptance path as Enter.
Elsewhere (including an empty `/requests` draft) Tab keeps footer navigation, and an open modal or Action consent keeps its key owner.
Enter in a shown list, or Tab as above, takes the highlighted row.
A command with nothing more to say, or a fixed value, runs the line it completes; a command or option that needs a word gets only its word and a space.
So `/copy` from the list copies, and `/copy ` then Enter copies `code`, listed first.
Esc or Ctrl-G closes a list the latest frame showed; it also clears a draft that is a command line or one unfinished `/word`, never a Message.
Submitting a command consumes its draft whether unknown, successful or failed; a command refused by a hold keeps it (`src/command_input.zig` owns this ending rule).
Up and Down move the highlight while the list shows, otherwise they scroll.
The overview has no command list, command table or unknown-command notice: a printable `/` and the text after it are ignored there.
The footer shows the keys available now.
The full reference opens from **Settings › Keys**, the last row after Version, on either screen.
`ctrl+x` stops work in one press.
`keymap.list` owns the reference rows, and `keys_panel` derives its fields from them.
The reference scrolls without touching the retained draft, caret or input geometry.
`AppSettings` owns whether it is open.
Esc or Ctrl-G closes it back to Settings before any choice, Upgrade cancellation or settings-page close, and never leaves a conversation on that first press.

`/copy` sends the last answer as Markdown to the terminal clipboard through OSC 52.
`/copy code` sends its last complete fenced block without the final line ending, and `/copy file` is the fallback.
Each reads the newest assistant answer after the current read; neither the answer nor its base64 is ever whole in memory.
The reader stages the exact bytes, bound to length and digest, in the frontend's unlinked scratch file.
The UI writes `ESC ] 52 ; c ;`, the base64 in 3 KiB windows, and `ESC \` between frames, so no frame splits the sequence.
A write asked for while the terminal's open sequence is pending waits for it to end.
After a failure or interruption the next write, or restoration on leaving, sends CAN first, abandoning the sequence rather than setting part of it.
The clipboard limit is `TerminalText.clipboard_limit`, sized so its base64 fits the 100,000 bytes hterm's `osc52.sh` sends.
Over it nothing is written and the notice offers `/copy file`.
Rui cannot see whether the terminal took the bytes.
`/copy file` writes the answer as it arrives to an exclusively created mode 0600 temporary file, then renames it over `rui-ID-answer.md` in the working directory.
An earlier file or a link there is replaced; a link's target is never followed or changed.
A failed read removes the temporary file and leaves the name as it was.
Non-TTY conversation invocation is refused; one-shot and pipe commands keep their contracts.

If the approval choice, its instructions and the input cannot fit, the renderer fails before emitting a clipped prompt and restores terminal configuration.

A peer's Message shows as one line, `← Received message from NAME`, never with `›`.
A send this Session made through `message_agent` or `start_agent` is its tool row and the only record of it (`→ Messaged NAME`, `→ Started NAME`, `× Messaged NAME` when refused), with no separate peer row.
The Message's text never shows.
NAME is the peer's label as the Store holds it when the page is read.
It is looked up per row and never copied into the Message, so a rename shows on every row.
A peer without a label shows its complete canonical ID, never an abbreviation, and pages and selection keep that ID.
Received rows group with successful tool rows and other received rows with no blank line; a failed send keeps block separation.
The line is one row ending in `…`, never a collapsed Ctrl-O block.
NAME alone is underlined and links to the peer.
The retained text keeps the ID as a hidden `rui-session:` address that takes no cells and is never sent to the terminal as OSC 8.
A click leaves this Session under Esc's rule (`session_notice.follow`), not while an Action waits or a command runs; a refused click says why and changes nothing.
The overview opens the peer and remembers the Session left (`session_follow.Follow.return_to`, an ID, not a live widget), for one level: Esc in the peer reopens the origin, the next Esc reaches the overview, and following a second link replaces it.
A link to a Session that no longer exists returns to the origin with its draft and says so; any other failed open ends as a failed open does.

In a Session's feed, a left press followed by a move to another cell starts a drag.
On release Rui clears the highlight and copies the shown text once through OSC 52.
The copy joins wrapped rows and excludes display indents, margin times and link addresses.
Above `TerminalText.clipboard_limit` Rui skips the copy and shows the `/copy file` notice.
A drag held at the top or bottom row moves the same Feed anchor through text it already holds; incoming rows do not move the selection.
No fill is read under a press or drag at either edge; it waits for release.
Live scans continue.
A copy or quote selection stays held across `mouse_leave`.
Root routes its drag and release across the active Session pane, including the split divider when Root is the only hit target.
The release coordinate supplies the final endpoint without a final motion event, and copying begins only on release.
A focus or presentation change that removes the feed, a size change, or an endpoint no longer retained cancels the selection, and Root consumes that gesture's release.
Alt-left-drag in a terminal that forwards Alt mouse reports selects the same way and inserts a Markdown blockquote at the draft caret on release (Option-left-drag on macOS Ghostty).
Rui changes no terminal preferences or mouse-modifier modes; terminals that intercept the chord cannot offer it, and ordinary drag still copies.
The press latches copy or quote intent, so Alt pressed or released mid-drag never switches it.
A quote never copies to the clipboard, opens a row, submits, creates a reply record or replaces the draft.
It quotes the same selected text ordinary drag copies, including user messages, with Markdown quote prefixes.
Release is one prevalidated multiline insertion against the pressed draft's owner, revision, bank and caret.
A changed resident feed or layout, Escape, a modal, a changed draft or caret, rejected or incomplete input, active paste or insufficient capacity cancels it without changing the draft.
A captured release outside the feed uses the same transcript endpoint as plain copy.
No undo history or quote-selection mode is introduced.

Tool markers report observed facts only (`src/marks.zig`): an unresolved call is not proof that execution started, and a failure or uncertainty carries an explanation.
Denied and rejected calls use neutral presentation with explicit outcome wording, distinct from execution failure; an intentional denial is never a failed Bash execution or a reason to inspect nonexistent output.
Glyphs and spacing stay readable without colour.
Each call gets one permanent contextual outcome and no permanent start line.
Full-group Tool Result publication and original call order are unchanged, so a settled sibling can stay visible while another is unresolved.
Reopening reconstructs presentation from saved facts; call identity, never matching description text, correlates updates.
Folded headings show only the saved description and canonical outcome, with no snippets, warnings or hints even after failure.
Exit codes and capture and cleanup warnings stay in the opened row and the raw Conversation export.
A wrapped row hangs under its text and draws the `┆` bar only when its producer tagged the leading glyph as the row's leader.
The viewport never infers a leader from the text, so prose that begins with a glyph and a space wraps flush.

A read in progress never suppresses draft and status redraw.
Each read borrows only its own job, with inputs frozen at launch and a result the UI applies after join; no worker reads or writes frontend state.
A live read renders its page into scratch and, after a successful join, the UI appends it whole and applies its footer, Current and cursor in one step, so no frame shows part of a page.
The opening is such a read, so a failed opening draws none of its content.
Each page carries the Session's [Session work](inspection.md#work-state-and-wait-conditions) from the same Store read as its items, so a page and its work always agree and no read repeats to pair them.
Session listing rows derive the same value.
Current is read for chat info and the Session line on opening, and again, in the same read as the page that caused it, whenever a page's revision or end position differs from the one the line was read with.
Every input of the context estimate takes a Session position and every settings change a revision, so the line follows each without reading Current when nothing changed.
A page delivered after a later change, such as another client's decision, still applies whole, and the next page supersedes it.
Decisions bind to the exact Action shown, so a stale prompt can only produce a rejected decision (`action_not_pending`), never one retargeted to another Action.
The status bar never says `Sent`: an accepted Message's own row, or its faded bubble, is its feedback.
The Store assigns admission IDs in Session position order, so a page that ends before a Message, or one read before its acceptance, does not clear it; a page delivered before its acceptance joined does.

### Chat input and User message bands

Box geometry, dialog boxes and bubble sizing are enforced by the src/Composer.zig, src/InputArea.zig, src/Dialog.zig and src/ConversationViewport.zig tests.

Submitted User messages are tinted bubbles on the feed's right edge, with no prompt mark.
The theme owner supplies readable band and text roles for night and day; renderers never choose RGB values.

A User-message timestamp shows only when its minute differs from the previous shown one; a tool row does not reset that comparison.

A click on a sent message or an answer reveals its time and a copy mark `⧉` (`copy` in ASCII) in the blank row below it.
A sent message shows the concealed `HH:MM` its text carries; an answer shows its Activity acceptance time, or only the mark when it has none.
Nothing is drawn while no blank row below the message is on screen.
The feed ends with a blank row after its last message or answer, so the latest one always has a row to reveal in.
A click on `⧉`, or two plain primary clicks on the same complete message within 300 ms, copies its text as the feed holds it; the mark reads `✓` (`copied`) for 1.5 seconds once the clipboard command is queued.
A collapsed message shows its time without the mark, because the feed does not hold its whole text.
A click on the revealed message or elsewhere in the feed hides the reveal; a click on another message moves it.

Only a conversation has input: its draft grows to ten rows or a third of the screen, whichever is fewer, then scrolls inside the box.
A conversation drops its Session line when fewer than three rows remain under its status, and below three rows the box drops its lines.
The overview never shows input.

The chat's name sits right-aligned on the box's top rule.
The terminal title is `NAME · rui` while a chat is open and `rui` otherwise (`session_chrome.title`), each followed by ` · N needs you` when N Sessions need the person.
The footer sits on the bottom rule, opening `╰─ ` and closing ` ─╯`: model, effort and the archive badge on its left; on its right, the stop chip, else the context left or the folder, with `& N` for running background Actions before them, never animated.
Attached child Sessions are not counted in `& N`, because the sidebar already lists them (Divyansh, 2026-12-02).
The name is the Label, else the first line of the first Message, else the reference.
Permission settings belong in chat info, not this line.
An empty chat takes the created Session's values, model and effort stay buttons, and no overview owns a copy of those facts.

`▪ stop` (`# stop` in ASCII) shows on the bottom rule's right only while Ctrl-X would ask to stop the work the conversation shows, not while a stop of that work is open (Divyansh, 2026-10-31, front-end plan PR 5).

Context shows from half used, inclusive, as `N% context left`: the distance from Current's `context_estimate` to the compaction trigger, rounded up, so `0%` means the next model call compacts.
Chat info and the footer both ask `session_line.Context.of`.

An observed empty chat shows a centred `rui` and a quiet `cotton · light enough to carry far` in the feed, until the first Message is pending or observed.
Until Devanagari rendering is checked in Ghostty, iTerm and Terminal.app the title is Latin; ASCII terminals use a hyphen in the quiet line.

A chat notice replaces the right side of the bottom-rule footer, never the model or effort on its left.
Priority: an unresolved Permission Decision, then the newest local notice, then the overview's state.
Opening and Permission Decision progress use the footer notice area.
A transient notice clears after five seconds or the next key; an unresolved send stays.
Conversation text starts at the top of the screen, with tool rows and the live line after its last line (Divyansh, 2026-10-31, front-end plan PR 3).

Enter immediately clears the input and shows the submitted Message in an ordinary User band; submission never displays `Sending…` or allocates a status row.
The original text stays visible through acceptance until the canonical feed contains that admission, then hands off without a duplicate.
An unconfirmed or failed submission keeps the same Message with a quiet attached recovery note, retaining its original text independently of any new draft.
A refused environment names the reason on that Message and offers `details` rather than an ineffective retry.
Enter that sends nothing keeps the draft and says one reason; `session_keys.Facts.Send.refusal` owns the order and decides it for both key and notice, and a Host refusal also reads the Host again.

Presentation colours come from the shared Khadi theme roles, and CLI reads keep matching ANSI foreground codes.
Nonempty `NO_COLOR` disables them.
Content cannot select a style; escaping, exact permission text and terminal cleanup guarantees are unchanged.

Markdown rendering rules are enforced by the src/AnswerRenderer.zig tests; the length bounds are constants in src/MarkdownInline.zig and src/MarkdownBlock.zig.

The viewport keeps each address with the text it links, so the two move together through escaping, older pages and eviction.
A frame links at most 128 KiB of address bytes, since the terminal grid copies each address into every cell of a link; past that, text stays underlined but opens nothing.

The Session transcript keeps the provider's text and annotations exactly; `/copy`, the CLI's JSON reads and replay use that text.
The transcript is authoritative and the UI a projection of it (Divyansh, 2026-11-25).
Citation markers are left out of rendered answers (enforced by the src/AnswerRenderer.zig tests).

Normal tool presentation shows only the canonical outcome heading, yet the full Tool Result stream still drains and authenticates first, and label-only observation uses admission-certified metadata under the public Session activity contract.
Opening tool output reads only that row again, without moving the feed anchor or live scan cursor; older headings stay reachable by scrolling.

Stream framing, expected length, domain digest and physical EOF must validate before the final content window is delivered.
A late content, integrity or rendering failure after visible output is fatal after terminal restoration, with no retry or rollback.

Feed reads use the public Activity and content reads, independent of Admission, with no history cache or new Host route.
Ordinary preparation failure exposes no row content and keeps the draft for an explicit retry.
Generated commands use printable hex Store selectors and bare six-character Session IDs without terminal or shell interpretation.

The runner derives from the name and owner in the Operation's frozen offer, never from argument shape or the latest catalog.
The terminal and TypeScript feed show the line the Store derives (`tool_line.of`), never re-parsing arguments; the client does not interpret the server's schema.
Label extraction is enforced by src/mcp/arguments.zig.

Every later line of a command, stdin or MCP arguments starts with the content mark `│`, and every row that such a line (or the `?` or `$` line) wraps onto starts with `┆`.
Content can never pass for a `$`, `Time limit`, `stdin:`, `Tool` or `Server` line, and a wrapped row never reads as a new line.

A permission request replaces the draft with a focused card.
The draft stays hidden, with its bytes and caret intact, until the request is answered or withdrawn, and typing at the card neither changes nor sends it.
Allow once acts even when some rows are off screen: there is no approval veto for content outside the bounded viewport.
The description is the model's label, never a substitute for the command or arguments.

Allow once is highlighted for each new request; Left and Right select, Enter decides.
Other keys are ignored, with no letter shortcuts or denial reason; Esc, Ctrl-C and Ctrl-X keep their normal navigation, exit and stop meanings.
Marked paste never decides, and malformed authorization keys are refused, never read as Enter.
Trusting the person using the tool, without requiring proof they read the command, follows Divyansh's 2026-11-09 decision.

`ActionConsent` owns the current request, the request the card last drew and the highlighted choice.
Adopting a successor clears the drawn request, so a key or click cannot decide a request the card has not drawn; a decision consumes the drawn target before Admission starts.
Drawing is not a flush receipt: there is no one-frame delay, reading gate or per-key offer spending.

Ctrl-R recovers the captured decision's exact bytes after uncertain delivery, without creating a second effect or retargeting.
Plain Deny sends only that decision, with no Message or deferred denial on exit.
The Host revalidates the exact Action at admission even if an external decision resolved it while displayed.
Once Current no longer names the Action (another client decided, or its Turn ended), the choice leaves without a key and the outcome follows.
A definite stale-target rejection remains the original until explicit `/discard`; a distinct later Action gets its own fresh presentation.
The next draft and cursor survive choice and recovery.

`rui action inspect` is the exact one-shot diagnostic: it sends no decision and reserves no Action, and shows Workspace, complete arguments and exact-target one-shot allow/deny commands.
Shared shell-selector emission preserves exact bytes while keeping controls and bidi bytes out of displayed commands.

Ctrl-C leaves and loses the unsent in-memory draft; Ctrl-D also leaves where the input accepts it.

A pending command or inspection waits for the current observation.
A read with no output yet is cancelled and repeated; once the UI owns a nonempty window, that read completes first, so output is never replayed.
Only a successful joined observation advances Current and the activity cursor.
A feed fill is eligible only after a joined opening establishes its edge; a null cursor before that join is not evidence of exhaustion.

Cleanup reports a consumed substantive failure ahead of an external interruption.
Ordinary feed or tool-output preparation failure is recoverable while active but reportable on exit; rendering failure is fatal.
Started synchronous filesystem work cannot be preempted, so cleanup may await its return after restoration.
Cancellation affects local exchanges only and never stops Host work; the separate provider reader keeps its own drain/flush contract.

Exit, Ctrl-C and external INT, TERM or HUP leave through `App.deinit`: signal handlers only set a flag, and the Root's next tick requests `ctx.quit`, never writing from signal context.
App opens `/dev/tty`, requires a controlling terminal and never falls back to stdin or stdout.
Darwin's kernel-maintained `PENDIN` and `FLUSHO` are not saved configuration.
Restoration follows App's behaviour with no Rui-specific deadline or confirmation protocol: vaxis logs a failed termios restore, and neither exit code zero nor a saved request proves it succeeded.

The optional detached notice includes an executable resume command with exact Store and Session selectors, which changed defaults cannot retarget; its write is best effort and nonblocking.

SIGKILL, a fatal native crash or emulator loss cannot restore orderly; if the shell is left raw, run `stty sane; printf '\033[?2026l\033[0m\033[?2004l\033[?25h\033[?1049l'` or the terminal's reset command.
Host work and captured-request recovery are independent of terminal state; unsent drafts are invocation-local and lost on exit or crash.

Sidebar Settings hover targets are enforced by the src/OverviewLines.zig tests.

Test Devanagari in Ghostty, iTerm and Terminal.app before showing the empty chat welcome; synthetic cells do not establish physical shaping.
