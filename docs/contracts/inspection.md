# Reports, Activity, and local protocol

Code and tests own reports, Activity and the local protocol; this file keeps only decisions, platform facts and rules no check enforces yet.

### Capturing and delivering reports

A report may lag and has no global cross-Session revision.
Session listing's `since` token is never stored and is not a revision any read can be asked to be "as of".
Adding a public historical collection to Full requires changing its closed inventory.
Physical Attempts, private provider continuation, credentials and storage rows are never report collections.
Capture releases each owner's DB resources before delivery, so a slow client holds no transaction.
Completeness covers the public profile, not every internal fact or one globally consistent instant.
No report collection cap, pagination or cursor, hard capture deadline, section selector or successful partial report is permitted; scratch size is not a field limit.
Slow delivery keeps its ordinary client capacity and scratch: no detached report queue, worker, payload copy or execution credit.
Each reply window's socket-inactivity budget is 60 seconds.

### Public conversation content

Privacy applies to the exposed content, not its projection backing, which may legitimately be private.
A range can split UTF-8, so join bytes before decoding.
The Host keeps no traversal or per-Session content cache.
A ranged read from past the beginning is not authenticated.

### Typed Message and Action Resolution parts

A Message's parts resolve in the Session that received it and the Session that sent it, including a saved admission not yet applied; an Action's resolve only in its own Session.
Content rows are deduplicated across Sessions, so each read is authorized by its owner, never by the value.
A part read is indexed by (owner, ordinal) without re-certifying the manifest, and a whole read authenticates the part against its own identity.

### Tool Call proposals

A proposal or `approval_requested` entry records what was requested.
The source Session's current `actionable_permissions` names at most one Action, even when several proposals remain visible.
Only a fresh decision on that exact target can authorize it.
See [Authorizing exact actions](execution.md#authorizing-exact-actions).

### Public Session activity

Session activity is a separate projection, not Conversation repurposed as an inventory, with one row kind per `Kind` in `src/activity_read.zig`: `admission` (a person's or script's Message), `received` (a sourced input), `user`, `assistant`, `call`, `tool_result`, `hosted_call`, `turn_ended`, `stop`, `approval_requested`, `session_changed`, `compacted` (its `summary` is the Host-written summary text, null for an opaque provider compaction), `model_call`, `instruction`, `skill`, `agents_md` and `reasoning` (one readable summary or reasoning-text part; encrypted reasoning has no row).

The `session_changed` row for `instructions` stays beside the `instruction` row: configuring the text and giving it to a Turn are two facts at two positions.
Instruction text and historical `skill` and `agents_md` content remain public.
New shell guidance appears in `tool_result`.
A private or inconsistent entry fences like assistant text.
What a screen draws is decided in the view, never by what Activity holds.
The optional `view` on `activity_page` defaults to `raw` for transcript readers. The `grouped` and `expanded` views accept the full set of kinds (including boundary aggregates) or the conversation kinds (without aggregates).
Both views omit inspection details. `grouped` reports consecutive published Tool Results, hosted calls and received peer Messages as one `steps` row when two or more are adjacent. `expanded` returns the individual entries for paging into the run. Open calls remain in the boundary facts.
A range carries the first position, ordinal and time, plus `last_position`, `last_ordinal`, `last_at` and `count`. The first address is always the older one. Results at the same publication position share its timestamp and have consecutive ordinals starting at one. Times can go backward between publications. An ordinal-zero step occupies its position alone.
The page limit counts each range once. Continue forward from the last address of the last row and backward from its first address, keeping the captured `end`. A cursor inside a run cuts it at that cursor.
The terminal combines adjacent ranges when a row between them draws nothing or a new publication extends the run.
Admission, stop and every terminal outcome claim the existing Session sequence in their owning transaction; there is no copied log or second frontier.
A Turn outcome's provenance is its terminal Turn's causing model Operation.
Full, Current and exact Action inspection keep independent authorities.
A frontend draws `sign` and `line` and never learns which tool wrote the row; a UI that cannot draw a link shows the peer's label or ID.
A description's `"` shows as written, as it does in a multiline exact command, and a one-line exact field escapes it.
Later corruption confined to undisplayed payload bytes need not be detected by polling.
Descriptions grant neither execution nor permission authority.
The frontend commits the snapshot and its cursor together only after successful joined presentation.
D219: a resolved `model_call` appears at its original admission position even within an earlier captured end, and a forward follower already past it must reread that range.
Host wall-clock times order nothing and can repeat or step back.
`core` authorization means the Action needs no approval.
The core runner handles both `list_mcp_servers` and `configure_mcp_server`. In `ask` mode, [only the configuration change needs approval](../using-rui.md#managing-mcp-servers).
Forwarding never alters the child's row or backfills a captured ancestor feed prefix.
`out_of_quota`'s `resets_at` is the provider's estimate, not a lock.
An assistant row's `final`, stop selection and pending or completed status are judged only on a page whose `end` reaches the `turn_ended` row.
No per-attempt model-call history is stored.
The overview keeps the newest `read_version` per key, so an older read never regresses a row, and only a Host handshake establishes the opening identity.
An Archived window reads one page of slim rows in one Store round, and the Host serves no first line or ellipsis.
The Archived window flag opposite its direction is only a hint, and an empty page after a stale anchor makes the client re-read from `head`.
In a searched parts value each Text part is searched alone, Image bytes never, and the manifest's bytes are charged first.
Search adds no Store format, index or SQL text matching.

### Tool and model lists

`known` describes catalog facts and does not establish credential access.
The refusal epoch advances lazily at that connection's next turn, so a sign-in change ends a refusal only then (an eager bump is deferred to the credential-change work).
Each list fetch has its own stream beyond Active Capacity and reserves no model slot.
A plan's GET borrows a lease from the Host's one sign-in worker only when no model slot waits for it; it never waits for a refresh or forces one on a 401, and without a usable sign-in the lease fails.
A model-list reply never waits for the network, and the Host retains no fact snapshot between requests.
A connection's `catalog_provider` identifies the models.dev source of its facts, or is null when there is no mapping. The same model ID may have a different `known`, `context_window`, `efforts` and refusal list on each connection.
A successful live list, including an empty list, controls membership. A catalog lookup for a live list selects the listed keys only. Fallback reads select the matching provider ranges. One reply uses one saved generation.
`mode: "resolve"` with `connection` and `model` reads just that pair, without starting discovery, refreshing the catalog or changing picker membership. The `model_list` response uses the connection’s current `source` and reports the requested model’s facts even when that ID is absent from discovery. A filtered ID has no row. An unknown allowed ID gets its normal unlisted efforts.

`catalog_status` on `model_list` and `model_refresh` describes the Host's shared check, not a connection ticket.
It is `idle` before the first check, `pending` while queued or running, `validated` after saving a complete response or revalidating that generation, and `failed` after an unsuccessful check.
A refresh request starts or joins that check before it returns `accepted` with `catalog_status` set to `pending`. `mode: "snapshot"` returns the current menu and shared status without requesting live discovery or a catalog check. Observing a ticket also requests no work. The ticket can report `unlisted` while the check is still pending.
The Host checks at startup and on explicit refresh. A picker read, `list_models` call or child model lookup can start a check after 24 hours without a successful validation. When a check fails, automatic retries wait at least one minute and still respect the last successful check. There is no idle timer.

Batches share one queued write transaction with source publication last. The primary key is `(provider, model_id)` and separately committed batches would overwrite old facts before publication.

### Search Session history

`POST /v1/session-search` searches Session labels and public Activity across the selected SQLite Store. The request supplies `query` with optional `kinds`, `archive`, and `limit`, or it supplies `cursor` to continue a page.
The query accepts up to eight words in 256 UTF-8 bytes. ASCII letters match without regard to case. Every word must occur within the same Session label or the same Activity entry.
The search includes a person's Message at its admission, each assistant message, and each public tool call name or description. Only Text parts of a multipart Message contribute to matches.
A Session Retry keeps the original Message at the same admission address. New assistant messages and calls from the Retry have their own addresses.
Each hit carries the Session reference, exact decimal-string `position` and `ordinal`, kind, current Session label and archive state, and matching excerpts. A witness names its field and Text part when present, with byte offsets and highlight lengths.
Open the hit through the existing public Activity reader for its Session. A tool call's exact content is its original arguments. The Activity row has its description.

Sessions whose current label matches come first (kind `label`, newest Session first, pointing at the Session's newest Activity), paging through the same continuation, then Activity hits. The Host returns the newest matching publications first. A continuation resumes below the last examined publication and excludes newer publications. A bounded search page can carry a continuation even when it has no hits.
A call that names a linked Session uses that Session’s current label, or its reference if it has no label. The index marks such calls and each candidate uses one exact Activity read at its existing publication address. A call-inclusive page can examine up to 128 candidates, including linked calls whose current description does not match. Label changes affect calls reached on later pages without moving the cursor’s publication ceiling.
`building` means the Host is indexing the initial history. `catching_up` on a ready page means newer Activity is still being indexed. `restart` asks the caller to start the query again after an index generation change. `unsupported` is the result on a MySQL Store.

### Work state and wait conditions

An indexed `EXISTS` gates the `recovery` read, so a Message without recovery pays nothing and history never grows it.
The Host serves the work state and the actions, nothing else about the work.
The `tool` work state reports `running` and `approvals` counts for active tool work.
Use `actions.decide` for the current decision target.
`src/store/domain/session_obligation.zig` alone reconciles tree obligations, so no reader scans attached Sessions or re-derives publication eligibility.
An `allow_once` decision and a tool launch take no position.
A decision is ordered against a resolution by time, and `tool` dates from the earliest launch.
**`pending`** means eligible, not admitted; whether Active Capacity is why it waits is not a Store fact.
A retry falling due changes the Host's work version without a Store commit: affected Sessions enter the change ring even when execution capacity is full, and a past-due retry reads as `pending`.
While pending, a Message's `work.state` keeps the full value, and `first_action` may name an actionable sibling while a tool runs.
The Message observation is Store-owned, not a global cross-owner snapshot.
All waits observe work; they never start or resume it, and later activity cannot retarget one.
Adapter Session waits select the active Turn, otherwise the oldest queued admission, and the terminal-only wait ignores `waiting_for_permission`.
Waits add no Host thread or resident waiter, and the line holds no waiter or saved fact.
Timeout or interruption leaves work unchanged and prints the latest full observation, never the opaque `since`.
Attention does not create a Session phase or imply that progressing siblings are blocked.
On permission return, an adapter caller checks the actionable ID in a separate bounded-memory Current snapshot.
Only a decision revalidated against the Host's exact target authorizes an Action.
Inspection shows the unselected pending-message count beside the current state or latest outcome; pending input is normal state, not an abandoned-input warning.

### Outcomes and observation errors

A lost reply leaves the answer uncertain until recovered, and an indeterminate outcome never implies that an effect did not run or may safely be repeated.
A `canonical_store_failure` establishes neither rejection nor absence nor whether commit succeeded; the captured Store, target, inputs and original key remain recovery authority, and no answer, replay or execution fields are fabricated.
Captured JSON pairs the unchanged request handle with an `invocation_error`/`error` event, and fatal diagnosis never replaces the captured identity or demotes an earlier confirmed admission.
Before a Permission Decision, interactive presentation shows the tool, any server name and the proposed arguments.
A decision binds the exact Action target; presentation and inspection grant no authorization.
Observing a saved Message describes only observed queue dependency and progress, with no invented tool text or retry time and no periodic reminders.
A failed or cancelled saved Message stays distinct from a later answer.
A lost submission reply leaves admission uncertain until its request is recovered, and a confirmed admission that loses observation is observed through the original key, never resubmitted.

### Wire format and command output

Host capabilities report connections and make no promise that Bash is installed.
Current and full Session reports, list rows and new creation receipts have no `workspace`, even when inspecting an older Session.
A replayed original creation receipt retains its recorded `workspace` if it had one.

An accepted admission with complete delivery exits zero even if later cleanup fails.
A nonzero exit never proves noncommit.
A delivered rejection or conflict exits 1 with its saved answer on stdout, and stderr names `rui request recover`, which returns that answer and never resubmits.
A one-shot observation of pending, rejected, failed or cancelled work exits zero; `request wait` exit 0 reports the observed condition, not success or approval.
Conversation entry is quiet: no configuration banners or routine IDs.
Existing Sessions keep their saved permission mode.
User submissions are `›` blocks with their admission time, assistant prose has no role labels, and the live line ends the conversation only while work is under way.
If terminal attachment fails after first Message admission, best-effort departure guidance retains the accepted Session ID and an executable resume command.

### Connection capacity and control headroom

Connections serve one exchange then close, without pipelining or idle keepalive, except the live line.
Intake's ownership scales with simultaneous live exchanges, not dormant Sessions, history or pending work; SQLite retains pending work and intake adds no durable queue.
The former connection quotas and thread-per-connection model are not constraints; any cap, buffering or isolation machinery needs demonstrated resource and progress justification.
Demand scaling promises neither unlimited memory nor throughput; genuine resource failures preserve exact uncertainty recovery.
One local-work stack serves ordinary capture, reply production and cleanup; the other is reserved for stateful control service, and ordinary work cannot borrow it.
Once `kind` is known, content the kind cannot carry fails before capture; before `kind`, at most four content fields are captured, a Message's `text` or an Action's `value` with the `instructions`, `outputSchema` and `appTools` documents.
Control service permits admission and durable acknowledgment, not a connection held until stop or cancellation completes.
If admission is unavailable or the reply is lost, recover core controls with the original idempotency key and inputs.

### Live line

An idle line hears `failed` within a second.

### Live-control notification

Only the execution owner consumes the changed hint.
It clears the flag before scanning, so a publication racing the scan stays set for the next pass; it rechecks each candidate against canonical Store facts before cancelling transport.
The hint is never admission, settlement or recovery authority.

### Ingress ownership through admission

Ingress stays connection-owned through the receiving core owner's import or rejection.
Once admission is in progress, disconnect cannot revoke it or close its source before commit or rollback and the last read.
Complete upload alone is not admission, and a lost state-changing reply recovers through its idempotency key.
