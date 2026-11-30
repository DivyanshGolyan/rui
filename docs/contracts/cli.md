# CLI operations and configuration

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Public operations

The adapter exposes Session configuration and messages, keyed result reads, observations, history, wait, permission, exact Model Interruption and stops.
Driving is internal, not a public `advance`.
Commands are shallow and resource-first with one canonical spelling per operation; `--help` and `src/cli_args.zig` own the list.
Renaming adds no runtime entity or authority, deeper hierarchy or compatibility alias.

#### CLI modes and commands

The live human conversation mode handles input, approvals and resume while attached.
The non-interactive mode serves agents and scripts: mutations return admission receipts, reads observe once and content reads explicitly stream saved bytes.
There is no compatibility waiting mode.
`request wait` is a client-side observation loop for one fixed request, not a Host waiting route: it never starts, resumes or retargets work and holds no capture record between reads.
Between reads it holds at most one background live line watching the request's Session, and re-reads only when that Session changes; when the Host refuses the line (the pool's interactive reserve) or has none, it re-reads on a 250 ms to 2 s schedule instead ([inspection](inspection.md)).
A Host that has stopped ends the wait as a failed read, since `request wait` never starts one.
Sessions should use Message delivery and end their turn rather than hold a Bash execution slot waiting.

`request` means a submitted caller command, not a provider model request.
Recovery retransmits the original captured intent with its original identity and may admit it if it never committed.
A keyed result read streams only the originally bound terminal public answer, never private provider items.
Request listing enumerates local captures, not Store-wide work history.

#### Configuration and input

Fresh `session configure` without a Session selector or preset captures creation intent and the selected Workspace, connection and model before transmission.
The Host resolves omitted settings and the Store allocates the ID at commit.
Fully explicit settings bypass unused preferences.
`session configure --preset NAME` captures the named Host Settings preset plus only explicit overrides, without filling fresh defaults; the shared resolver applies the preset first, then the Host fills the rest.
Presets are not accepted on `session start` or on an addressed update.
On preset creation `default` sends null for policy overrides: null output reservation clears it, null effort and compactAt request Host defaults.

The CLI checks every supplied model's syntax before capture, input reads or Session mutation.
A valid-syntax ID Rui does not list is admitted with one notice line and runs with [default limits](model-io.md#choosing-and-validating-compacted-context); a refusal lists the [IDs Rui lists](#supported-model-ids).

`--parent ID` on `session configure` (no selector) and `session start` captures the create-only parent relation and sends the creation spec through the native inherit-and-narrow owner.
Connection, Workspace and saved Bash environment come from the parent; tools and Permission Mode may only narrow.
Explicit connection or Workspace overrides stay present for canonical refusal even when equal.
The CLI adds neither its default connection nor its current directory to an attached spec.
An omitted compaction trigger uses the inherited provider, not the saved one; the saved provider alone could give a different threshold.
An attached spec with explicit model, effort, Permission Mode and concrete compactAt bypasses binding preferences, so an absent HOME or stale saved provider cannot mask its canonical parent refusal.
Missing or archived parents, and a parent on an addressed update, reach the saved native refusals.

Addressed configuration preserves the exact canonical ID and sparse update inputs.
It does not probe existence, inherit the configuring agent's settings or apply creation defaults to an existing peer.
`session send` requires an already configured Session; a later send failure does not undo accepted configuration.

`session start` is one Message mutation with fresh-Session configuration and an empty requested Session ID, not a configure/send wrapper.
One Store transaction validates the configuration, allocates the ID through the configure allocator and admits the first Message; any canonical failure rolls all of it back and rejection creates no Session.
Replay returns the original ID, admission and result even after cancellation or restart; changed settings or Message bytes conflict with the original key.
Its stdout is the `session send` receipt, plus a `configuration` object (after `context`) only on an accepted start.
For an attached start `connection` is null and `parent` is the captured parent, so the receipt never guesses the inherited binding.
`effort_source` compares the captured saved preference with the Host's answer and does not infer support from a client catalog.
The receipt comes from the saved creation answer for the immutable first revision, including on replay, and retrieving it is bounded independently of Session history.

Message operands compose in the supplied order with exact bytes; `--text-file -` selects stdin once.
With no operands the legacy stdin-only capture stays byte-identical.
Instructions come only from stdin through `session configure --instructions -`; a start cannot read separate instructions, and explicit instruction changes need a separate configure.
Unknown options, duplicate singleton options even when equal, conflicting selectors and two stdin consumers are refused before capture or transmission.
An option value spelling `--help` remains data.
Domain validation and saved rejection stay with the existing owners.

CLI failures cross one catalog boundary and render a stable code with accepted inputs and a concrete repair when their cause is mapped.
Unmapped legacy failures stay on an explicit shrink-only pending inventory and render `internal_unexpected`, exit 1.
An unreachable Host means "no Host serves this Store" (`host_not_serving`, exit 6) only when the Store lock is free.
A missing or refused control socket while the lock is held is `host_stopping` (exit 5).
A Host speaking another protocol is `host_incompatible` (exit 6).
Other transport failures, or a failed lock probe, establish neither and keep their original classification; missing input or endpoint paths never imply that no Host serves the Store.
Failure after upload begins leaves admission unconfirmed; inspection or recovery must retain the original identity.

#### Help and prerequisites

Help at every scope succeeds with zero exit without a Host, credentials, preferences, TTY or state changes.
Ordinary non-interactive calls never implicitly start a Host, sign in or enter setup.
The receiving Host owns provider authentication and refresh; client-local credential readiness is not an admission prerequisite.
Command/option definitions own syntax and scoped help; public types and goldens own semantic fields.
There is no second catalog, generic JSON-command input mode, schema generator or registry.

Exit status derives from admission certainty and the catalog remedy, not the rejection code alone:

| Exit | Caller action |
| --- | --- |
| 0 | Done. |
| 1 | Cause not classified; treat the outcome as unknown unless stderr says otherwise. |
| 2 | Invalid fresh invocation; nothing was sent. Fix the invocation. |
| 3 | Rui answered with a saved refusal. Correct the request; a resend needs a new key. |
| 4 | Admission unconfirmed. Run `rui request recover HANDLE` (or the printed explicit-record recovery); never resubmit with a new key. |
| 5 | Retry the same request unchanged later (Host busy, Host stopping or result not ready). |
| 6 | Repair the environment, then retry unchanged (known stopped/unreachable Host, sign-in required or locked Store). |

An error enters 2-6 only once its cause is mapped.
Uncertainty outranks remedy: a busy-looking mutation response without confirmed admission stays exit 4, not 5.
Multiple outcomes, including `session stop --all`, aggregate in cautious order **4 > 1 > 6 > 5 > 3 > 2 > 0**, never numeric maximum or first failure.
A nonzero exit may follow acceptance; it does not authorize a new identity.
HTTP statuses, wire spellings and stdout JSON are independent of this exit policy.

Saved rejections render one catalog line on stderr saying the rejection was saved, replays as saved and needs a new key to resend.
Replay advice uses the saved code, never current argv, current Session settings or a live accepted subset.
Today's ambiguous saved codes stay honest about every possible cause; splitting them and saving witnesses belongs to a later wire/Store change.
The static saved-code facts are replay-affecting and must not be silently reinterpreted in a compatible Store.

#### Session listing

The protected `POST /v1/list-sessions` read enumerates the Store's accepted, configured Sessions, including those with no Messages and none in local request captures.
The wire shape is owned by the public types and `openapi.json`; the client streams one complete JSON page to caller-owned output, not through client SQLite.
Pages hold at most eight Sessions, so worst-case escaped output is bounded without truncating any identity or fact; the worst-case row size is derived at compile time and must fit 32 KiB.
`creator` is creation provenance (set once, never changed, including for detached children) and is read from [Session provenance](sessions.md#session-provenance), independent of the lifecycle `parent`.
`work` is the same value activity pages, Current and Message observations carry ([Session work](inspection.md#work-state-and-wait-conditions)).

`state_change_at` is the latest durable semantic work transition of a Session: queued input, Turn execution, a completed approval episode, settled, stopped or owed work.
A partial approval decision or automatic tool completion does not advance it.
`subtree_state_change_at` is the maximum over the Session and its eligible creator descendants.
The workspace and archive filters apply at each creator link: an excluded Session cuts it, a pin does not.
Page boundaries do not limit the descendants included in a row.
The MySQL connection sets its recursive-query limit to one more than the number of valid Session IDs, including after reconnect.
These facts join the existing row-settings read, adding no list-page round, stored copy, Host cache or write.
Nothing is cached or persisted as a Session phase, and there is no mutable last-activity order or second Session registry.

`since` lets a client refresh a cached listing.
`not_modified` is answered before any Store entry, lock or scratch and never while the Store is fenced.
`changed` returns Sessions whose rows may have changed (plus eligible creator ancestors) read fresh; a continuation the hint no longer covers restarts as `full`.
`full` is the ordinary creation-order traversal, used when `since` is absent, too old or from another Host opening.
A reply may include unchanged Sessions; it never omits one that changed.
Changed pages include out-of-filter archive updates so a cached view can drop rows that no longer match; a filter change discards old rows, token and continuation before a fresh full traversal.
The `active` filter includes `archiving` so unfinished work stays visible.
The first read fixes a `created_seq` high-water mark under the Store lock: later configurations may update existing summaries, but newly created Sessions do not enter the traversal.
Sessions are never deleted, so `created_seq` keeps creation order.
Selective archive filters may scan hidden candidates before finding eligible rows; the worst case scans the scope, but retained IDs and returned rows stay bounded by the page.

The change hint is the one in-memory exception: a fixed ring of recent (Session, commit counter, Workspace key) entries owned by `src/change_ring.zig`.
Like the [history memo](model-io.md#history-memo) it is derived, never durable and never read by recovery.
It may report spurious changes, restarts with the Host and grants nothing; overflow or restart degrades to `full`.
A Workspace's key is the `created_seq` of its first Session, which never changes.
A writer reads it inside its own transaction, so a failed read fences the Store like any canonical read; nothing is read after the commit.
An entry point that touches too many Sessions, or rolls back after changing rows, forgets everything before it.
Test builds record every Session an entry point changed and panic when it did not record one.

Each page is fully captured into charged, unlinked scratch under the Store lock, then delivered with no SQLite cursor or transaction held over a slow client.
Concurrent captures follow the live-exchange resource contract.
`rui session list` filters by canonical cwd unless `--all`, collects pages in scratch and prints one complete JSON value only after the last page; a failed page prints nothing and exits nonzero, and a changed traversal that restarts as `full` drops collected rows so each Session appears once.
This read never starts a Host, imports local records or selects a Session for resume.

The client validates a whole page before any human or semantic JSON output uses it, never emitting raw Host spelling or unknown metadata; a failure is nonzero and cannot establish absence, rejection or noncommit.
Unknown extensions are syntax-validated and discarded.
`SessionTraversal` in `src/protocol_reply.zig` owns one traversal's cursor, ceiling and `since`.
Non-null `next` requires a ninth matching row beyond the eighth; a full final page with `next:null` is valid.
The typed decoder consumes exactly `[0, report.bytes)` of the offset-zero body and ignores backing-file bytes beyond it.
Transport writes start at the destination's current offset without rewind or truncation; the CLI uses fresh scratch.
Exhausting the fixed scratch fails explicitly, without truncation.
There is no resident population cache, new transport exchange or successful partial page; Current/attention and Full remain separate report families.

#### Store selection and defaults

Every destination-bearing command selects its Store by explicit `--store`, then the private saved default, then `$HOME/.local/share/rui/store`.
Explicit selection does not read preferences, so scripts can pin destinations with `--store`.
A missing or invalid saved Store fails rather than selecting another; captured requests keep their recorded Store across preference edits.
`host serve` may create a missing selected explicit or HOME Store.
A saved Store is the global default, so `defaults configure --store` names it on stderr.
Human `rui session resume` enters an already configured Session and retains its address within the interactive process.

`/setup` in a conversation saves the same future-default capability; after a change it prints one line (`Saved defaults for future Sessions. Active Session unchanged.`) and the full Store, connection and sign-in report only when the next Session cannot start as saved.
The overview's `/setup` keeps the full report and is chat-local, with no held per-start override.
`/effort LEVEL` saves LEVEL as the next-Session default once the Session accepts it, because the effort a person picks is the one they want next time; chat info's Effort field changes only its Session.
`--notifications on|off` saves whether an open overview or conversation sends [desktop notifications](session-ui.md#desktop-notifications); on by default.
These edits never change an existing Session's binding or permission mode.

Saved effort and Permission Mode apply to every fresh Session independently of explicit provider and model selectors; the client captures them as creation preferences.
The Host uses a supported saved effort when none is given, otherwise the model default; a saved permission applies when valid and within parent authority, otherwise the Host default, still subject to parent authority.
Explicit effort or permission wins (including an effort reset to default) and is validated rather than falling back.
Addressed updates do not send creation preferences, and admission refuses an update carrying them.
`session configure` creating a Session and each overview start read the saved value at that moment, so a choice made since an overview opened applies.
When saved defaults change, the overview resolves its prospective connection and model through `new_session_selection`; fully explicit launch bindings do not follow unused saved defaults.

An explicitly edited Store is validated and canonicalized before publication, allowing replacement of a deleted saved Store.
An unchanged saved Store keeps syntax validation, but availability is checked only when selected for work, and independent connection/model edits do not require an unused Store to exist.
Inspection reports unavailable prospective destinations without selecting an alternate and writes nothing, except the one-time migration below.
Interactive output escapes dynamic fields without changing stored bytes; `/setup` accepts double-quoted values and rejects invalid quoting before mutation.

The versioned private file under `$HOME/.config/rui/preferences` holds only the Store, connection, model, notification choice, new-Session effort and permission mode, never credentials, Session lists or work status.
Rui reads and saves only the current version, 4; `src/preference_document.zig` owns the format.
Releases before 0.94 wrote versions 1-4 with `provider=` where the current document has `connection=`, and 0.94.0 also read versions 1-3 with `connection=`.
The first read of any of these migrates it under the private lock, then uses it.
A file that fails migration or the saved-value checks stays unchanged and is refused as `preferences_invalid`.
Only `codex` is selectable as a connection in this slice.
The file is bounded (1,024 bytes), validated for private ownership on read and updated under a private lock.
Publication writes and syncs a same-directory temporary file before atomic rename and directory sync, including HOME and `.config` entries on first creation.
A failed pre-rename save retains the previous value; a post-rename sync failure reports uncertainty.

### Caller capture and recovery

Non-interactive mutations are prompt-free and independent of TTY, with destinations captured exactly and explicit Action targets where required.
A direct-core mutation generates a fresh core key and durably captures its complete inputs in one private, enumerable caller record before transmission.
Pre-send recovery notices use stderr; a failed announcement prevents original transmission but leaves the capture recoverable.
Recovery does not reread changed input files or preferences, reapply request settings or retarget an established result; a recovered Message carries the recovering process's environment, since the record never holds one.
Records are recovery custody, not a Session directory, job database, dispatch queue or work-status authority.

Each record has a private bounded `.routing` companion (the canonical Host-directory selector, or the runtime hint for legacy opaque MySQL selection) kept apart from the immutable wire request bytes.
The capture owner publishes routing durably before the request marker, under the same lock.
Orphan routing is neither enumerable work nor admission authority, and a record without its companion is refused.
Recover, inspect, wait and read-result resolve routing through the placement owner and compare the discovered Store identity with the captured one before dispatch.
They may follow edited saved placement only while that identity matches; invalid, insecure or unknown-format companions refuse rather than fall back.
Read-only observation reads the bounded capture identity, not a replay body, and closes its reader before waiting.

If the caller exits before delivering its generated handle, enumeration still finds the capture, but cannot reliably correlate one concurrent invocation when every notice and receipt was lost; callers needing pre-known identity use the explicit key/record capability.
A missing or unreadable capture never proves noncommit.
No automatic retry or fresh-key replacement follows from a failed process exit.

### Client transport and observations

Typed `Requests` borrows `std.Io` and an optional caller-pinned `Cancellation`.
Stop ends only the local exchange with `Cancelled`; it never revokes Host-committed work, deletes captured intent or turns known acceptance into rejection.
An already completely framed and delivered response stays complete without a retrospective stop check.
Cancellation-aware waits poll in quanta of at most 100 ms; that is not an end-to-end return bound.

Every exchange without an absolute deadline, in the Zig and TypeScript clients alike, shares one 60-second inactivity rule, which after mutation upload also bounds the silent first-byte phase.
Timeout leaves an unconfirmed outcome with the original recovery identity and does not cancel admitted work.
Only positive byte progress renews inactivity; progressing transfers have no minimum rate or total deadline.
Source-file and synchronous sink work are not preemptible.
Partial delivery is not a complete response.
Host discovery keeps its separate absolute deadline.

The direct client owns selected-Message interpretation: a Store/Session/key address needs no local capture, and observation validates envelope, exact key, command kind and Session binding.
The selected terminal outcome outranks Session work, and terminal observations omit `work` rather than fabricate runnable work.
Non-200, absent, malformed or mismatched observations remain read errors, not saved work failures.
Observation uses [Client's fixed-storage facts](admission.md#recovering-a-submission-after-a-lost-reply); output renders those facts, never unknown extensions.
The exact Action ID is the attention target, without periodic reminders.
Current inspection and keyed observations are separate coherent snapshots, not a combined transaction, and no reader substitutes a successor's result for the originally selected Message.
Current interpretation validates the promised offset-zero body and traverses one caller-owned immutable capture, so no collection cap or resident population results.
Semantic JSON trades roughly five input traversals for fixed storage and independence from JSON field order; failure never publishes a successful partial observation.

### Supported model IDs

`model_catalog.shipped` is the single compiled-in catalog of model facts, generated from a models.dev snapshot; for duplicate IDs the OpenAI entry wins, otherwise the first provider's.
There is no catalog default effort or per-Adapter context cap.
For each Host consumer operation the Store selects the saved source's generation and facts together; only absence of a saved source selects shipped facts.
A saved generation is authoritative even when empty or lacking the requested ID: it never merges in or resurrects a shipped entry.
Renderers take the caller's selected facts explicitly and own no mutable catalog.
`rui session configure --help` uses shipped facts, needs no Host or credentials and does not claim a Host's saved facts; there is no Host help request or wire fact-discovery extension.
IDs are exact and case-sensitive, with no aliases, prefix matching or inferred providers.
Inclusion claims neither account entitlement nor cross-model continuation qualification.
Persisted model syntax and transport encoding are independent of the compiled list, so inspection, recovery and existing Session work keep exact saved bindings.

The Host does not check the saved model default at startup: any pin with valid syntax starts Sessions, and one outside the catalog runs with default limits.
Missing or unreadable future defaults do not stop a Host serving saved work, but a pin with invalid syntax rejects fresh CLI creation before capture rather than falling back to the recommendation.
A missing or null catalog window uses the unlisted context estimate, and compactAt admission enforces only non-null known windows.
A catalog entry accepts exactly its listed efforts; an unlisted model accepts every effort in Rui's grammar and passes it through.
A provider refusal of an effort update follows [effort inside the history](model-io.md#effort-inside-the-history), not a configuration rejection.

Omitted fresh effort resolves from the applicable saved preference, then `low` if accepted, otherwise the lowest listed effort, otherwise none; an explicit effort or reset wins.
See [model request compaction](model-io.md#model-requests-continuation-and-compaction) for threshold policy.

Live model lists (a Host's OpenAI key list and ChatGPT plan list behind [`/v1/model-list`](inspection.md#public-session-activity)) supply IDs only: windows and efforts always come from the selected catalog.
ChatGPT device sign-in uses the selected catalog's OpenAI IDs because its backend publishes no list.
The model-list source is `catalog` for a catalog list and `catalog_fallback` when a live fetch fails.
The Host refreshes the models.dev catalog and saves it across runs; refreshes affect later configuration admissions, not existing Session settings or frozen Operations.
Each new model Operation freezes the selected catalog's effective context window on its own row (D238), so a refresh between admission, overflow settlement and successor admission cannot make compaction escalation disagree with the failed Operation.
`rui host reload-tools` asks the running Host to list one or every configured MCP server again (D110) and polls [`tools_status`](inspection.md#public-session-activity) every 250 ms for up to 60 seconds.
There is no model-list command, and clients do not read credentials for peer configuration.


## Required evidence

### Interface and owner checks

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Mutation presentation](#public-operations) and canonical envelope | `canonical-failure-integration` | Negatives fail at the exact assertion, not setup. PTYs use one unrenewed ten-second exit deadline. No macOS, power-loss or aggregate claim |
| CLI help and invocation refusals | `cli_invocation.zig` CLI-1 and CLI-2, `human_cli_integration.py:help_case` | The fixture checks an unwritable HOME and unread stdin |
| [Caller capture and recovery](#caller-capture-and-recovery) | `human_cli_integration.py` | Uncertain Bash effect never replayed |
| Attached CLI creation | `attached_creation_cases.py` | Omitted compactAt uses the inherited parent provider and resolved model; no parent preflight read |
| Immutable creation receipts | `start_receipt_cases.py` through `human_cli_integration.py start-receipt` | Revision one survives a later configure and restart; bounded answer retrieval is exercised against large history and must not read a Full report |
| [Saved defaults](#store-selection-and-defaults) | `'preference edits'`, `human_cli_integration.py` | Not credential, launch, Mac or power-loss |
| One ChatGPT sign-in, last login wins; one logout ends both logins (Divyansh chose this on 2026-11-13) | `chatgpt_login_integration.py`, `chatgpt_plan_login.zig`, `cli.zig` auth tests | Synthetic issuer only; no live device-code or browser sign-in. The device-code token is removed locally, never revoked remotely. Failed local reads are unit-tested, not driven through the CLI |
| Saved permission defaults and app settings | `preferences.zig` tests, `app_settings.zig`, `human_cli_integration.py` preference edits | Earlier-release files migrate to version 4 (CLI-37, CLI-38) |
| Preference publication faults | `preference-policy-integration`, `zig test -lc src/preferences.zig --test-filter 'directory sync'` | Linux and macOS in `check`. No crash or power-loss durability |
| Provider selection, credential status | `'installed local credential status'` | Selection does not prove remote acceptance |
| Login chooser, keys and SIGINT | `'login owner'`, `human_cli_integration.py` | Full synthetic exchange and Mac PTY remain required |
| Masked login signal installation | `login-signal-integration` | Linux only. Unfixed owner must fail |
| [Session listing](#session-listing) | `session_list_integration.py`, `session_list_facts_integration.py` | A failed later page must exit nonzero with nothing on stdout. Interrupted delivery and Mac footprint unqualified |

### CLI refusal and exit contract

The exit table and aggregation order are in [Help and prerequisites](#help-and-prerequisites).
Focused proof: `caller_error.zig` saved-rejection goldens, `caller_exit.zig` certainty/remedy and all-pairs aggregation, `cli.zig` saved-reply and uncertainty goldens; `human_cli_integration.py`, `peer_integration.py` and `admission_integration.sh` assert caller codes at the process boundary and require a non-root user.
A fresh unsupported permission mode exits 2 before capture; a wire-created capture or saved replay reaches Host rejection and exits 3.
Do not substitute current validators or live accepted sets for saved replay facts.
