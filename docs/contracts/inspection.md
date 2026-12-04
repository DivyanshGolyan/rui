# Reports, Activity, and local protocol

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Inspection and local protocol

### Capturing and delivering reports

A report may lag and has no global cross-Session revision.
The one exception is Session listing's `since` token: an opaque, in-memory, Host-opening hint of which Sessions may have changed.
It is not a revision any read can be asked to be "as of", is never stored and is void after a Host restart.

Reports have exactly two closed profiles. **Current**, the default, is the Session's effective settings, current execution state and work, latest relevant outcome, pending-message count, every unresolved Action and actionable permission, every unresolved background Action whatever Turn proposed it (with its attempt and background times, its published value count and its latest value's ordinal, time and content reference), accepted call outcomes still in the active Turn, the selected work's original Message key, and the ten most recent applied Messages from terminal Turns.
**Full** is Current plus a closed inventory: every Session Context Revision; admitted Message with its binding, application or exclusion and outcome; canonical Conversation entry; Turn; model or Action Operation with its public Resolution; Tool Call and ordered Tool Result, including bounded call rejection; Permission Request, Decision and Authorization; and committed Session stop or Model Interruption with its outcome.
Adding a public historical collection requires changing this inventory.
Physical Attempts, private provider continuation, credentials and storage rows are never report collections.

A Message or Action Resolution with parts appears in both profiles as its `parts` content value with its owner, where text would be inlined.
Repeated content references the owning member that holds the complete bytes in the same Full report (a revision's content belongs to its first `(revision, field)` occurrence); omitted content needs a separate public read.

A Full model Operation's `offered_tools` is the sorted tool names of the offer frozen at its admission, read from the existing frozen tool-set identity.
A Full revision's `app_tools` are the ones that revision itself declared, so a child's revisions are empty and the lane root's carry the declaration history.
An allowed or loaded edit, later discovery or a changed Host tool set never changes a past Operation's `offered_tools`.

Capture is complete for the selected public profile, in deterministic order, with bounded traversal and charged scratch, releasing each owner's DB resources before delivery; a slow client holds no transaction.
No report collection cap, pagination or cursor, hard capture deadline, section selector or successful partial report is permitted; larger strings stream through fixed windows, so scratch size is not a field limit.
Completeness covers the public profile, not every internal fact or one globally consistent instant.

A capture failure releases incomplete scratch and returns an observation error; a delivery failure closes the exchange without appending a second HTTP response or revoking committed work.
Slow delivery keeps its ordinary client capacity and scratch, with no detached report queue, worker, payload copy or execution credit.
Restart discards captures.

Each header or body window gets the 60-second socket-inactivity budget, renewed only by positive writes and excluding Store or report production between windows, so a progressing reply has no total deadline.

### Public conversation content

A public conversation item is a canonical applied User entry, assistant text or completed Tool Result (Activity rows `user`, `assistant`, `tool_result`), or a hosted web search (`hosted_call`).
Action values, pending input, instruction text, model-output items (including private reasoning and encrypted continuation), proposals and partial tool groups are not.
A Tool Result shares its group's final acceptance position with a one-based call ordinal; other entries use ordinal zero.
A row's `(position, ordinal)` names the item and `POST /v1/activity-content` reads its bytes, resolving the public item in that Session rather than trusting a caller digest.
A `content` value is `{"type":"text",bytes,sha256}` or, for parts, `{"type":"parts",bytes,sha256,owner}` read through [the parts routes](#typed-message-and-action-resolution-parts).

Before exposing content, the Store validates its public classification and metadata, and an ordinary entry's producing admission or Operation and Turn in that Session.
A missing public identity is an ordinary request error; contradictory provenance or private or missing exposed content under an existing public identity fences the Store rather than vanishing through a filtering join.
Privacy applies to the exposed content, not its projection backing, which may legitimately be private.

Content framing, shared with `public-part-content`: the raw octet-stream response carries total `X-Rui-Content-Bytes` and exclusive `X-Rui-Next-Offset`.
`activity-content` streams the whole value in one response; `public-part-content` returns at most 4 KiB from `start`, repeated until the offset equals the total.
A range can split UTF-8, so join bytes before decoding.
A parts value has no text bytes: `activity-content` refuses it `409` `ContentIsParts` without fencing.
The Host keeps no traversal or per-Session content cache; each connection owns one fixed window.

The optional trailing `stream:true` requires `start:"0"` and delivers the complete value in one fixed-length response through one sequential canonical reader.
The headers name the decoded length; there is no content prepass or staging.
Every reader that starts at the beginning hashes its bytes in order and checks the digest before returning the window that reaches the end, so a whole-value read, stream or model replay cannot succeed over damaged bytes; a ranged read from past the beginning is not authenticated.
An empty or one-window failure returns an error before successful headers; a later fault fences the Host and closes the incomplete advertised body without another HTTP response, so a caller never treats that prefix as complete.

### Typed Message and Action Resolution parts

A Message or Action Resolution whose saved value has parts is addressed by its **owner**: `{"message":"17"}` (the admission) or `{"action":"42"}`.
The caller passes the owner with the Session it read it from; the Host never accepts a content identity from the caller.
A Message resolves in the Session that received it and the Session that sent it, including a saved admission not yet applied; an Action resolves only in its own Session.
Content rows are deduplicated across Sessions, so each read is authorized by its owner, never by the value.

- `POST /v1/public-parts {session, owner}` returns the whole part list in one JSON reply: the value, then every part in ordinal order, each with exact byte length and digest, and an Image part also its MIME type (`image/png` or `image/jpeg`), dimensions and name. The value's `bytes` and `sha256` identify its manifest, not the sum of its parts.
- `POST /v1/public-part-content {session, owner, part, start[, stream:true]}` returns one zero-based part's exact bytes with the [content framing](#public-conversation-content).

Every `sha256` is the [Store content digest](store.md#sqlite-and-representation), not the raw bytes' SHA-256.
Both routes answer `409 parts_unavailable` with `ContentNotFound` for an unknown owner, an owner outside the Session or a missing part, and `ContentIsText` for a value without parts; a part read also answers `RangeOutOfBounds`.

The Store certifies the manifest digest, encoding and count, the contiguous ordered index and every part identity before the list yields its first part, advancing a bounded cursor between Store entries; the Host captures the list in report scratch and sends nothing on a fault.
A part read is indexed (owner, then ordinal) without re-certifying the manifest, and a whole read authenticates the part against its own identity.
Damage found by either read fences the Store.

The `list-parts` and `read-part` commands write the exact bytes of a Text or Image part to stdout, checked against the certified length and digest, and fail without writing to stdout for a missing part, a value without parts, or a foreign or nonpublic selection.
Every other public reader projects such a value as its `parts` content value with its owner; only the text routes refuse it with `ContentIsParts`.

### Tool Call proposals

A proposal is an accepted Tool Call in the model's output; Activity lists each as a `call` row.
Its fields and classification (including the closed optional rejection `unknown_tool` or `invalid_arguments`) are immutable, and an accepted rejected call stays after settlement and restart with no invented Action.
Admission certified an exact length and digest for `name`, `call_id` and `arguments`; each was decoded once into its own content row, and a reference to other content (including a deduplicated backing) is authority only when it matches that certificate.
Every read re-resolves the Session and proposal, not a global content digest, and checks Operation, Turn, call and Action linkage.
The provider item ID is not a call field: it stays in the item bag, and its digest only rejects a duplicate item ID within one output.
Proposal metadata grants no authorization: an approval binds the freshly inspected exact pending Action through the existing decision route.

### Public Session activity

Session activity is a separate projection, not Conversation repurposed as an inventory, with one row kind per `Kind` in `src/activity_read.zig`: `admission` (a person's or script's Message), `received` (a sourced input), `user`, `assistant`, `call`, `tool_result`, `hosted_call`, `turn_ended`, `stop`, `approval_requested`, `session_changed`, `compacted`, `model_call`, `instruction`, `skill` and `agents_md`.
`received` split from `admission` on 2026-11-03 so a page can list a person's Messages alone.
A model re-reading the Session through `read_transcript` must see everything it was sent, so every kind of entry a request is built from (`HistoricalEntryKind`) has a row at its position; a test over a Session exercising each fails when one has none.

An `instruction` row is the text a Turn was given as its System Instruction entry, at the entry's own position and `recorded_at`; `turn` and `revision` are null exactly for the Skill catalog's instruction.
The `session_changed` row for `instructions` stays beside it: configuring the text and giving it to a Turn are two facts at two positions.
A `skill` row is the complete raw `SKILL.md` a Message bound for its Turn (public, at most 1 MiB), positioned after its Message's `user` row.
An `agents_md` row is the text a Turn was given as one AGENTS.md entry (Codex's wrapper around the file, or a notice for a file Rui did not load), at the entry's own position, with its `turn`.
Instruction, skill and AGENTS.md text are public; a private or inconsistent entry fences like assistant text; search does not read them, and a screen draws nothing for them.

Every Message row carries one `origin`, built once from the saved source kind so a Message cannot name a Session and an Action at once: `{"person":{}}`, `{"peer":{session,label}}`, `{"action":"ID"}` or `{"server_event":{}}` (input the Host would admit itself; nothing writes one yet).
A `received` row's origin is never a person's and an `admission` row's always is.
A background Action's final or published value is a sourced input: Activity lists it as `received` (and as a `user` row once applied) with that Action as origin; values add no public Conversation rows.
`action read` pages an Action's published values by ordinal, each with its key, the Host second it was saved (`published_at`) and its text; the background list reads only live Actions through partial indexes, so its cost follows what is running, not the Session's history.
What a screen draws is decided in the view, never by what Activity holds.

Admission, stop and every terminal outcome claim the existing Session sequence in their owning transaction; there is no copied log or second frontier.
Tool Results validate the whole group's call, output-item and Session, Turn and attempt provenance before exposure, so a malformed sibling link fences even when the caller skips proposal rows.
A Turn outcome's provenance is its terminal Turn's causing model Operation.
Full, Current and exact Action inspection keep independent authorities.

Tool Call admission validates the original descriptor and atomically saves a nullable label, the ID of the Session a `message_agent` or `read_transcript` call named, and the three field lengths and digests.
The label is the `description` of a Bash or MCP call (an MCP call without a usable one saves its tool's name); a Bash `description` is advice, repaired to one tidy line, and a valid Bash descriptor keeps its label even when Bash is disabled and the call is rejected.
A call that handed work to another Session also saves an outcome line, written only by `action.queueResolution`, and `line` reads it in place of the call line.

A `ToolPresentation` is `{line, code, sign, publication_position}`: `line` is the row's words as facts (`before` text, at most one `peer` Session reference with the label the Store holds at read time, `after` text) in one 200-byte budget, null only for `unknown_tool` and `invalid_arguments`.
`sign` is decided once by `tool_presentation.signOf` from the lifecycle code and the finish the tool chose; the choice refines a success only, so failure, denial and cancellation marks are never the tool's.
A frontend draws `sign` and `line` and never learns which tool wrote the row; a UI that cannot draw a link shows the peer's label or ID.
`tools.describe`, exhaustive over the Tool Catalog, gives every tool its description; a hosted web search has no model-written field, so `tool_line` describes it from the provider's facts.
Every screen draws a description as one line of prose: terminal and bidi controls and `\` escape, while `"` shows as written; an exact command or field escapes `"` too.

A hosted web search stays a model output item, not a Tool Call, and the Store saves its facts, never the sentence (Store schema 96): action, whether it failed, the pattern, and one `hosted_target` row of exact provider bytes per target in provider order, at most 64. Its `hosted_call` row carries a `ToolPresentation` derived at read, the first eight targets as bounded references, `targets_total` and the pattern's reference; `activity-content` on it takes a `field` index into the targets then the pattern. A Session stored before schema 96 reads its searches as `none` with no targets, drawn `Search the web`.

Lightweight Current, Activity, Conversation and idle-classification reads validate linkage and public field metadata against the admission certificate without reopening command or private provider payloads, trusting immutable admitted metadata; later corruption confined to undisplayed payload bytes need not be detected by polling.
Full inspection, Action arguments, execution input and model replay verify every byte they read against its digest. Descriptions grant neither execution nor permission authority.

An Activity page that asks for every kind also carries `aggregates`, read under the same Store lock: `call_activity` (an exact total and the newest `CallActivity.max_entries` call identities awaiting presentation (`src/activity_facts.zig`), in ascending order) and `queued` (senderless Messages admitted and neither applied nor excluded) at `as_of`, the page's boundary.
A page whose `kinds` are not every kind has `aggregates` `null`: not read, never an empty count that reads as none waiting.
Unpublished groups keep all calls including settled siblings, and Turn completion retires nothing; the fixed page end limits history rows, not current call activity, so newer calls stay visible during frozen catch-up. The frontend commits the snapshot and its cursor together only after successful joined presentation.

`POST /v1/activity-page` takes `session`, nullable `end`, decimal-string `position` and nullable `ordinal`, `direction`, a non-empty `kinds` list and a `limit` of 1 to 16.
Each row source is gated by `kinds` before it reads, so an unasked kind costs no read unless it shares a source with an asked one (`user` and `assistant` share Conversation entries).
A person's Messages alone are one seek in the index of Messages without a Session sender or Action source, whatever the history length; a page that lists `received` reads all of a Session's Messages by position.
Rows order by `(position, ordinal)`: only complete Tool Result groups share positions, with one-based call ordinals; a Session's own `approval_requested` row shares its call's position at ordinal 1; a revision's `session_changed` rows share its position, numbered from zero; every other row, including forwarded child facts, uses zero.
A non-null ordinal names an actual row in this Session and end; continue from the last returned row with the same end and direction.
Null ordinal is a sequence boundary excluding all rows at that position, and forward catch-up captures a fresh end from the preceding one with null ordinal so group ties are not replayed.
Later appends and group completion never backfill an earlier prefix, except D219: a resolved `model_call` appears at its original admission position even within an earlier captured end, and a forward follower already past it must reread that range.

A page's cost does not grow with history: each row source is read through an index on its Session and position, a range seek that stops after 17 rows, merged and cut to the page plus one; a forward page's live call activity reads only calls accepted after the page and those still waiting. Store tests hold opening and forward pages to equal SQLite VM steps after 10 and 10,000 earlier rows, including a long history of Action values.

Row details a reader cannot derive from the wire types:

- `at` is the Host Unix second the owning fact committed: the admission for `admission`; the Conversation entry for `user` and `assistant`; the producing Operation's resolution for `call`; the group's last acceptance (greatest position) for `tool_result`; the fact itself for outcomes and stops. Host wall-clock times order nothing and can repeat or step back.
- `call` and `approval_requested` carry `description`, `tool` and `server` derived at read; `server` comes from the proposing Operation's frozen offer, never today's tool set, and `description` is null for an unknown tool, arguments no tool accepted, or an app call. Opening either through `activity-content` returns the original arguments JSON.
- `approval_requested` follows each call whose Action was saved under an `ask` revision, whatever was decided since, dated by the settlement that saved the Action. Core built-ins never request permission. Settlement stores the call's position on the Action as `approval_position` and the feed seeks that column's partial index, so approval pages cost the same however many calls ran without asking.
- Forwarded `approval_requested` and `turn_ended` rows take the receiving Session's position and carry the originating child's `session`; the rest comes from the child's own Action or Turn facts. Forwarding never alters the child's row or backfills a captured ancestor feed prefix.
- A `turn_ended` ending is derived from the saved outcome, so it is no Store format: a Session stop selecting a cancelled Turn is `stopped`, any other cancellation `interrupted`; `out_of_quota` carries the provider's `resets_at`, an estimate, not a lock; a refusal that resending meets again is `provider_refused`. `content` is a done Turn's answer only; a failed Turn's words are `report`, `{code, message, code_cut, message_cut}` with `code` and `message` each a string or null, and null when the Turn has none.
- An assistant row is `final` exactly when it is its done Turn's answer, read from the saved items' phases rather than matched by text, so a repeated or blank answer still marks its own row, and only on a page whose end reaches the `turn_ended` row. Stop selection and pending or completed status are likewise judged at the end.
- A `session_changed` row names one changed setting (or `reasoning_effort_refused`) and is written with the revision's commit at one position, never edited; creation and an unchanged revision have none. Its `provider` is set exactly when `field` is `provider` and names the connection switched to; `report` carries the provider's code and message of a refused effort update, each whole or cut at its bound with its own cut flag (the shape of a failed Turn's report), which settlement writes once at its own position without editing the revision.
- A `compacted` row sits at its compaction item's position, taken at settlement, so no earlier page gains it; `dropped` counts entries its floor left out beyond the one before it.
- A `model_call` row is one resolved model Operation, including failures and compactions, at its admission position with ordinal zero, dated by resolution. `served_model` comes from stored evidence, never the requested model; missing evidence, usage and timings are null, not zero. `latency_ms` and `first_event_ms` describe the FINAL attempt only (request sent to the attempt-ending write, and to the first HTTP response event, not the first token); one writer snapshots them in the resolution or retry-scheduling UPDATE so a backoff keeps the pair through restart, and no later write amends it. No per-attempt history is stored (schema 68, nullable, no backfill).
- A listing row and a completed live-work read carry `read_version`; the overview keeps the newest per key, so an older read never regresses a row, and only a Host handshake establishes the opening identity. The live `work` object carries nullable `creator` from the saved [Session provenance](sessions.md#session-provenance), kept by detached children.
- An Archived window (`list_sessions` with `window` set) reads one page of 1 to 40 slim rows in one Store round, the reader owning the page size; `first_prefix` is the first 512 bytes of the first Message, cut at a whole UTF-8 scalar, present only for inline non-private Text, and the Host serves no first line or ellipsis. `more_below` is exact for `head` and `below`, `more_above` for `tail` and `above`; the opposite flag is only a hint, and an empty page after a stale anchor makes the client re-read from `head`.

`POST /v1/activity-search` folds only ASCII case, engine-independently, streaming existing public content through `ContentReader` under a fixed 8 MiB scan budget per request (query 1 to 256 bytes, snippets at most 160 bytes); SQL chooses only candidate identities, never text matches.
Searched text is exactly what a row's `Item.body` names: Message, assistant, instruction and skill text, Turn-ending content (a done Turn's answer; a failed Turn's report as the line `code: message`, with a cut mark after a cut part), Tool Results, a call's tool name then its arguments JSON, and a hosted search's first 8 targets then its pattern; output schemas, usage, call IDs and private provider material are not searched.
The fields of one call or search form one stream with a newline between them, so a query never matches across fields; in a parts value each Text part is searched alone, Image bytes never, and the manifest's bytes are charged first.
A budget-limited reply may hold no matches and still have `next`: the exclusive cursor proceeds to older entries, even when scanning stopped inside a large entry, rather than resuming it.
`read_transcript` with `query` uses this search. Search adds no Store format, index or SQL text matching.

`POST /v1/control/tools-reload` only records a request to list one MCP server or all (D110), so a lost reply is recovered by asking again; `POST /v1/tools-status` reports each server's state.
Both replies carry the replying Host's `instance`, so a client can tell a restarted Host from the one it asked.
One landing rule serves the CLI, the `/reload-tools` notice and the TypeScript client: an empty ask lands at once; otherwise an asked server has landed when the status `instance` equals the reload reply's and its `finished` is at least the asked generation, or, for a different instance (generations restart at 0), when `finished` is at least 1.
A status with no row for an asked server, or `last` of `never` once landed, is invalid.

`POST /v1/model-list` returns each served connection's `source` and `models` with `known`; an unlisted model runs with default limits.
A connection's `models.allow`, when set, filters each source; `known` describes catalog facts and does not establish credential access.
Each model also carries `refused`: the names of the connections that refused it, in connection order.
A turn that fails with `provider_model_unavailable` on a (connection, model) pair records a refusal, held in Host memory only (no timer, no Store change) and forgotten on Host restart.
A refusal holds only while that connection's epoch equals the epoch the refused turn ran at; a later successful turn of the same pair clears it. Catalog and live lists never record or clear a refusal.
The epoch is the one `ConnectionUsage` last began for the connection, which advances lazily at that connection's next turn: a sign-in change therefore ends a refusal only at that connection's next turn, not when the credential changes (an eager bump belongs with the credential-change work).
The ChatGPT device sign-in has no list, and a key connection that does not declare `models.list` as `openai` has none either; both answer `catalog` with the catalog's OpenAI IDs.
The execution owner's HTTP/2 Client fetches provider lists (`GET BASE/models`, a ChatGPT plan's `GET https://api.openai.com/v1/models`) and the unauthenticated `https://models.dev/api.json` at Host start and on every model-list request, unless already in flight; each has its own stream beyond Active Capacity and reserves no model slot.
The plan's GET borrows a lease from the Host's one sign-in worker only when no model slot waits for it, never waits for a refresh and forces none on a 401; without a usable sign-in the lease fails.
A source is `pending` while the initial fetch runs and `live` with the provider's IDs (at most 512, 16 KiB per connection, held in Host memory) after success.
An unsuccessful initial fetch or lease publishes `catalog_fallback`. A refresh of an existing live list retains its source and IDs while in flight and after failure.
The reply signals refresh, then reads one Store fact generation and renders it with the retained provider lists without waiting for the network; the Host retains no fact snapshot between requests.

The models.dev fetch sends `If-None-Match` with the saved ETag (at most 512 bytes; an oversized or duplicate response ETag refuses the refresh) and caps its body at 16 MiB.
A 304, failed refresh or failed publication keeps the saved generation and prints one stderr line.
The shared integration boundary disables catalog discovery for all descendants, including detached Hosts; catalog cases supply their own test URL.
The Store saves `model_fact(model_id,context_window,efforts,openai_listed,generation)` and one `model_catalog_source(slot=1,etag,generation,fetched_at)` row.
`openai_listed` records only models.dev's OpenAI-list membership for the D151 merge and D154 list, not availability or capability.
Batches share one queued write transaction with source publication last: `model_id` is the primary key, so separately committed batches would erase old facts before publication.
Removed IDs keep their older rows, which current-generation reads ignore; runtime SQL never deletes them.
One Store read selects source presence and that generation's facts together, shared by single-model admission and model-list reads; restart reads the same authority without waiting for discovery.

### Work state and wait conditions

A Message observation follows its own `binding` or exclusion; unbound queued input may depend on a predecessor's active Turn, bound input on its own Turn, and neither inherits an unrelated Turn's failure.
One Host function (`src/message_observation.zig`) derives the required Message `state`; readers switch on it rather than deriving it from `queue` or `work`.
Its precedence puts a stop-excluded input at `cancelled` without an invented binding, and `waiting_for_permission` (including unbound input queued behind that dependency) ahead of `processing`.
`binding` says nothing by itself about completion and survives a terminal result.
Only nonterminal accepted Messages carry `work`, with the same Session `state` as Current and list rows, nullable `first_action` (the earliest actionable Permission Request) and `actions` (`stop`, `interrupt`, `decide`).
After a newer Message supersedes an approval, `first_action` and `actions.decide` are null even while the Message stays `waiting_for_permission` until automatic denial is recorded; a promoted background Action can stay actionable after its Turn ends.

Optional `recovery` reports the bound Turn's Actions saved with `resolution_code='indeterminate'`, not an inferred Host restart or model retry: at most four `unknown_outcomes`, newest first by descending Operation then call ordinal (not `resolved_at`), with `more` for omitted older ones.
It stays visible after the Message ends, and an indexed `EXISTS` gates the bounded read so a Message without recovery pays nothing and history never grows it.

**Session work** is one derived value for the Session as a whole; `src/session_work.zig` owns its state table and precedence, and no phase is stored.
Each state carries `since`, the Host Unix second the Session entered it, read from the owning row's time.
Decisions that table's code does not explain:

- The Host serves the state and the actions, nothing else about the work: what the state asks of the person is a pure function (`standing` in `src/session_work.zig`), so no reader holds a second copy to disagree with it. The Overview, terminal rows, the Store's roll-up count and the attention record read it there; a reader outside Zig derives it from `actions.decide`, `state.kind` and, for `bash`, `approvals`. A served `actions.decide` asks in every state.
- `stop` is true when a stop would end work: a running or pending Turn, an owed tree obligation, a queued Message or the Session's own unresolved background Action. `interrupt` is true only for an in-flight model Operation of the current Turn, not for a completed Turn with an outstanding tree obligation.
- `actions.retry_offer` is the opaque failed Turn ID the Host currently offers for Session retry, encoded as a decimal string. It is `null` when no retry is offered. The offer and failure come from the same work read.
- **Attached tree obligations (D239):** a Session owes its parent until its active Turn, eligible queued Message past its stop cutoff, unpublished forwarded rows, undelivered ending Message and owed descendants have transferred into the parent's feed or eligible input. `src/store/domain/session_obligation.zig` alone reconciles that before commit in one set-based ancestor projection, and the nullable `session.obligation_since` fact with its live parent index serves Current, listing and Activity, so no reader scans attached Sessions or re-derives publication eligibility. Only otherwise settled own work becomes `working`; Turn, Operation and Action identities stay the Session's own, and standalone agents do not count. An unresolved background Action is not an obligation: its Session has settled, and its final value is later ordinary input that is owed once admitted, so the Session and its ancestors never read as `working` for it alone.
- **Latest** and **before** follow the Session's order, never the clock. A tool group's changes follow its proposal, its resolutions follow acceptance position, and a queued admission and an outcome compare by position. An `allow_once` decision and a Bash launch claim no position: a decision is ordered against a resolution by time, and `bash` dates from the earliest launch time. Authorization under `bypass` comes with the proposal and is not a decision.
- **`pending`** means eligible, not admitted; whether Active Capacity is why it waits is not a Store fact.
- A retry falling due changes the Host's work version even without a Store commit: the Host records affected Sessions in the change ring so incremental list and Activity readers see it even when execution capacity is full, and reads a past-due retry as `pending`.
- Message `work` keeps the full value as `work.state` while pending; its coarse permission dependency informs the Message `state`, and `first_action` may still name an actionable sibling while Bash runs.

The Host reads a Message's admission, binding or exclusion, outcome and, while pending, Session work and earliest actionable Permission Request in one Store-owned observation, with the gated recovery read under the same ownership; it is not a global cross-owner snapshot.
A compound Message observation binds its content identity to the saved command and admission and certifies the manifest and ordered index in bounded Store entries before returning it.

All waits observe work; they never start or resume it, and later activity cannot retarget one.
`request wait` selects its original request key in its captured or explicit Store and returns when the request `state` is terminal, `rejected` or `waiting_for_permission`; the adapter Session waits select the active Turn, otherwise the oldest queued admission, and the terminal-only wait ignores `waiting_for_permission`.
`src/command_wait.zig` owns the wait: once a read names the command's Session it follows that Session through `host_link` on at most one background [live line](#live-line), and re-reads only when the line says the Session changed, or on the command poll schedule when the line is refused.
Until the Session is known, and whenever the link cannot read, it reads the command directly on that schedule; `src/request_wait.zig` owns the schedule and that choice.
Every read passes the last full reply's `since` token to `observeCommand`, where `not_modified` retains the prior observation.
Host-unavailable replies retry within the timeout; the Host adds no thread or resident waiter, and the line holds no waiter or saved fact.
Timeout or interruption leaves work unchanged and prints the latest full observation, never the opaque `since`.
Attention does not create a Session phase or imply that progressing siblings are blocked.

On permission return, an adapter caller reads every actionable ID through a separate bounded-memory Current snapshot.
Later results may reflect newer commits; only a decision revalidated against the Host's exact target authorizes an Action.
Inspection shows the unselected pending-message count beside current state or the latest outcome, including after failure; pending input is normal state, not an abandoned-input warning.

### Outcomes and observation errors

Inspection and waits return observed outcomes, including failure and cancellation, as data.
Failure to obtain an observation is a separate error, never evidence that the work failed or a submission was rejected.
State-changing core-command admission returns its committed acceptance or rejection under the core idempotency key; communication loss leaves that answer uncertain until recovered, and an indeterminate outcome never implies that an effect did not run or may safely be repeated.

All five core mutation handlers report Store infrastructure failure, after unchanged fencing, as HTTP 500 `invocation_error` with code `canonical_store_failure`, the same as canonical observation failure. It diagnoses the invocation, not a saved answer: it establishes neither rejection nor absence nor whether commit succeeded.
The captured Store, target, inputs and original key remain recovery authority, and no answer, replay or execution fields are fabricated.
The direct client treats a failure as canonical authority only with HTTP 500, the current wire version, type `invocation_error` and a unique root `code` (escaped-equivalent names included); nested codes and unknown fields are syntax-validated but never authority.
Captured JSON pairs the unchanged request handle with an `invocation_error`/`error` event rather than an admission, and fatal diagnosis never replaces the captured identity or demotes an earlier confirmed admission.
The TypeScript client latches a fenced Store once, as `store_failed` (`RuiStoreFailedError`), on a `canonical_store_failure` reply or a MySQL Host's `store_fenced` stdout line before exit 1; every pending and later call then rejects with it and no restart happens.
A `dispatch_fenced` 503 is not a fence (the Host also sends it for stop and cleanup phases); the client classifies it only after the Host exits, and other 500 and 503 replies do not latch.

`request inspect` presents the saved command's rejection, state, exclusion, failure, cancellation or completion as data, and `request read-result` streams its original public answer.
Answer streams, including Action call ID and argument reads, withhold their final window until every advertised byte and EOF arrive, so a truncated read exits nonzero without complete-looking output.
Before a Permission Decision in an ask-configured Session, interactive presentation shows the exact Workspace and complete decoded Bash command with allow-once and deny, not numeric IDs; explicit inspection keeps Action IDs, provider call IDs and complete arguments.
A decision binds the exact Action target; presentation and inspection grant no authorization.

While observing a saved Message, the interactive caller describes only observed queue dependency and progress through the live line, without inventing tool text or a retry time, and unchanged observations produce no periodic reminders (Divyansh approved this on 2026-10-31, front-end plan PR 3).
Permission attention beside in-flight work does not label the whole Session blocked, and a failed or cancelled saved Message stays distinct from a later answer.
When the original submission loses its reply its admission is uncertain until its request is recovered; when a confirmed admission later loses observation it is observed through the original key, never resubmitted.

### Wire format and command output

HTTP owns closed versioned JSON; compiled public types and exhaustive goldens own fields, unions, omissions and integer encodings (`u64`-class values are JSON strings), and there is no handwritten duplicate schema.
Every JSON value and diagnostic spells DEL and every non-ASCII code point as `\u` through one CLI output owner, so names, Action proposals and Host replies cannot reorder or hide terminal output while decoded values stay exact.
A Message request alone carries its sender's [environment](execution.md#bash-environment) as a framed prefix of its body.
A Message carries either `text` or an ordered `parts` array, never both; the Host validates decoded image bytes and asserted MIME before admission.
Accepted Message replies and observations identify compound input as `type:parts` with its manifest length and digest and the admission as owner; a rejected reply carries the submitted form and identity without an owner, and a rejected observation carries no input.


An accepted admission with complete delivery exits zero, and an accepted answer stays authoritative if later cleanup fails; nonzero never proves noncommit. A rejected, conflicting or unconfirmed one is nonzero; a delivered rejection or conflict exits 1 with its saved answer on stdout, and stderr names the replay the caller holds (`rui request recover`), which returns that same answer and never resubmits.
A successful one-shot observation of pending, rejected, failed or cancelled work exits zero because the read succeeded; `request wait` exit 0 reports the observed condition, not successful work or permission approval.
An accepted answer stays authoritative if later cleanup fails, and nonzero never proves noncommit.

Conversation entry is quiet: no configuration banners or routine IDs, and the default Bash and `bypass` announce nothing.
Permission mode is a setting and never a chat-footer suffix; chat info's Permissions field states `run without asking` or `ask first`, `session list` JSON keeps the exact mode, and existing Sessions keep their saved mode.
User submissions are `›` blocks with their admission time, assistant prose has no role labels, concise tool outcomes stay quiet, and the live line ends the conversation only while work is under way (Divyansh approved this on 2026-10-31, front-end plan PR 3).
If opening a Session started from the overview fails after its empty-Session Configure was confirmed, best-effort stderr guidance keeps that request handle and an executable resume command; it reports admission only and promises no delivery under stderr contention.

### Connection capacity and control headroom

Connections serve one exchange then close, without pipelining or idle keepalive, except the line: one held notification-only connection per client from a pool of `interface.lineCapacity` lines (default 32) outside intake's exchange capacity.
Intake's ownership scales with simultaneous live exchanges, not dormant Sessions, history or admitted pending work; SQLite retains pending work and intake adds no durable queue.
Discovery, Session stop, Model Interruption and Permission Decision stay usable under supported ordinary load.
The former 12/10/2 connection quotas and thread-per-connection model are not constraints on the replacement; any cap, buffering or isolation machinery needs demonstrated resource and progress justification.
Demand scaling promises neither unlimited memory nor throughput; genuine descriptor, allocation, scratch and infrastructure failures preserve exact uncertainty recovery.

One local-work stack serves ordinary capture, reply production and cleanup; the other is reserved for stateful control service, and ordinary work cannot borrow it.
Successful local capture starts a fresh ordinary inactivity wait so Host processing does not consume the peer's next wait; discovery keeps its absolute deadline.

After delivery retires, intake closes the accepted socket independently of failed scratch reclamation; retained cleanup keeps its file handles, charge and owner until reclamation succeeds.
Every valid short control and its complete response fit a field-derived bound (framing and worst-case escaping included) without content scratch.
A request's object members may come in any order so clients generated from `openapi.json` can build bodies (D212); each appears at most once, required members must be present and unknown members fail.
The parser makes two passes over the metadata so far: the first reads `version`, `kind` and `store` wherever they sit and counts content values (`instructions`, `outputSchema`, a Message's `text` or `parts`) as they arrive, the second fills the command, so each content value takes the capture its string arrived in.
Once `kind` is known, content the kind cannot carry fails before capture; before `kind`, at most three scalar content strings are captured, while an ordered `parts` array uses the shared scratch budget and its part and image limits.
Discovery keeps one acceptance-derived ten-second absolute deadline across headers, body and all reply and error writes, and progress cannot renew it; timeout releases temporary state, not committed work.

Control service permits admission and durable acknowledgment, not a connection held until stop or cancellation completes; completion is observed through later one-shot reads.
If admission is unavailable or the reply is lost, the caller cannot infer whether a control committed; recover core controls with the original idempotency key and inputs.

### Live line

`GET /v1/line` with `Upgrade: rui-line/1` upgrades to a held line; `X-Rui-Line-Use: background|interactive` names its use (absent means interactive, any other value or a duplicate header is refused); a background line is refused `line_capacity_exhausted` while free slots are at or below a quarter of the pool; refusals are JSON errors naming code and status, and owned by `src/line.zig` and `src/line_intake.zig`; the frame format, shared with Zig clients, is owned by `src/line_wire.zig`.
A `X-Rui-Host-Instance` naming another instance is refused `host_instance_changed`.
Frames are a 4-byte big-endian length and a JSON object of at most 16 KiB; at most 256 watched Sessions; a pool of `interface.lineCapacity` lines; a ping after 20 seconds with nothing else owed.
The line is notification-only: it carries no saved fact and no mutation, and the app reads its feed from its own cursor when it hears `changed` or `resync`.
Repeated commits to one Session coalesce into one `changed`; `resync` means the change ring no longer covers the line (or too many Sessions changed under `all`) and everything watched must be re-read.
A Store fence or stopping Host sends `failed` and closes the line; an idle line hears it within a second, since intake passes at least once a second.
A malformed frame, unknown `type` or oversized watch set closes the line without a frame.
A commit reaches intake through the Store's second commit subscriber, which writes one byte to the intake wake pipe at most once until intake re-arms it, and only while a line is open.

### Live-control notification

Classify a connection after its complete request line, keeping the 16 KiB header bound and ten-second total header deadline.
Every accepted control result, including replayed acceptance and a reply deliberately dropped after commit, publishes one process-local changed hint before reply handling.
Only the execution owner consumes it: it clears the flag before scanning, so a publication racing the scan stays set for the next pass and earlier ones may coalesce, scans the fixed execution slots and rechecks each candidate against canonical Store facts before cancelling transport.
The hint is never admission, settlement or recovery authority; before handoff and after sealed output, the canonical check decides the control without it, and after restart the new owner reconstructs from canonical interruption facts.

### Ingress ownership through admission

Ingress stays connection-owned through the receiving core owner's import or rejection.
Disconnect before complete capture releases it without mutation; once admission is in progress, disconnect cannot revoke it or close its source before commit or rollback and the last read.
Complete upload alone is not admission, a lost state-changing reply recovers through its idempotency key, and restart never imports leftover ingress.


## Required evidence


### Controls, inspection and local server


### Inspection and waits

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Typed Message and Action Resolution parts](#typed-message-and-action-resolution-parts) | `public-parts-integration`, `store/tests/public_parts.zig`, Host test INS-11 | Text routes refuse a parts value with `ContentIsParts`; every other reader projects it with its owner (INS-12, SH-51) |
| [Live line](#live-line) client: every Host change to a watched target is eventually read, a change during a read owes one more read and never cancels it | `python3 tests/formal/check.py` (TLC over `tests/formal/host_link/HostLink.tla`, mirroring `src/host_link.zig`); each guard's mutation must break a named rule | Bounded: one target, one tracked write at a time (any write, including after an earlier one was read), one Host restart (after a stop, a Store failure or an upgrade), one line death and one refusal; writes are unbounded. The model abstracts redial delays, `host_restart.decide` and the watch set's contents |
| [Request and adapter waits](#work-state-and-wait-conditions) | `request_wait_integration.py` (line wake and the refused-line fallback), `request_wait.zig` tests for the poll schedule, the direct-read choice and exit mapping | Waits never start, resume or retarget work. Permission returns do not replace exact-target validation. Timing alone is not evidence of a token-tier hit |
| Current selection, pending count, ten recent Messages | `'Current facts'`, `current-facts-integration` | Suppressing callbacks beyond 128 rows must fail the complete count. Fixed storage is not process memory or Mac evidence |
| [Per-key outcomes as data](#outcomes-and-observation-errors) | `human_cli_integration.py` | Composed reads may span commits. A timeout proves neither rejection nor work failure |
| Allowed and loaded intent versus the frozen model offer | `store/tests/tool_set.zig`, `human_cli_integration.py tool-intent` | The 129-name offer at the 128-name configured limit has its own test |
| [Full report inventory](#capturing-and-delivering-reports) and scratch | `'Full exposes exact closed'`, `'report scratch exhaustion'` | Latency and growth matrix: none located |
| Null and binding corruption rejection | `canonical_failure_integration.py`, `ADM-19` in `mutation_answer.zig` | Unfixed null witness fails at invalid-response; omitted binding check fails native mismatch, not setup |
| Keyed observation decoder and owner footprint | `canonical_failure_integration.py keyed`, `message_observation_resources.py` | `keyed-bindings` and `keyed-output` fail on unchanged baseline. Footprint is uninstrumented ReleaseSafe, not aggregate memory or Mac |
| Session listing `since` | `change_ring` in `test-logic`, Store `since` tests, the test-build touch oracle, `session_list_integration.py` | Spurious changes are allowed. `not_modified` taking no Store lock is by construction, not counted. Ring overflow under load is #557's measurement |
| [Session work](#work-state-and-wait-conditions) classification | `session_work` in `test-logic`, `store/tests/` work-in-each-state and clock-stepped-back tests | Different reads may observe different commits. An `allow_once` decision against a sibling's resolution, and the earliest launch for `bash`, are ordered by time |
| [Ancestor Activity forwarding](#public-session-activity) (D135, D180) | `store/sqlite_tests/` K4 forwarding regressions | Focused Store recovery; no OS-crash or power-loss claim |
| [Activity `at`](#public-session-activity), [model call rows](#public-session-activity) (D179, D219) | `activity-integration`, `'model_call derives frozen model and usage'`, `server_execution.zig` `'model resolution owner'` on SQLite and live MySQL, model call timing migration tests | Final-attempt timings, not retry totals. Format-68 nullable ALTER preserves format-67 resolutions without backfill |
| First Message, starter and `from_person_at` | `peer_integration.py` | Configure-only Sessions report `null` |
| [Ingress through admission](#ingress-ownership-through-admission) | `admission_integration.sh` | None |
| Slow report readers beside controls | `server_delivery_integration.py` | Mid-capture and partial-delivery failure: none located |


### Server ownership and connection capacity

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Client transport](cli.md#client-transport-and-observations) cancellation and backlog | `'transport cancellation'`, `test-full` | Backlog case Linux-only. Four mutation negatives must go red. Not File/sink preemption, Mac cancellation or aggregate footprint |
| [Host information](host.md#exclusive-store-ownership) probe and CLI status | `'Host information'`, `host-status-integration` | Mode-000 denial needs non-root client. Held-connection descriptor negative: none located. A restart within the same second may report the same `started_at`. Start times order nothing across clock changes |
| Detached launch and startup refusal | `host-launch-integration`, `'startup diagnostics'` | Linux does not qualify Darwin helper or PTY detach. PID SIGKILL is crash cleanup |
| [Exact-instance stop](host.md#infrastructure-shutdown) and effect-aware drain | `host-stop-integration`, `'shutdown fences'` | Not power loss. Forced kill is crash cleanup. Fixed-timeout and wait-removal mutations must fail. Python oracle is not native proof |
| [Ingress ownership](#ingress-ownership-through-admission), deadlines and retained cleanup | `'ingress'` | Not disk latency or forced cleanup |
| [100 incomplete exchanges](#connection-capacity-and-control-headroom) beside controls | `'hundred incomplete'` | Burst is not an admission quota |
| Session-list resource census | `session_list_release_proof.py` | Held-cleanup and leak negatives are opt-in, Linux |
| Reply delivery inactivity and drain | `'reply delivery'`, `server-delivery-integration` | Run apart from load. Not Mac drain or SIGPIPE |
| Controls queue behind settlement | `'active model settlement'`, `control_integration.py` | Store hold proves exclusion, not latency. Unordered contention reports unavailable |
| Host reply and request bounds | `'exact worst-case'` | Each bound derives from the JSON shape its writer writes; no fixed 8 KiB allowance |
| [Conversation content](#public-conversation-content) and streaming | `'public'`, `'sequential work'`, `conversation_page_integration.py` | Whole-value reads check stored bytes against their digest at the end; ranged reads past the start do not. No aggregate memory |
| [Session activity](#public-session-activity) and tool labels | `activity-integration`, `'tool label'` | `RUI_ACTIVITY_MEASURE=1` samples. No latency bound |
| [Content step faults fence](store.md#canonical-content-reads-and-retention) | `'public content SQLite step'` | None |
