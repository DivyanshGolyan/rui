# Tools, execution, and recovery

## Accepted contract

### Model output, tools and permission

#### Accepting an answer or tool calls

A valid model response contains assistant messages, ordered Tool Calls, or both.
The complete provider candidate is validated before atomic admission; a malformed or contradictory envelope rejects the whole candidate, so no message, call, rejection result or Action is admitted.
Each trustworthy call keeps its exact IDs, name, raw argument string and ordinal.

One `final_answer` message selects the Operation's answer; without phased messages the last message does.
`commentary` and `partial_answer` are visible non-final text.
Rui never hides non-final text or concatenates messages into an answer.
More than one `final_answer` is malformed, an unknown phase is unsupported, and a phased response without a final answer must carry Tool Calls.
The `partial_answer` item shape follows a [pinned first-party Codex SSE fixture](https://github.com/openai/codex/blob/970111f6cb62cc02fe36a82ea7d71b37a2889c97/codex-rs/codex-api/src/sse/responses.rs#L759-L798), a synthetic fixture and not a live capture.
Its `end_turn:false` does not relax the requirement for a final answer or Tool Calls.

A completed response without Tool Calls whose selected answer is empty or whitespace-only produces an empty result, not a failure, and completes the Turn only when no queued input remains; nonblank text is the result byte-exact.

A **Tool Call** is one trustworthy model-proposed invocation, classified against the proposing Operation's frozen Tool Catalog in the same admission transaction.
An unknown tool, malformed argument JSON, wrong shape or deterministic descriptor failure gets an immutable rejection result owned by that call, with no Action, Permission Request, Attempt or custody.
The result exposes no parser, storage or permission internals, and arguments are never repaired.
Valid siblings stay admissible, and prefix, calls, classifications, rejections and Actions commit together or not at all.
Rejected calls stay outside Action so that every Action has a canonical executable descriptor.

Each applicable call creates one child **Action Operation** linked to its model parent and call ordinal, with no Step or group entity; Actions run and settle independently, even within one Workspace.

**Background.** `action background` promotes the Session's existing Action: same Action, Attempt, arguments, authorization, executor and deadline, with no permission granted and no replacement launch.
The original call settles at once with a receipt whose note tells the model the final result arrives as new input and polling is pointless, because models called `read_action` 1,132 times on 2026-11-24 and 71% of those polled a running Action (Divyansh, 2026-11-25).
The Session owns a promoted Action beyond its Turn, including approval discovery and Stop propagation.
The Host promotes the same way when a live foreground Action has run `execution.backgroundAfterMs` (default 30 s).
Core tools and provider-hosted `web_search` hold no live Action custody and are never promoted.
No model intent or per-tool option selects backgrounding, promotion never resets the execution deadline, and execution is live-Host only, with no resume or automatic retry after Host death.
A repeated matching command keeps the original selection, and an existing background or final selection wins over a later stop.
MCP calls are unordered against each other, limited only by call slots and Active Capacity credits, and `readOnlyHint` is ignored; a model that needs order makes the second call after the first returns (Divyansh, 2026-11-19, #1913).
Promotion keeps an attempted Action's custody credit, which stays occupied until final Resolution and safe cleanup; an unattempted one waits for an ordinary credit.
When background Actions hold every credit, foreground work waits as usual, and deadlines bound that starvation.

**Published values.** Any live Action can publish values while it runs, whatever its tool: publication belongs to the Action, not to a tool.
Every attempted Action holds a sender handle, its publication identity, and the Host derives Action and Session from it.
A runner inside the Host publishes through `src/action_publication.zig`; an Action that launches a child process (Bash today) gives it the handle, and the child publishes with `rui action publish`, which reaches the same owner.
A foreground value is stored without delivery, even after later promotion; a background value and its sourced Session input commit in one transaction.
A publication never finishes the Action or changes its Resolution.
A replay returns the original receipt even after the handle retires, and a stopped or resolved Action refuses new publications while accepted values survive stop.
Ordinary stdout and stderr are not publications.
Limits: `src/action_value_limits.zig`.

**Recurring timers.** The `timer` built-in accepts an integer `interval_minutes` from 1 to 720 and a nonempty `message` of up to 4,096 UTF-8 bytes.
It holds ordinary Action custody with a 24-hour Attempt budget, using the Host's monotonic clock for the schedule and deadline.
The first tick is due after a full interval. Each accepted tick publishes the supplied message under the same Action and a key for that interval.
Missed intervals do not accumulate a catch-up burst. A full publication backlog skips the due tick and the timer tries again at a later interval.
Ordinary promotion governs delivery. When the timer and other live work occupy every Active Capacity credit, the Session can queue a reminder while its model waits for capacity.
Stop and deadline take precedence over a due tick. The schedule lives with the Host and an interrupted Attempt recovers as indeterminate.

**Final input.** A promoted Action's final Resolution admits one sourced Session input in the same transaction, through the admission owner that serves person and peer Messages, so restart and replay cannot admit it twice.
The input references the Resolution's content and never copies it, and it joins a running Turn at its next input boundary without touching an in-flight request.
A Session stop suppresses final input from its selected Actions and keeps terminal evidence readable; archive uses the same selection.

**Stopping one Action.** `stop_action` and the client stop share one owner.
It selects an Action owned by the calling Session, records one cancelled Resolution through the existing runner, keeps the credit until cleanup, and suppresses final input even after Host restart.
After Resolution it returns the existing Resolution.
Selection acknowledges durable intent, not runner cleanup.
The command source (model attempt or client request) is saved atomically with its answer, and a repeat with the same key and inputs returns that answer.
Session Stop keeps its runner-aware cancellation and uncertainty rules, and recovery records uncertainty without replaying.

**Labels.** A call's label is advice for the screen: optional, never grounds to refuse a valid call, and repaired by one owner (`saved_label`) to one tidy line or none.
Observed state and outcomes come from core facts, never from the model's description.
Function tools are offered with `"strict": false` explicitly, since an omitted field lets the provider make the schema strict; the provider does not check a call against its schema, Rui does.
A call failing that check settles as an `invalid_arguments` rejection whose result says what was wrong, so the model corrects it within the Turn and the Turn does not fail.
The original argument string stays canonical.

**Results.** Each rejection or Action Resolution owns its content and Conversation position, and siblings never rewrite one another.
Once every call has exactly one outcome, the next model Operation may start without another user message.
Its frozen historical view derives one `function_call_output` per call in original call order, ahead of other input selected at that boundary; physical completion order cannot reorder it, and no copied result is durable authority.
Rejection, denial, failure, cancellation and uncertainty all produce results.

#### Authorizing exact actions

The **Tool Catalog** holds definitions, schemas and result contracts, never execution authority.
`web_search` is provider-hosted: the request names it, the provider runs it inside the response, and it never becomes an Action or needs approval.
Fresh CLI and TUI Sessions allow and load every built-in tool, so each tool's own description teaches the model; a model known not to accept images omits `read_image`.
`find_tools` then reaches only tools outside the built-in set, such as MCP tools.
The Host never supplies a tools list (D104), and existing Sessions keep their saved sets.

A tool record's **owner** picks its runner through one table, `owner_runners` in `src/tool_record.zig`; Zig and the Store's SQL both derive from it and EXR-68 checks them against each other.
Who runs a call is derived from its name, never stored.
An `app` tool is a client tool a Session declares.
Its replay policy defaults to `unsafe`, never repeated; a `safe` call is offered again while claims are fewer than `restart_limit`.
`wait_ms` ends the call whether or not it was claimed: unclaimed means it never ran, claimed means indeterminate.
An unsafe record's digest ignores its restart limit, so every other owner's digest is unchanged.
Ranges and defaults: `src/tool_record.zig`.

`loaded_tools` records which of a Session's `tools` are offered up front.
Every loaded name must be in `tools` (`loaded_tools_not_in_tools`), and a strict subset must contain `find_tools` (`loaded_tools_unreachable`).
Changing tools alone keeps equality when the saved sets were equal; otherwise it intersects, and if that leaves a strict subset without `find_tools`, everything becomes loaded.
The intent is a nullable `loaded_tool_set_id`, interned like `tool_set_id`, with NULL meaning equality.
A newly loaded tool joins the next request as `additional_tools` without discarding the cache prefix, and a call to an unloaded tool still settles as `unknown_tool`.

**Core tools** run as one core command with no process, so admission authorizes them at once under either Permission Mode and a stop cancels an unattempted one.
`find_tools` loads at most eight matches in one call-keyed command and revision committed with the call result; a no-match call writes no revision.
SQL selects only unloaded candidates and the Host streams names through the shared `word_search.Matcher`, so every Store engine gives the same answers (D216).
`reload` asks every MCP server to list again and settles at once, so that call searches the tools offered now (D110).
`message_agent` and `start_agent` resolve in the same transaction that admits their Message.
`start_agent` fails the whole call and starts nothing on any refused spec: a missing field, a named provider or Workspace, unsupported effort or an excessive compaction threshold (D140, D165, D166, D221).
A spec that widens the caller's tools or asks for `bypass` under a caller that asks fails naming the field; the Host checks when it runs the call, not at admission.
A child narrows against its parent's configured-name intent, not the loaded intent or current offer, and saves only its own intent.
The agent's Bash starts from the caller's client environment, installed as the task commits.
`read_transcript` reads any Session's public activity feed under public visibility rules and never private provider material.
Outline lines print every typed fact through one formatter (`src/entry_text.zig`), so no stored fact is omitted because a screen would not draw it.
The model has no tool that reads an Action by ID: a final Resolution and each published value are transcript entries.
A Session saved before `read_action` was removed may still name it; the Store never offers or resolves a retired built-in (`retired_names`), and a call to it settles as `unknown_tool`.

`read_image` snapshots and validates PNG or JPEG bytes in charged custody and settles with an image observation; replay uses the saved Resolution without reopening the path.
Linux pins the path and verifies the pinned object before opening it.
macOS stats before a nonblocking open and verifies the opened handle is regular before reading, so a device substituted between the two could be opened but is never read.

`watch_github_pr` is an ordinary ephemeral Host-local Action with its own runner (`github_pr_watch`) and one execution credit, with no per-Session or per-Host limit.
The Host binds the GitHub account when the watch starts and never changes it; an omitted account must resolve to the only account of the Host's own noninteractive `gh` profile, with ambient `GH_TOKEN`-style variables removed, and no other account is ever tried.
It is a signal to look, never a merge-readiness verdict, and its text is built only from typed values: titles, bodies, review text, check output and headers are never exposed.
The first open observation silently seeds the PR. Check Runs, commit statuses, and reviews each seed on their first complete read. An incomplete page leaves that collection's observations intact. A poll whose head changes during the read is retried.
The watch reports typed head, draft/open lifecycle, Check Run, commit status, and observed review changes. A Check Run is keyed by its GitHub ID. An ID first seen after the baseline reports its observed state, even when it is already complete. For commit statuses, the watch compares the newest row per context on the current head and reports its row ID when the state changes. Reposting the same state is silent. An observed state transition includes its previous state. Check Run events carry GitHub’s status and, when completed, its conclusion. Commit status events carry their own state. The event identifies the observed head and time. For Check Run details, use its ID with `gh api repos/OWNER/REPO/check-runs/ID`, using the repository from the watched PR. Each payload carries one event and the `changed` outcome.
The final REST response also supplies PR metadata. The first confirmed value seeds each field. Later confirmed changes report base retargets, conflicts appearing or clearing, GitHub merge state, auto-merge, title or description edits, label and assignee membership, milestones and conversation locks. Unavailable fields preserve their last confirmed values. Edit events omit the text, and base-retarget events carry the repository ID and a digest of the ref name.
After a valid final REST response for an open or draft PR, the watcher may make one GraphQL merge queue read with the bound account under the same request budget and poll deadline. It correlates the response to the REST head SHA, base SHA and base ref. A matching explicit null confirms absence. A missing field, GraphQL errors, unknown queue state or a mismatch leaves the last confirmed membership intact. The first confirmed membership seeds silently. Later changes report `queue_entry_added`, `queue_entry_state_changed` or `queue_entry_removed` with a digest of the GitHub entry ID. Addition and state events include the observed state. A rate limit from GraphQL defers optional GraphQL reads and preserves the REST observation. REST polling continues on its own schedule under the same account budget and honors REST rate-limit hints. A poll that observes close or merge skips the optional read.
For an open or draft PR, the watcher may also read discussion metadata through GraphQL after the mandatory REST reads. The discussion root must match the final REST head. The bound account, poll deadline and request budget apply to each operation. A GraphQL rate limit defers optional GraphQL reads while preserving mandatory REST polling and its last observation. A close or merge poll may read discussion within a short window if the watch already established discussion state. A watch first observed closed or merged does not read discussion history.

Discussion tracks review requests, individual reviews, the overall review decision, review threads, conversation and inline comments, and individual reactions by typed Node ID. An event has `kind: "discussion"`, a `subject`, a typed `change` and a `details` object. Inline comment details carry the comment and thread ID and the review and reply-to IDs when present. Reaction details identify the specific target type and ID, emoji and optional actor. Credentials, comment bodies, names, cursors and private edit metadata do not appear in events.

Each independently paged collection seeds on its first complete read. Before that read, partial samples remember observed IDs and report edits to known items without reporting historical additions. After the collection seeds, partial reads can report additions and edits. Removal requires two comparable complete observations of that collection under the bound account. It means the item left the account-visible collection, not that GitHub proved deletion. A visibility change, omitted scope, invalid page chain or incomplete read breaks removal continuity. A reaction scope deferred by scheduling alone keeps its coverage if its parent was still observed under the same account. The next complete read after lost coverage can report positive changes and restores coverage. Child baselines require an admitted parent; a complete replacement reclaims its missing descendants without publishing cascading removal events. When pending capacity cannot hold all events from a scope, Watch discards that scope's attempted update and preserves earlier staged changes. The existing publication queue owns the projected IDs through delivery or settlement.

Workflow attempt events identify an attributed Actions run and attempt number, with the observed status and terminal conclusion. A complete Actions sample on the first open observation of a head seeds silently. When Actions discovery first becomes available after an incomplete open observation on that head, newly observed attributed attempts are reported in their observed state, without inferring earlier states. The watcher looks up an older attempt only after observing it unfinished and seeing the run advance. It validates the exact reply before staging an event. A missing or incomplete Actions sample preserves the baseline for the same head. After the first open observation on a head, a change between complete and partial Actions coverage emits `workflow_coverage_changed`. An incomplete discovery list or unavailable required attribution reads make coverage partial. An unavailable attribution read does not discard independently validated attempts. Complete coverage does not assert that every run can be attributed or that older attempts were read. An empty run association requires a matching PR rollup and a complete all-state source-branch lookup that rules out plausible competitors. The watch may reuse that proof for the same immutable run identity on the same head. An explicit link alone cannot authorize a later empty link. Optional Actions reads share the bound account and deadline and run after the core PR read.
Optional reads use the shared Host request bucket with eight tokens reserved for mandatory reads. Merge queue, discussion and Actions take turns going first on open polls. Each has a bounded time window, and the merge queue can use one request. Merge queue, discussion and Actions rollup share a GraphQL cooldown. Rate limits on optional Actions REST reads defer those reads independently of the mandatory REST schedule. On terminal polls, eligible discussion reads get their short window before Actions. Confirmed discussion and attempt changes can precede the terminal outcome. Within an observation, discussion events precede Actions events.

`src/github_pr_watch.zig` owns the observations, publication order and outcomes. The Host stages events in RAM and publishes them as Action values in observation order. While the call is in the foreground, its first event is also its final result unless that observation closes or merges the PR. In that case the preceding events are saved for Action reads and the call returns the terminal outcome. A full background backlog pauses polling and retries the staged event under the same publication key. Staging holds at most one observation.
A close or merge ends the watch after it publishes preceding changes from the same observation. Terminal results carry their outcome alone. If the backlog remains full at the hard deadline, the watch returns its observed terminal outcome with an `undelivered_events` count. Without an observed ending, the deadline result carries the earliest undelivered event and a count of any others, or the `no_change` outcome when none remain. Faults that cannot be waited out also end the watch.
A watch runs only while a live Host runs it; one attempted when the Host stops resolves `indeterminate` at recovery, wakes the model, and is never replayed.

Classification uses the proposing Operation's frozen catalog, not the latest configuration: removing Bash mid-request changes only future requests, and a later Operation not offered Bash that still contains a Bash call saves a rejection and creates no Action.

Core owns Permission Mode per Session, and it persists across client disconnect, Host restart and reuse until explicitly changed.
Bypass allows unattended progress without a connected approver, and ask keeps requests for a later client.
Concurrent multi-client use of one Session is not an intended V1 pattern and has no coordination guarantee or per-client grant, so authority never couples to connection lifetime.

**Authorization** durably permits one exact validated Action.
At Action admission the Host selects the saved Session Permission Mode and saves descriptor plus configuration provenance.
`ask` creates one immutable Permission Request and `bypass` creates the Authorization directly.
A decision allows once or denies one exact request, Operation and descriptor under Local Owner authority; server access never implies bypass.
Later mode changes neither answer pending requests, revoke authorizations nor stop running Actions.
Model-request settings never authorize later Actions, and recovery reuses saved permission facts, not the current mode.
No Workspace isolation, global Action serialization or writer coordination is promised.
An authorized Bash command runs as the user with the user's files, network and credentials; the authorization protocol is not a sandbox.

#### Exact Edit

Edit execution is unimplemented and `edit` is absent from the Tool Catalog and configuration.
The following is the contract for a future tool.

##### Proposal and line coordinates

`edit` takes one existing-file path and a nonempty list of whole-line replacements (one-based, start-inclusive, end-exclusive, with expected text), all against the same input state.
Overlap is rejected and adjacent ranges are allowed.
There is no search, fuzzy match, replace-all, multi-file batch, create, delete, rename, mode change or whole-file freshness guard; an insertion checks position only, so include adjacent context to demand freshness.
Replacement bytes are literal: CR stays exact and nothing is normalized.

##### Preview and authorization

The proposal is saved and displayed after shape validation without reading the target, so the preview is proposed text, not verified content, and authorization binds exact path, ranges and text.
Reads and file creation belong to Bash, and there are no Git, repository or Workspace containment rules.

##### Checked copyback and cleanup

After Attempt admission, Edit opens the existing target without create or truncate, checks every expected slice while streaming the whole edited output into charged unlinked scratch, then copies it through the same handle and sets the final length.
Any failure before the copy leaves the target untouched; Edit never pretruncates or rename-replaces the inode.
A failed write, truncate or flush may have changed bytes, and Edit then reports actual evidence or uncertainty, never rollback or false success.
A buffer still used by I/O is never released on cancellation.
Edit has no SQLite, credentials or retry policy, keeps no snapshot or backup, and leaves concurrent writers to the caller.
After custody loss it discards scratch and returns indeterminate without inspection, replay or repair.

### Transactions, execution and recovery

### Admitting an attempt

An **Attempt** is one admitted physical try of an Operation, identified by that Operation and a fresh ordinal; its admission records that execution may happen, not that it did.
**Execution Evidence** is what the local owner reports at terminal delivery, transient and not a saved Resolution; no durable per-try history is kept.

Admission atomically checks applicability, absent Resolution and due policy, records the ordinal, consumes allowance and replaces eligibility with uncertainty.
A final Resolution is immutable.
Denial, stop and interruption need no invented Attempt, and a rejected Tool Call has neither Resolution nor Attempt.
A temporary model failure settles one Attempt while the Operation stays unresolved and eligible; neither the failed try nor the retry creates a new Operation.

### Launching once and retaining cleanup ownership

Only the invocation that commits fresh Attempt admission gets a **Dispatch Permit**, volatile permission to launch once.
Recovery cannot recreate it, since the earlier process may already have launched the effect.

Every live resource has exactly one cleanup owner until its last possible use ends.
**Physical Custody** is the content-free record of that duty; a saved outcome, cancellation or rejection does not shorten it, and custody confers no permission to launch or decide a result.
Terminal evidence is delivered at most once, with duplicate or stale delivery suppressed before custody reuse and no generic late-result arbiter.
Host infrastructure suppression may discard unlaunched work and keep cleanup custody, but it creates no stop, interruption or Resolution.
At the final handoff the Store revalidates the permit and control facts, then **Host launch authority** applies only local launch preconditions, and only then may the effect launch.
Every later control or settlement rechecks its own canonical authority.

### Effect interfaces and evidence

Effect modules own handles, bounded windows and charged scratch, never SQLite, permission or retry policy.
After commit, adapters materialize requests into unlinked scratch, and no transaction spans request construction, provider or process execution, target mutation or delivery.
Core reaches provider, Bash and Edit through private closed inputs and evidence; no public provider module or generic dispatch registry exists.
Owner: `src/codec_abi.zig`.

A provider's wire format is a codec, pinned per Session by name and version, behind one value contract with no calls back into the Host, no file access and no state the Host does not store, so a codec can later run outside the Host's address space.
A built-in codec is trusted: a piece naming a handle the item lacks is a Host defect caught by assertion and tested over the codec's whole domain, not a runtime failure.
A codec that cannot encode a request declines it, which fails the Attempt `provider_codec_failed` before anything is sent.
An image-bearing tool result uses an actual `function_call_output.output` array under its original `call_id`, never a synthetic user Message; text-only results stay strings and old dialects keep their bytes.
MCP image results follow the [MCP result contract](model-io.md#operations-and-frozen-requests).

Request headers come from two owners: the codec writes its own, which may name no field the Host or h2 writes itself (tested over its settings domain, not checked at runtime), and the Host writes the rest after them in a fixed order.

The shell alone decides a failure from an HTTP error body: a quota only at 429, then context overflow, then a refusal at any status, and it decodes, bounds and control-strips the report itself.
The codec only names the provider's codes as neutral `codec_abi.Refusal`s, and every narrowing is permanent, so a codec can narrow a failure but never make one retryable.
A body the classifier cannot read names nothing, so the status rule decides.
The shell keeps every rule across items and events (hashing, answer selection, call count, compaction base, metadata); the codec answers each event with one value and keeps a small stream state the shell stores.

An execution receives its admitted binding, one-shot permit, immutable input readers and cancellation control, and cannot choose another descriptor or read current settings.
The permit stays distinct from the read access needed for validation or preview, and the owner retains the binding before fallible preparation so failures stay attributable to that Attempt.

| Consumer | Constraint |
| --- | --- |
| Provider preparation/transport | Returns a sealed capture with observed termination and correlation, or a typed failure; HTTP success alone is not a model candidate. |
| Provider interpretation | Returns validated output ranges and exact call envelopes, or a typed rejection. It cannot look up the catalog, validate descriptors, admit Actions, grant permission, choose retries or finish a Turn. |
| Bash execution | Returns termination, capture completeness and sealed readers; process exit alone establishes neither complete capture nor descendant cleanup. |
| Edit execution | Returns checked copyback, failure before mutation, or failure or uncertainty after mutation may have begun ([Exact Edit](#exact-edit)). |

Local ownership supplies Operation/Attempt provenance, so provider IDs and payload fields cannot retarget evidence.
Valid Retry-After observations never become retry authority; HTTP dates stay absolute deadlines through body transfer, and delta-seconds count from failure settlement.
At settlement core takes the later of normal backoff, the greatest valid delta and the greatest valid date, using checked arithmetic, then adds positive jitter of 1 through one quarter of the Attempt's backoff in milliseconds, saturating at the maximum deadline.
An unrepresentable delta is ignored without suppressing backoff or a valid date.
Core checks the current unresolved Attempt and stop facts at settlement; stale delivery has no semantic effect but its owner still cleans up.
Transport and tools cannot resend or relaunch an Operation behind core's retry accounting.

### Validating and importing output

Sealing stops producer writes and fixes extent and integrity, establishing stability and not protocol validity or publication authority.
One shared serial workspace parses complete sealed output sequentially, with no validation worker selected without measured need.
Items are ranges into the sealed source plus one sequential metadata file, never resident collections or per-item files.
Reasoning text is saved once as private parts; the neutral form and bags are the canonical replay source.

Complete envelope validation and call classification precede incremental atomic import, and a late failure cannot publish partial success.
Partial capture, a failed seal or terminal disagreement allows only typed failure handling, never promoting fragments as complete output.
Caller content enters as a sealed source at its first semantic reference with length, digest, type and stable bytes verified; there is no public content-publication operation or staged Content Reference, and Content References exist only at commit.
Captures waiting for the workspace keep their execution custody without another payload queue, and interruption or rejection fences publication before cleanup.

### Commit boundaries and crash recovery

Recovery uses committed facts only; temporary artifacts, diagnostics and caller-supplied evidence cannot establish an outcome or permission to execute.
Only the committing owner publishes semantic consequences, and Attempt admission hands one-shot launch authority, not canonical-state ownership, to the execution owner.
After custody loss recovery uses committed uncertainty even if launch never happened.
These rules cover process crashes; [Store durability](store.md#store-durability) states OS-crash and power-loss behavior, and a completed sync call promises nothing about storage hardware.

| Boundary | Commit meaning and retained owner | Next consumer / recovery |
| --- | --- | --- |
| Validation rejects or transaction rolls back | No mutation or dispatch authority survives; committed facts stay authoritative. | Later requests proceed; storage faults follow shutdown below. |
| Configuration or message admission commits, reply lost | Core owns the original answer and admitted work; client connection resources confer no execution ownership. | The caller repeats the exact idempotency key and inputs. |
| Authorization commits, no Attempt | Core owns permission and eligibility; no permit or live effect exists. | Capacity selection rechecks applicability before admission. |
| Attempt commits, launch has not occurred | Core owns consumed allowance and uncertainty; only the committing invocation holds the permit and custody. | That owner may launch once or suppress launch with a known failure. A fresh process cannot tell this from lost running custody. |
| Post-commit preparation fails | Admission stays committed and cannot be refunded or redispatched; the owner keeps scratch and custody and reports a typed failure. | Core settles under failure and retry policy; a canonical save fault instead fences dispatch, and an unsaved failure recovers as admitted uncertainty. |
| Output sealed but not imported | Execution and validation owners keep evidence; core has no accepted result, and import publishes everything or nothing. | Live core validates and settles once; a fresh process ignores the lost capture. |
| Model Attempt remains uncertain | No accepted result exists, and scratch, credentials and transport status cannot change the saved meaning. | Core may admit a policy-authorized replacement with conserved allowance; duplicate cost is possible. |
| Bash/Edit Attempt remains uncertain | No durable fact proves the external outcome, including whether launch or mutation began. | Core saves an indeterminate result without replay or required inspection; the agent may investigate with fresh calls. |
| Outcome commits, resources remain live | Core's result is authoritative; local custody still owns what safe release needs. | Observers use the saved result; stop completion follows its semantic obligations, not provider or billing termination. |
| Required canonical read/save fails | The owner cannot establish new facts and there is no degraded mode; the Host fences dispatch and keeps cleanup ownership. | Effect-aware shutdown, then explicit restart after repair. Never fabricate durable failure, stop completion or occupancy release. |

Uncertainty alone requires neither User intervention nor Turn termination, and SQLite cannot transact external effects.

### Retries and timeouts

Sealed SSE `error` and `response.failed` events classify exact provider codes.
Overload, rate limits and unknown codes are temporary.
Known quota, plan, policy and model failures are permanent refusals, whether in an event or an HTTP error body at any status; the codec names each as a neutral refusal saved as `provider_quota`, `provider_plan`, `provider_policy` or `provider_model_unavailable`, with the provider's own code kept in the report.
Exact context overflow keeps its compaction path.
A clean framed close without `response.completed` is a temporary connection failure.
Malformed JSON or framing, explicit incomplete generation and contradictory completion are permanent output failures, and no failed prefix becomes accepted output.
Scheduled retries save no rejection content; exhaustion keeps only the settling Attempt's diagnostic and correlation.

An HTTP 429 whose refusal is a quota or plan code is a permanent quota refusal, not a rate limit; other 429s stay temporary.
The Responses codec reads the refusal from `error.code`, or `error.type` when there is no string code (ChatGPT's usage-limit shape); a present code always wins, even an unreadable one.
Codes and fixtures: `src/testing/fixtures/provider-errors/`.
A refusal keeps its neutral code and an optional integer `resets_at`; bad reset metadata stays absent without making the refusal retryable, and provider prose is never copied into the diagnostic.
A Turn saved before refusal and sign-in codes became neutral keeps its old code, which now reads as an unknown failure: it shows its code, no trouble band and no reset time, and the Store does not fence it.

A terminal model failure, an overflow compaction cannot help and retry exhaustion also keep the settling Attempt's **report**, the provider's own `code: message`.
The report is bounded display text, shown beside a reason and next step from `failure_class`; classification, retries and continuation never read it.
It is the failed Turn's own columns, a code and a message each cut at 256 bytes on a scalar with its own cut flag and no cut mark saved; a Turn's content is only a completed Turn's answer.

Temporary failures retry within the frozen-request allowance; permanent errors, unfixable authentication (including a model 401 after the Operation's one forced refresh), canonical storage and deterministic continuation failures never blind-retry.
Overflow never compacts repeatedly when that cannot fit the input.
Local admission and preparation time is not provider inactivity, but waiting for a connection or the peer's stream limit consumes it.
Used allowance is persisted as the Attempt ordinal with eligibility and the Unix second the state began, and restart, configuration and compaction cannot reset it or rewrite saved results.
Provider timeout ends local waiting, not remote processing, and Host policies load at startup with no live reload.

### Bash lifecycle and capture

The lifecycle is monotone across preparation, natural exit, timeout, stop, shutdown and capture failure.
Its physical facts stay independent of each other and of semantic settlement: process exit never abbreviates reaping, group absence, pipe capture, custody release or result commit.

#### Preparing a command

After Attempt admission, a shared preparation workspace creates the output captures and decodes the arguments into an in-memory command of at most 122,880 bytes (120 KiB), run as `bash -c <command> bash`.
A longer command settles before launch as `spawn_failed` and is never truncated or put in a file.
The bound stays under Linux's 128 KiB per-argument limit (NUL included) and leaves 8 KiB for path, environment and pointers.
If the OS still refuses with `E2BIG`, the Action settles as `spawn_failed` naming the command and environment sizes and the variable count.
Launch uses `posix_spawn` with the child leading a new session and process group with no controlling terminal, an empty signal mask and default signal actions, so a prompt opening `/dev/tty` fails at once instead of stopping in a terminal's background and inherited ignored signals never reach the tool.
Whether Bash execs the final command in place depends on the installed Bash and is never required, since the direct child, its group and every lifecycle fact are the same; when it does, a final command ended by a signal reports `Signal: N` instead of exit 128+N.
Permission and capacity waits consume no Bash execution time.

Optional `stdin` is a string or null, empty unless set.
A string supplies its exact decoded bytes through a private unlinked scratch file opened read-only as fd 0, so there is no stdin pipe, feeder or EPIPE handling; invalid UTF-8 and other types reject without coercion.
Input is never inserted into `cmd`, argv or the environment, is bounded by the same 122,880 bytes (oversize settles `spawn_failed` before launch), is ordinary private Action content rather than a credential transport, and never reaches diagnostics.
The execution keeps the writer and its scratch charge until original-group retirement, and reclamation truncates before releasing the charge, so a descendant outside the group cannot hold uncharged storage.

A saved `timed_out` result reports the effective budget, keeps its output excerpt and directs the model to inspect partial effects before retrying, because an interrupted search cannot establish absence.
This guidance changes neither deadline policy nor automatic-replay rules.

##### Bash environment

Bash runs in the environment of the `rui` client that last brought the Session work, never the Host's.
Every Message exchange carries the sender's environment ahead of its record ([wire framing](inspection.md)), minus `RUI_` names, which the Host also strips.
An environment over 64 KiB is refused before connecting and the capture stays recoverable; the Host refuses a missing or malformed one before admission.
A creation with `parent`, like `start_agent`, snapshots the parent's Host-memory environment through `child_environment.zig` and installs it only after the real creation COMMIT and before the Store releases its lock (D169, D176, D178); replays and refusals install nothing.
The environment never enters the Store, caller request records, digests, logs or diagnostics, and `rui request recover` sends the recovering process's environment.

The Host keeps one environment per Session in a [capped register](resources.md#resident-memory-invariant) (`src/SessionEnvironments.zig`).
The Store calls the intake back after a fresh Message commits and before it releases its lock, so the later Store admission wins and replays install nothing.
Every Message a client sends is offered as a person's, including one an agent sends from its Bash with `rui session send`; `message_agent` and `start_agent` deliveries carry none, never displace one and fill none.
The register keeps the highest rank, so its value depends only on what the Store admitted, not on which intake worker ran first, and the Turn's first Bash already sees its environment.
Lock order is the Store lock, then the register's leaf mutex; execution takes only the register's, and the register neither allocates nor frees under it.
Launch copies the environment before launch authority, and failure to allocate settles `spawn_failed` before launch.
`environment.childBlock` puts this `rui`'s directory first on `PATH` once and sets `RUI_ADDRESS`, `RUI_STORE` and `RUI_SENDER_HANDLE`; a directory containing `:` cannot be one entry, so Bash then finds only the environment's own commands.

With no environment for the Session, after a Host restart or after the register replaced it, Bash gets the OS system `PATH` and the Host's `HOME` when absolute, both read once at Host start (`path_helper` order on macOS, a fixed list on Linux or when unreadable).
The next Message from a person or peer fills the Session again.
No login shell runs and no rc file is read.

#### Facts tracked independently

Terminal child status, signaling authority, original-group absence, each pipe's terminal reason and semantic Resolution are independent facts, and none proves another.
A signaling failure does not retain custody or fence admission once group absence is established.
The anchored original process group is the cancellation scope; descendants that make another group or session are outside it.
Expiry begins retirement, but `timed_out` is saved only after trustworthy retirement and capture, and custody loss before settlement recovers as indeterminate, not timeout.

On macOS a group of only exited, unreaped processes can return `EPERM` from group signaling, indistinguishable from permission denial at that syscall.
A Tool Result exists only after the child is reaped and a read-only probe sees the group absent (`ESRCH`), and a probe `EPERM` keeps the group present until the cleanup watchdog fences.
So a group-signal `EPERM` behind a saved result had no live targets and the result carries no retirement note; other signal failures remain a visible warning, and unconfirmed retirement never produces a result.
macOS `waitid` can expose a wider exit value than `waitpid` retains, so its low byte is taken at the native boundary before the two observations are compared.

The first termination transition fixes the 100 ms grace and cleanup watchdog, and repeated stop, failure or shutdown requests never extend either.
Pipe I/O reports intent and never chooses termination time or grace.

#### Retiring the original process group

Observe the direct child without reaping, TERM the original group, wait 100 ms, KILL that group and any live direct child, retire signaling authority, reap the child exactly once, then establish group absence with read-only probes.
When the direct child has exited and one listing finds no other group member, the grace ends early and KILL follows ([#2085](https://github.com/DivyanshGolyan/rui/issues/2085)); a listing that misses a forking member only shortens the grace, and a failed listing keeps it.

#### Finishing output capture

After group absence, snapshot each open pipe's queued bytes once, drain exactly that finite tail through the shared scratch budget, then verify EOF or record incomplete capture.
If the watchdog expires before absence is confirmed, make the same finite-tail transition regardless of reap or probe progress.
This stops an escaped productive writer from consuming scratch forever, but capture cutoff is not proof of retirement, and the original group remains the portable containment boundary.

#### Releasing custody

Release custody only after the child is reaped, signaling is retired, group absence is established and each pipe is closed with a recorded terminal reason (EOF, finite-tail incomplete or capture failure), with delivery references gone and scratch released or transferred.
Unconfirmed state stays ineligible for release and slot reuse, and a committed Resolution stays usable meanwhile.

#### When cleanup cannot finish

If retirement cannot be established before the watchdog, fence Bash admission and retain unreusable custody rather than fabricate completion.
A failed cleanup pass is not progress: retry at low frequency while retaining the Store lease and custody until the same owner establishes release.

Timeout and retry values live in the [resource table](resources.md#resources-storage-and-diagnostics).

### Example: a crash between launch and saved result

A crash after Attempt commit but before the result commits leaves an admitted Attempt without a saved result; committed facts cannot tell launch, run or exit apart, so Bash receives an indeterminate result and is never automatically replayed.
After the result commits, it is authoritative even if cleanup is unfinished.

## Required evidence

### Execution, retries and permission

#### Settlement and recovery scenarios

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Per-Action client stop: saved replay, ownership refusal, existing Resolution, suppressed final input | `background_action_integration.py --stop-only`, TypeScript request tests | SQLite and native Host cases; MySQL cases run with the configured engine. Mutations must break target, replay, final Resolution and stop-wins assertions. |
| Settlement scenarios | `check`, `check-full` | A fixture marker detects duplicate execution |
| Background final delivery: at most once across Host death, stop wins (including an attached parent's owed stop), promotion keeps its credit, a waiting call runs once deadlines end the holders | `python3 tests/formal/check.py` (TLC over `tests/formal/background_delivery/BackgroundDelivery.tla`); the `verify-background-delivery` skill maps model steps to code | Bounded: one Session, two Actions, one credit, one Host death. #1550 as drafted breaks stop wins through an unsettled owed stop (expected violation until fixed) |
| Owner invariants and settlement commit order | `execution` unit tests | Stable checkpoints only |
| [Bash launched, result not committed](#commit-boundaries-and-crash-recovery); canonical settlement cannot publish a result | `bash-recovery-integration`, `canonical-failure-integration` | Uncertain Bash is never replayed |
| One sibling settles while another is unresolved | `dispatch_integration.py` | Edit sibling: none located |
| [Retries and timeouts](#retries-and-timeouts) | retry unit tests, `bash_owner_integration.py` | Deterministic clock and entropy; retries may duplicate billing. Bash 5 min default: none located |
| HTTP 429 quota, refusals at any status, rate limits; SSE failure classification, clean close; SSE framing | `dispatch_integration.py http-quota`, `stream-failures`, `sse-framing` | Synthetic provider only; no live provider evidence |

##### Runnable Bash caller acceptance audit

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Saved Bash result and cleanup recover after a Host crash | `bash-walkthrough` | Not live provider, power loss or a crash during an active Attempt |

#### Bash lifecycle scenarios

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Literal stdin and exact Action input through restart and recovery without replay; approval renders supplied input and denial launches nothing | `bash_integration.py`, `bash_recovery_integration.py`, `human_cli_integration.py persistent-permission` | No stdin pipe, no Store-format change |
| Expired Bash budget: budget, partial output and retry guidance | `bash_owner_integration.py` | Successful commands omit timeout guidance |
| Stop during descriptor decoding launches nothing | none located | None |
| Group retirement, detached writer, unavailable cleanup facts, capture failure, stop and shutdown retiring charged input | `bash_lifecycle_integration.py`, owner unit tests | macOS `EPERM`; capture ends finitely without claiming retirement; fence only while facts stay unconfirmed |
| Cross-scenario matrix: splits, cutoff and status | parser and exit-status unit tests | Native Linux and macOS; cross-compilation does not qualify `WNOWAIT` |
| [Bash environment](#bash-environment): first Bash sees the sending terminal's environment led by this `rui`, without Host variables or `RUI_` names; a later terminal switches it; peer deliveries never displace it; every order of offers keeps the highest rank; oversize or malformed environments are refused | `bash_environment_integration.py`, Store and register unit tests | Linux; the macOS system `PATH`, live terminals and the fallback after a Host restart are lane or unit evidence only |
| Evidence layers | `test-logic`, `bash-owner-integration`, `bash-lifecycle-integration` | No reruns to pass |
| [Frozen catalog and permission mode](#authorizing-exact-actions); exact `bash`/`none` CLI and `["bash"]`/`[]` wire arrays; removed Edit and duplicate spellings reject | `human_cli_integration.py`, `dispatch_integration.py` | Public arrays and private SQLite masks remain distinct representations |

### Exact Edit

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Exact Edit](#exact-edit) ranges, copyback, failures | none located | Edit execution is unimplemented |
