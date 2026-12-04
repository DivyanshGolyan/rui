# Reports, Activity, and local protocol

## Accepted contract

### Capturing and delivering reports

A report may lag and has no global cross-Session revision.
The one exception is Session listing's `since` token: an opaque, in-memory, Host-opening hint of which Sessions may have changed.
It is never stored, is not a revision any read can be asked to be "as of", and is void after a Host restart.

Reports have exactly two closed profiles: **Current**, the default, and **Full**, which is Current plus a closed inventory of public history.
Adding a public historical collection requires changing that inventory.
Physical Attempts, private provider continuation, credentials and storage rows are never report collections.
Repeated content references the owning member that holds the complete bytes in the same Full report; a revision's content belongs to its first `(revision, field)` occurrence, and omitted content needs a separate public read.

A Full model Operation's `offered_tools` is the sorted tool names of the offer frozen at its admission; an allowed or loaded edit, later discovery or a changed Host tool set never changes it.
A Full revision's `app_tools` are the ones that revision declared itself, so a child's revisions are empty and the lane root's carry the declaration history.

Capture is complete for the selected public profile, in deterministic order, with bounded traversal and charged scratch, releasing each owner's DB resources before delivery; a slow client holds no transaction.
Completeness covers the public profile, not every internal fact or one globally consistent instant.
No report collection cap, pagination or cursor, hard capture deadline, section selector or successful partial report is permitted; larger strings stream through fixed windows, so scratch size is not a field limit.

A capture failure releases incomplete scratch and returns an observation error; a delivery failure closes the exchange without appending a second HTTP response or revoking committed work.
Slow delivery keeps its ordinary client capacity and scratch: no detached report queue, worker, payload copy or execution credit.
Restart discards captures.

Each header or body window gets a 60-second socket-inactivity budget, renewed only by positive writes and not counting Store or report production between windows, so a progressing reply has no total deadline.

### Public conversation content

A public conversation item is a canonical applied User entry, assistant text or completed Tool Result (Activity rows `user`, `assistant`, `tool_result`), or a hosted web search (`hosted_call`).
Action values, pending input, instruction text, model-output items (including private reasoning and encrypted continuation), proposals and partial tool groups are not.

A row's `(position, ordinal)` names the item; `POST /v1/activity-content` reads its bytes, resolving the public item in that Session rather than trusting a caller digest.
Parts values are read through [the parts routes](#typed-message-and-action-resolution-parts).

Before exposing content, the Store validates its public classification and metadata, and an ordinary entry's producing admission or Operation and Turn in that Session.
A missing public identity is an ordinary request error; contradictory provenance or private or missing exposed content under an existing public identity fences the Store rather than vanishing through a filtering join.
Privacy applies to the exposed content, not its projection backing, which may legitimately be private.

A range can split UTF-8, so join bytes before decoding.
The Host keeps no traversal or per-Session content cache; each connection owns one fixed window.

The optional `stream:true` delivers the complete value in one fixed-length response through one sequential canonical reader, with no content prepass or staging.
Every reader that starts at the beginning hashes its bytes in order and checks the digest before returning the window that reaches the end, so a whole-value read, stream or model replay cannot succeed over damaged bytes; a ranged read from past the beginning is not authenticated.
An empty or one-window failure returns an error before successful headers; a later fault fences the Host and closes the incomplete advertised body without another HTTP response, so a caller never treats that prefix as complete.

### Typed Message and Action Resolution parts

A Message or Action Resolution whose saved value has parts is addressed by its **owner**: the admission for a Message, the Action for a resolution.
The caller passes the owner with the Session it read it from; the Host never accepts a content identity from the caller.
A Message resolves in the Session that received it and the Session that sent it, including a saved admission not yet applied; an Action resolves only in its own Session.
Content rows are deduplicated across Sessions, so each read is authorized by its owner, never by the value.

`POST /v1/public-parts` returns the whole part list in one JSON reply, each part with its exact byte length and digest.
The value's `bytes` and `sha256` identify its manifest, not the sum of its parts.
`POST /v1/public-part-content` returns one zero-based part's exact bytes, framed as [public conversation content](#public-conversation-content).

The Store certifies the manifest digest, encoding, count, contiguous ordered index and every part identity before the list yields its first part, advancing a bounded cursor between Store entries; the Host captures the list in report scratch and sends nothing on a fault.
A part read is indexed by (owner, ordinal) without re-certifying the manifest, and a whole read authenticates the part against its own identity.
Damage found by either read fences the Store.

The `list-parts` and `read-part` commands write the exact bytes of a Text or Image part to stdout, checked against the certified length and digest, and fail without writing for a missing part, a value without parts, or a foreign or nonpublic selection.

### Tool Call proposals

A proposal is an accepted Tool Call in the model's output; Activity lists each as a `call` row.
Its fields and classification, including any rejection (`unknown_tool` or `invalid_arguments`), are immutable, and an accepted rejected call stays after settlement and restart with no invented Action.

Admission certified an exact length and digest for `name`, `call_id` and `arguments`; a reference to other content (including a deduplicated backing) is authority only when it matches that certificate.
Every read re-resolves the Session and proposal and checks Operation, Turn, call and Action linkage, not a global content digest.
The provider item ID is not a call field: it stays in the item bag, and its digest only rejects a duplicate item ID within one output.
Proposal metadata grants no authorization: an approval binds the freshly inspected exact pending Action through the existing decision route.

### Public Session activity

Session activity is a separate projection, not Conversation repurposed as an inventory, with one row kind per `Kind` in `src/activity_read.zig`: `admission` (a person's or script's Message), `received` (a sourced input), `user`, `assistant`, `call`, `tool_result`, `hosted_call`, `turn_ended`, `stop`, `approval_requested`, `session_changed`, `compacted`, `model_call`, `instruction`, `skill` and `agents_md`.

A model re-reading the Session through `read_transcript` must see everything it was sent, so every entry kind a request is built from (`HistoricalEntryKind`) has a row at its position.

An `instruction` row is the text a Turn was given as its System Instruction entry, at the entry's own position and `recorded_at`; `turn` and `revision` are null exactly for the Skill catalog's instruction.
The `session_changed` row for `instructions` stays beside it: configuring the text and giving it to a Turn are two facts at two positions.
A `skill` row is the complete raw `SKILL.md` a Message bound for its Turn, positioned after its Message's `user` row.
An `agents_md` row is the text a Turn was given as one AGENTS.md entry (Codex's wrapper around the file, or a notice for a file Rui did not load), at the entry's own position, with its `turn`.
Instruction, skill and AGENTS.md text are public; a private or inconsistent entry fences like assistant text, and a screen draws nothing for them.

A `received` row's origin is never a person's, and an `admission` row's always is.
A background Action's final or published value is a sourced input: Activity lists it as `received` (and as a `user` row once applied) with that Action as origin; values add no public Conversation rows.
The background list reads only live Actions through partial indexes, so its cost follows what is running, not the Session's history.
What a screen draws is decided in the view, never by what Activity holds.

Admission, stop and every terminal outcome claim the existing Session sequence in their owning transaction; there is no copied log or second frontier.
A Turn outcome's provenance is its terminal Turn's causing model Operation.
Tool Results validate the whole group's call, output-item and Session, Turn and attempt provenance before exposure, so a malformed sibling link fences even when the caller skips proposal rows.
Full, Current and exact Action inspection keep independent authorities.

A Bash or MCP call's label is its `description` (an MCP call without a usable one uses its tool name).
A Bash `description` is advice, repaired to one tidy line, and a valid Bash descriptor keeps its label even when Bash is disabled and the call is rejected.
A call that handed work to another Session also has an outcome line, written only by `action.queueResolution`; `line` reads it in place of the call line.

A row's `line` is its facts as words: the before text, at most one peer Session reference with the label the Store holds at read time, and the after text.
`sign` is decided once by `tool_presentation.signOf` from the lifecycle code and the finish the tool chose; a tool's finish refines a success only, so failure, denial and cancellation marks are never the tool's.
A frontend draws `sign` and `line` and never learns which tool wrote the row; a UI that cannot draw a link shows the peer's label or ID.
Screens draw a description as one line of prose, with terminal and bidi controls and `\` escaped; `"` shows as written, except in an exact command or field, where it is escaped too.

A hosted web search stays a model output item, not a Tool Call.
The Store saves its facts (action, whether it failed, the pattern, and each provider target's exact bytes in provider order), never the sentence, and its `hosted_call` row derives its presentation at read.
A Session stored before schema 96 reads its searches as `none` with no targets.

Lightweight Current, Activity, Conversation and idle-classification reads validate linkage and public field metadata against the admission certificate without reopening command or private provider payloads; later corruption confined to undisplayed payload bytes need not be detected by polling.
Full inspection, Action arguments, execution input and model replay verify every byte they read against its digest.
Descriptions grant neither execution nor permission authority.

A page asking for every kind carries `aggregates`, read under the same Store lock at the page's boundary: the exact total of call activity awaiting presentation with its newest identities, and the senderless Messages admitted and neither applied nor excluded.
A page whose `kinds` are not every kind has `aggregates` `null`: not read, never an empty count that reads as none waiting.
Unpublished groups keep all calls including settled siblings, and Turn completion retires nothing; the fixed page end limits history rows, not current call activity, so newer calls stay visible during frozen catch-up.
The frontend commits the snapshot and its cursor together only after successful joined presentation.

Each row source is gated by the requested `kinds` before it reads, so an unasked kind costs no read unless it shares a source with an asked one (`user` and `assistant` share Conversation entries).
A person's Messages alone are one index seek, whatever the history length; a page that lists `received` reads all of a Session's Messages by position.
Rows order by `(position, ordinal)`: only complete Tool Result groups share a position, with one-based call ordinals; a Session's own `approval_requested` row shares its call's position at ordinal 1; a revision's `session_changed` rows share its position, numbered from zero; every other row, including forwarded child facts, uses zero.
A non-null ordinal names an actual row in this Session and `end`; continue from the last returned row with the same `end` and direction.
A null ordinal is a sequence boundary excluding all rows at that position, so forward catch-up captures a fresh end from the preceding one with null ordinal and group ties are not replayed.
Later appends and group completion never backfill an earlier prefix, except D219: a resolved `model_call` appears at its original admission position even within an earlier captured end, and a forward follower already past it must reread that range.

A page's cost does not grow with history: each row source is an index range seek, and a forward page's live call activity reads only calls accepted after the page and those still waiting.

Row details a reader cannot derive from the wire types:

- `at` is the Host Unix second the owning fact committed: the admission for `admission`, the Conversation entry for `user` and `assistant`, the producing Operation's resolution for `call`, the group's last acceptance for `tool_result`, and the fact itself for outcomes and stops.
  Host wall-clock times order nothing and can repeat or step back.
- `call` and `approval_requested` carry `description`, `tool` and `server` derived at read.
  `server` comes from the proposing Operation's frozen offer, never today's tool set; `description` is null for an unknown tool, for arguments no tool accepted, or for an app call.
  Opening either through `activity-content` returns the original arguments JSON.
- `approval_requested` follows each call whose Action was saved under an `ask` revision, whatever was decided since, dated by the settlement that saved the Action.
  Core built-in tools never request permission, and approval pages cost the same however many calls ran without asking.
- Forwarded `approval_requested` and `turn_ended` rows take the receiving Session's position and carry the originating child's `session`.
  Forwarding never alters the child's row or backfills a captured ancestor feed prefix.
- A `turn_ended` ending is derived from the saved outcome, so it is not a Store format: a Session stop selecting a cancelled Turn is `stopped`, any other cancellation `interrupted`, and a refusal that resending meets again is `provider_refused`.
  `out_of_quota` carries the provider's `resets_at`, an estimate, not a lock.
  `content` is a done Turn's answer only; a failed Turn's words are its `report`.
- An assistant row is `final` exactly when it is its done Turn's answer, read from the saved items' phases rather than matched by text, so a repeated or blank answer still marks its own row; this is judged only on a page whose `end` reaches the `turn_ended` row.
  Stop selection and pending or completed status are likewise judged at the end.
- A `session_changed` row names one changed setting (or `reasoning_effort_refused`), is written with the revision's commit at one position, and is never edited; creation and an unchanged revision have none.
  A refused effort update's report is written once at its own position, without editing the revision.
- A `compacted` row sits at its compaction item's position, taken at settlement, so no earlier page gains it.
- A `model_call` row is one resolved model Operation, including failures and compactions, at its admission position with ordinal zero, dated by resolution.
  `served_model` comes from stored evidence, never the requested model; missing evidence, usage and timings are null, not zero.
  `latency_ms` runs from request sent to the attempt-ending write, and `first_event_ms` to the first HTTP response event, not the first token; both describe the final attempt only, and no later write amends them, so a backoff keeps them through restart.
  No per-attempt history is stored.
- A listing row and a completed live-work read carry `read_version`; the overview keeps the newest per key, so an older read never regresses a row, and only a Host handshake establishes the opening identity.
  The live `work` object carries nullable `creator` from the saved [Session provenance](sessions.md#session-provenance), kept by detached children.
- An Archived window (`list_sessions` with `window` set) reads one page of slim rows in one Store round.
  `first_prefix` is a fixed prefix of the first Message, cut at a whole UTF-8 scalar, present only for inline non-private Text; the Host serves no first line or ellipsis.
  `more_below` is exact for `head` and `below`, `more_above` for `tail` and `above`; the opposite flag is only a hint, and an empty page after a stale anchor makes the client re-read from `head`.

`POST /v1/activity-search` folds only ASCII case, engine-independently, and streams existing public content through `ContentReader` under a fixed scan budget per request; SQL chooses only candidate identities, never text matches.
Searched text is exactly what a row's `Item.body` names: Message, assistant, instruction and skill text; Turn-ending content (a done Turn's answer, or a failed Turn's report); Tool Results; a call's tool name then its arguments JSON; and a hosted search's first 8 targets then its pattern.
Output schemas, usage, call IDs and private provider material are not searched.
The fields of one call or search form one stream with a newline between them, so a query never matches across fields; in a parts value each Text part is searched alone, Image bytes never, and the manifest's bytes are charged first.
A budget-limited reply may hold no matches and still have `next`: the exclusive cursor proceeds to older entries, even when scanning stopped inside a large entry, rather than resuming it.
`read_transcript` with `query` uses this search; search adds no Store format, index or SQL text matching.

### Tool and model lists

`POST /v1/control/tools-reload` only records a request to list one MCP server or all, so a lost reply is recovered by asking again; `POST /v1/tools-status` reports each server's state.
Both replies carry the replying Host's `instance`, so a client can tell a restarted Host from the one it asked.
One landing rule serves the CLI, the `/reload-tools` notice and the TypeScript client: an empty ask lands at once; otherwise an asked server has landed when the status `instance` equals the reply's and its `finished` is at least the asked generation, or, for a different instance (generations restart at 0), when `finished` is at least 1.
A status with no row for an asked server, or `last` of `never` once landed, is invalid.

`POST /v1/model-list` returns each served connection's `source` and `models`, with `known`; an unlisted model runs with default limits.
A connection's `models.allow`, when set, filters each source; `known` describes catalog facts and does not establish credential access.
Each model's `refused` names the connections that refused it, in connection order.
A turn that fails with `provider_model_unavailable` on a (connection, model) pair records a refusal, held in Host memory only and forgotten on Host restart.
A refusal holds only while that connection's epoch equals the epoch the refused turn ran at; a later successful turn of the same pair clears it.
Catalog and live lists never record or clear a refusal.
The epoch advances lazily at that connection's next turn, so a sign-in change ends a refusal only then, not when the credential changes (an eager bump is deferred to the credential-change work).
The ChatGPT device sign-in has no list, and a key connection that does not declare `models.list` as `openai` has none either; both answer `catalog` with the catalog's OpenAI IDs.

The execution owner's HTTP/2 client fetches provider lists (`GET BASE/models`, or a ChatGPT plan's `GET https://api.openai.com/v1/models`) and the unauthenticated `https://models.dev/api.json` at Host start and on every model-list request, unless already in flight.
Each fetch has its own stream beyond Active Capacity and reserves no model slot.
A plan's GET borrows a lease from the Host's one sign-in worker only when no model slot waits for it; it never waits for a refresh or forces one on a 401, and without a usable sign-in the lease fails.
A source is `pending` while the initial fetch runs, and `live` with the provider's IDs after success.
An unsuccessful initial fetch or lease publishes `catalog_fallback`.
A refresh of an existing live list retains its source and IDs while in flight and after failure.
The reply signals refresh, then reads one Store fact generation and renders it with the retained provider lists without waiting for the network; the Host retains no fact snapshot between requests.

The models.dev fetch sends `If-None-Match` with the saved ETag; an oversized or duplicate response ETag refuses the refresh.
A 304, failed refresh or failed publication keeps the saved generation and prints one stderr line.
`openai_listed` records only models.dev's OpenAI-list membership, for the D151 merge and D154 list; it is not availability or capability.
Batches share one queued write transaction with source publication last, because `model_id` is the primary key and separately committed batches would erase old facts before publication.
Removed IDs keep their older rows, which current-generation reads ignore; runtime SQL never deletes them.
One Store read selects source presence and that generation's facts together, shared by single-model admission and model-list reads; restart reads the same authority without waiting for discovery.

### Search Session history

`POST /v1/session-search` searches public Activity across the selected SQLite Store. The request supplies `query` with optional `kinds`, `archive`, and `limit`, or it supplies `cursor` to continue a page.
The query accepts up to eight words in 256 UTF-8 bytes. ASCII letters match without regard to case. Every word must occur within the same Activity entry.
The search includes a person's Message at its admission, each assistant message, and each public tool call name or description. Only Text parts of a multipart Message contribute to matches.
A Session Retry keeps the original Message at the same admission address. New assistant messages and calls from the Retry have their own addresses.
Each hit carries the Session reference, exact decimal-string `position` and `ordinal`, kind, current Session label and archive state, and matching excerpts. A witness names its field and Text part when present, with byte offsets and highlight lengths.
Open the hit through the existing public Activity reader for its Session. A tool call's exact content is its original arguments. The Activity row has its description.

The Host returns the newest matching publications first. A continuation resumes below the last examined publication and excludes newer publications. A bounded search page can carry a continuation even when it has no hits.
`building` means the Host is indexing the initial history. `catching_up` on a ready page means newer Activity is still being indexed. `restart` asks the caller to start the query again after an index generation change. `unsupported` is the result on a MySQL Store.

### Work state and wait conditions

A Message observation follows its own `binding` or exclusion: unbound queued input may depend on a predecessor's active Turn, bound input on its own Turn, and neither inherits an unrelated Turn's failure.
`binding` says nothing by itself about completion and survives a terminal result.
`src/message_observation.zig` derives the required Message `state` once; readers switch on it rather than deriving it from `queue` or `work`.
Its precedence puts a stop-excluded input at `cancelled` without an invented binding, and `waiting_for_permission` (including unbound input queued behind that dependency) ahead of `processing`.
Only nonterminal accepted Messages carry `work`.
After a newer Message supersedes an approval, `first_action` and `actions.decide` are null even while the Message stays `waiting_for_permission` until automatic denial is recorded; a promoted background Action can stay actionable after its Turn ends.

Optional `recovery` lists the bound Turn's Actions saved with `resolution_code='indeterminate'`, not an inferred Host restart or model retry, newest first by Operation then call ordinal rather than `resolved_at`.
It stays visible after the Message ends, and an indexed `EXISTS` gates the bounded read, so a Message without recovery pays nothing and history never grows it.

**Session work** is one derived value for the whole Session; `src/session_work.zig` owns its state table and precedence, and no phase is stored.
Each state carries `since`, the Host Unix second the Session entered it.
Decisions that table's code does not explain:

- The Host serves the state and the actions, nothing else about the work.
  What the state asks of the person is a pure function (`standing` in `src/session_work.zig`), so no reader keeps a second copy to disagree with it; a reader outside Zig derives it from `actions.decide`, `state.kind` and, for `bash`, `approvals`.
  A served `actions.decide` asks in every state.
- `stop` is true when a stop would end work: a running or pending Turn, an owed tree obligation, a queued Message or the Session's own unresolved background Action.
  `interrupt` is true only for an in-flight model Operation of the current Turn, not for a completed Turn with an outstanding tree obligation.
- `actions.retry_offer` is the opaque failed Turn ID the Host offers for Session retry, as a decimal string, or `null`; it comes from the same work read as the failure.
- **Attached tree obligations (D239):** a Session owes its parent until its active Turn, eligible queued Message past its stop cutoff, unpublished forwarded rows, undelivered ending Message and owed descendants have transferred into the parent's feed or eligible input.
  `src/store/domain/session_obligation.zig` alone reconciles this before commit, so no reader scans attached Sessions or re-derives publication eligibility.
  Only otherwise settled own work becomes `working`; Turn, Operation and Action identities stay the Session's own, and standalone agents do not count.
  An unresolved background Action is not an obligation: its Session has settled, and its final value is later ordinary input owed once admitted, so the Session and its ancestors never read `working` for it alone.
- **Latest** and **before** follow the Session's order, never the clock.
  A tool group's changes follow its proposal, its resolutions follow acceptance position, and a queued admission and an outcome compare by position.
  An `allow_once` decision and a Bash launch claim no position: a decision is ordered against a resolution by time, and `bash` dates from its earliest launch time.
  Authorization under `bypass` comes with the proposal and is not a decision.
- **`pending`** means eligible, not admitted; whether Active Capacity is why it waits is not a Store fact.
- A retry falling due changes the Host's work version even without a Store commit: the Host records affected Sessions in the change ring so incremental readers see it even when execution capacity is full, and reads a past-due retry as `pending`.
- While pending, a Message's `work.state` keeps the full value; its coarse permission dependency informs the Message `state`, and `first_action` may still name an actionable sibling while Bash runs.

The Host reads a Message's admission, binding or exclusion, outcome and, while pending, Session work and earliest actionable Permission Request in one Store-owned observation, with the gated recovery read under the same ownership; it is not a global cross-owner snapshot.
A compound Message observation binds its content identity to the saved command and admission, and certifies the manifest and ordered index before returning it.

All waits observe work; they never start or resume it, and later activity cannot retarget one.
`request wait` selects its original request key in its captured or explicit Store and returns when the request `state` is terminal, `rejected` or `waiting_for_permission`; adapter Session waits select the active Turn, otherwise the oldest queued admission, and the terminal-only wait ignores `waiting_for_permission`.
`src/command_wait.zig` owns the wait: once a read names the command's Session, it follows that Session through `host_link` on at most one background [live line](#live-line), and re-reads only when the line says the Session changed or, when the line is refused, on the command poll schedule.
Until the Session is known, and whenever the link cannot read, it reads the command directly on that schedule; `src/request_wait.zig` owns the schedule and that choice.
Host-unavailable replies retry within the timeout; the Host adds no thread or resident waiter, and the line holds no waiter or saved fact.
Timeout or interruption leaves work unchanged and prints the latest full observation, never the opaque `since`.

Attention does not create a Session phase or imply that progressing siblings are blocked; permission attention beside in-flight work does not label the whole Session blocked.
On permission return, an adapter caller reads every actionable ID through a separate bounded-memory Current snapshot.
Later results may reflect newer commits; only a decision revalidated against the Host's exact target authorizes an Action.
Inspection shows the unselected pending-message count beside the current state or latest outcome, including after failure; pending input is normal state, not an abandoned-input warning.

### Outcomes and observation errors

Inspection and waits return observed outcomes, including failure and cancellation, as data.
Failure to obtain an observation is a separate error, never evidence that the work failed or a submission was rejected.
State-changing core-command admission returns its committed acceptance or rejection under the core idempotency key.
A lost reply leaves that answer uncertain until recovered, and an indeterminate outcome never implies that an effect did not run or may safely be repeated.

A Store infrastructure failure in a core mutation handler is HTTP 500 `invocation_error` with code `canonical_store_failure`, the same as canonical observation failure.
It establishes neither rejection nor absence nor whether commit succeeded; the captured Store, target, inputs and original key remain recovery authority, and no answer, replay or execution fields are fabricated.
Captured JSON pairs the unchanged request handle with an `invocation_error`/`error` event rather than an admission, and fatal diagnosis never replaces the captured identity or demotes an earlier confirmed admission.
The TypeScript client latches a fenced Store once, as `store_failed`, on a `canonical_store_failure` reply or a MySQL Host's `store_fenced` stdout line before exit 1; every later call rejects with it and no restart happens.
A `dispatch_fenced` 503 is not a fence (the Host also sends it for stop and cleanup phases); the client classifies it only after the Host exits, and other 500 and 503 replies never latch.

Answer streams, including Action call ID and argument reads, withhold their final window until every advertised byte and EOF arrive, so a truncated read exits nonzero without complete-looking output.
Before a Permission Decision in an ask-configured Session, interactive presentation shows the exact Workspace and complete decoded Bash command with allow-once and deny, not numeric IDs; explicit inspection keeps Action IDs, provider call IDs and complete arguments.
A decision binds the exact Action target; presentation and inspection grant no authorization.

While observing a saved Message, the interactive caller describes only observed queue dependency and progress, with no invented tool text or retry time, and unchanged observations produce no periodic reminders.
A failed or cancelled saved Message stays distinct from a later answer.
When the original submission loses its reply, its admission is uncertain until its request is recovered; when a confirmed admission later loses observation, it is observed through the original key, never resubmitted.

### Wire format and command output

Compiled public types and exhaustive goldens own the wire fields, unions and omissions; `u64`-class values are JSON strings, and there is no handwritten duplicate schema.
Every JSON value and diagnostic spells DEL and every non-ASCII code point as `\u` through one CLI output owner, so names, Action proposals and Host replies cannot reorder or hide terminal output while decoded values stay exact.
A Message request alone carries its sender's [environment](execution.md#bash-environment) as a framed prefix of its body.
A Message carries either `text` or an ordered `parts` array, never both; the Host validates decoded image bytes and asserted MIME before admission.
Accepted Message replies and observations identify compound input as `type:parts` with its manifest length, digest and owner; a rejected reply carries the submitted form and identity without an owner, and a rejected observation carries no input.

An accepted admission with complete delivery exits zero, and an accepted answer stays authoritative if later cleanup fails; nonzero never proves noncommit.
A rejected, conflicting or unconfirmed one is nonzero.
A delivered rejection or conflict exits 1 with its saved answer on stdout, and stderr names the replay the caller holds (`rui request recover`), which returns that same answer and never resubmits.
A successful one-shot observation of pending, rejected, failed or cancelled work exits zero because the read succeeded; `request wait` exit 0 reports the observed condition, not successful work or permission approval.

Conversation entry is quiet: no configuration banners or routine IDs.
Permission mode is a setting, never a chat-footer suffix; existing Sessions keep their saved mode.
User submissions are `›` blocks with their admission time, assistant prose has no role labels, and the live line ends the conversation only while work is under way.
If opening a Session started from the overview fails after its empty-Session Configure was confirmed, best-effort stderr guidance keeps that request handle and an executable resume command; it reports admission only and promises no delivery under stderr contention.

### Connection capacity and control headroom

Connections serve one exchange then close, without pipelining or idle keepalive, except the live line, which is held outside intake's exchange capacity.
Intake's ownership scales with simultaneous live exchanges, not dormant Sessions, history or admitted pending work; SQLite retains pending work and intake adds no durable queue.
Discovery, Session stop, Model Interruption and Permission Decision stay usable under supported ordinary load.
The former connection quotas and thread-per-connection model are not constraints on the replacement; any cap, buffering or isolation machinery needs demonstrated resource and progress justification.
Demand scaling promises neither unlimited memory nor throughput; genuine descriptor, allocation, scratch and infrastructure failures preserve exact uncertainty recovery.

One local-work stack serves ordinary capture, reply production and cleanup; the other is reserved for stateful control service, and ordinary work cannot borrow it.
Successful local capture starts a fresh ordinary inactivity wait so Host processing does not consume the peer's next wait; discovery keeps its absolute deadline.

After delivery retires, intake closes the accepted socket independently of failed scratch reclamation; retained cleanup keeps its file handles, charge and owner until reclamation succeeds.
Short controls and their complete responses fit a bound derived from their field shapes, with no content scratch.
A request's object members may come in any order, so clients generated from `openapi.json` can build bodies (D212); each appears at most once, required members must be present and unknown members fail.
The parser makes two passes over the metadata so far: the first reads `version`, `kind` and `store` wherever they sit and counts content values as they arrive, the second fills the command, so each content value takes the capture its string arrived in.
Once `kind` is known, content the kind cannot carry fails before capture; before `kind`, at most three scalar content strings are captured, while an ordered `parts` array uses the shared scratch budget.
Discovery keeps one acceptance-derived absolute deadline across headers, body and all reply and error writes, and progress cannot renew it; timeout releases temporary state, not committed work.

Control service permits admission and durable acknowledgment, not a connection held until stop or cancellation completes; completion is observed through later one-shot reads.
If admission is unavailable or the reply is lost, the caller cannot infer whether a control committed; recover core controls with the original idempotency key and inputs.

### Live line

`GET /v1/line` with `Upgrade: rui-line/1` upgrades to a held, notification-only line.
`X-Rui-Line-Use: background|interactive` names its use (absent means interactive; any other value or a duplicate header is refused).
A background line is refused `line_capacity_exhausted` above its share of the pool, which is kept for interactive clients.
A `X-Rui-Host-Instance` naming another instance is refused `host_instance_changed`.
Refusals are JSON errors naming code and status.
Owners: `src/line.zig` and `src/line_intake.zig`; the frame format, shared with Zig clients, is owned by `src/line_wire.zig`.

The line carries no saved fact and no mutation: the app reads its feed from its own cursor when it hears `changed` or `resync`.
Repeated commits to one Session coalesce into one `changed`; `resync` means the change ring no longer covers the line (or too many Sessions changed under `all`) and everything watched must be re-read.
A Store fence or stopping Host sends `failed` and closes the line; an idle line hears it within a second.
A malformed frame, unknown `type` or oversized watch set closes the line without a frame.
The client's rule that every change to a watched target is eventually read is model-checked: `python3 tests/formal/check.py` (TLC over `tests/formal/host_link/HostLink.tla`).

### Live-control notification

Every accepted control result, including replayed acceptance and a reply deliberately dropped after commit, publishes one process-local changed hint before reply handling.
Only the execution owner consumes it.
It clears the flag before scanning, so a publication racing the scan stays set for the next pass and earlier ones may coalesce; it scans the fixed execution slots and rechecks each candidate against canonical Store facts before cancelling transport.
The hint is never admission, settlement or recovery authority; before handoff and after sealed output, the canonical check decides the control without it, and after restart the new owner reconstructs from canonical interruption facts.

### Ingress ownership through admission

Ingress stays connection-owned through the receiving core owner's import or rejection.
Disconnect before complete capture releases it without mutation; once admission is in progress, disconnect cannot revoke it or close its source before commit or rollback and the last read.
Complete upload alone is not admission, a lost state-changing reply recovers through its idempotency key, and restart never imports leftover ingress.
