# Model requests and provider context

## Accepted contract

### Model requests, continuation and compaction

#### Operations and frozen requests

An **Operation** is one model request or Action; its optional **Resolution** is its immutable final result, and the Operation ID names both.
A retry is another [Attempt](execution.md#admitting-an-attempt) of the same Operation; a model request admitted against new context or settings is a new Operation.

Each model Operation owns one immutable **Model Request Manifest** binding its protocol operation, provider and exact requested model through its frozen Session settings revision, historical input view, reasoning/output limits, effective context window and output contract.
Its **Binding** (`replay_binding.Binding`) is the connection, wire dialect (from the codec) and requested model; replay, reuse and effort rules compare Bindings, not models alone.

The Operation's admission position in the Session's one committed order fixes its historical boundary.
Accepted output, call rejection and Action Resolution become visible at their acceptance positions, not the producing Operation's admission position, and visibility never bypasses pending-input applicability or exposes an incomplete Tool Result group.

Replacement Attempts retain that view and, with unchanged adapter rules, rebuild equivalent request semantics; JSON spelling may differ.
The caller may deliberately change adapter rules between Attempts, so identical requests across such a change are not promised; that never mutates saved settings, binding, output contract, effect authorization or retry accounting, and never permits unsupported continuation.
Credentials, endpoints and transport stay late-bound.

MCP results (owners: `mcp/reply.zig`, `mcp/result_text.zig`):

- An answer over 4 MiB keeps its received JSON prefix through optional scratch with a larger-than-limit note, never a claim that the whole answer was saved. A short stdio read with a correlated response prefix keeps that prefix with a connection-closed note.
- An unsent request is failed-not-run; a lost sent request is indeterminate.
  A proven JSON-RPC outcome beats HTTP status; otherwise 4xx is a definite refusal and other statuses, 5xx included, are indeterminate, without retry.
- A cut result must establish each defaultable field (`resultType`, content shape, `isError`) explicitly or close its object before defaults apply; an unread field is never invented.
- Stop before send cancels. For a fully written stdio call the Host sends cancellation by request ID and leaves unrelated calls on that connection. A stop during a partial frame retires the connection without completing the frame. For HTTP the Host closes the call's connection.
  A transmitted call with no definite reply settles indeterminate and is never replayed. Shared settlement keeps a definite MCP answer when a stop races it; Bash's confirmed local stop stays cancelled.
- An image-bearing result keeps text and validated PNG/JPEG images in content order, `isError` wording first.
  A bad image becomes a short Text diagnostic in its place without base64, and an image is never partially retained.
  Other content types (audio, resources) stay raw JSON text.
  One text budget covers all text runs including diagnostics; later valid images are still kept.
  Scratch capacity failure settles `storage_failed`.
- An oversized or truncated answer keeps its raw JSON prefix as text, uninterpreted as image parts, so it may contain base64.
- A saved Resolution replays without calling the server again.

#### Agent identity and peer composition

Every assistant-response and compaction request carries Rui-owned context holding the Session's bare six-character ID.
The adapter derives it from the originating Operation, so replacement Attempts, compaction and Host restart agree, and keeps it apart from user instructions.
The address is not a PID, slot, Workspace or provider identifier and grants no authority.
Shared guidance tells the model to link Sessions as `[label](rui-session:EXACT_ID)` only with exact same-Store IDs known from Rui tools or context.

The collaboration context supplies the Session's own address, a pointer to installed `rui --help`, the commands that read and set its own Label and the Session-link guidance.
The model names an unnamed Session once and never renames it unless asked, so a long-running coordinator keeps the name it was given.
It does not teach reaching other Sessions: the `start_agent` and `message_agent` descriptions do, so a tool's description is the one place it is explained.
Shared text files own the wording; request builders and fixtures encode their facts independently.
[Bash environment](execution.md#bash-environment) owns `RUI_ADDRESS` and `RUI_STORE`; no identity tool, alternate CLI-path variable or bundled skill is required.

Agents reach other Sessions only through `start_agent` and `message_agent`, and only those calls record a Session as a Message's sender.
`rui session start` and `rui session send` serve people and scripts; from a Session's Bash they send unsigned whatever `RUI_ADDRESS`, `RUI_STORE` or `RUI_SENDER_HANDLE` hold.
A Session may message itself.
Each Action's Bash gets an opaque Host-issued `RUI_SENDER_HANDLE` for `rui action publish` alone; a Message request carries no sender and no handle.
The Host retires it on process exit, accepted stop or Action resolution, and opening the Store retires the previous Host's handles.
The handle is private identity evidence, never model context or permission authority.

A `message_agent` or `start_agent` call saves the Message on the receiver, with the caller's ID as sender, in the transaction that settles the call.
The call's tool row carries the outcome; a refused call leaves no receiver row.
A Message a Session sent is the result of the tool call that sent it.
The adapter renders the sender as a separate leading input part: the bare ID, marked not instructions, that the answer is stored as this request's result and not delivered to the sender, and how to reply.
The receiver uses the existing input boundaries, pending-prefix selection, stop exclusions and original-result guarantees; there is no inbox, callback or resident waiter for a future reply.

A Session created with validated parent input records its creator in immutable `session.creator_ref`; an attached `start_agent` child also records its lifecycle **parent** in `session.parent_ref`, a detached one none.
Without parent input, the sender of the first admitted Message becomes creator, with no lifecycle parent ([Session provenance](sessions.md#session-provenance) owns creator identity).
The rules below follow lifecycle parent links alone:

- When a parent stops, or a Turn of it ends out of context, each attached child owes a stop (`session_stop_owed`, same transaction, keyed `rui.core/stop/<child>/<parent>/<position>`).
  Clients cannot use `rui.core/` keys, so that key is always free.
  The Host runs owed stops before any core tool call, each as the child's ordinary Session stop, which passes on to its own children and cancels its core tool calls.
- Every attached child Turn ending owes its parent an ordinary Message, waking it through normal admission (D39, D122).
  A done ending's Message is the child's saved answer itself, so nothing is copied; any other ending is a short prompt-text line (D161).
  An ending selected by a parent-caused stop (`session_stop.parent_caused`) settles quietly without a Message (D139).
  The first-hop `session_forward` row owes it (`message_delivered`); one Store command admits the Message and marks the row settled atomically, so a retry cannot deliver twice.
- An attached child's approval request and Turn ending also appear in every ancestor's Activity, naming the Session whose Action or Turn it is (D135, D180).
  Each is queued as a `session_forward` row for the direct parent in the transaction that saves it and delivered one hop per Store command, so no transaction walks the tree and retries are no-ops.
  A Permission Decision addressed to an ancestor may name the child's Action only after that ancestor received its forwarded request.

Peer composition supports one Host, which owns one Store.
A Message request carries no sender, so a forged wire request cannot claim one; there is no cross-Host authentication, RPC, foreign Store read or claimed-sender mode.

#### Retaining accepted output

Retain accepted output in provider order as immutable **Model Output Items** owned by the resolved Operation, as Rui's neutral form plus a provider bag.
The neutral form is what Rui understands: each item's kind and phase, ordered text parts with decoded text, and a call's name, call ID and arguments.
The bag keeps every other member exactly as received (IDs, status, encrypted continuation, unknown fields); each part keeps its own bag.
A field is neutral only in exactly the expected shape; anything else stays in the bag.
Item-level `created_by` is dropped at import.
Resolution, items and applicable Conversation entries commit atomically.
The codec rebuilds replay input from the neutral form and bags, writing each item canonically: the prompt cache matches what the model sees after the provider parses the request, so a rebuilt item must parse equal to the received one.
Persist neither the raw item, a second replay copy nor a serialized request body; the Host-local [history memo](#history-memo) is the only other copy of request bytes.
Private reasoning, encrypted material, signatures and compaction items stay opaque to generic content reads.

Each assistant message has its own Conversation entry at its item's stream position, naming its Operation and item ordinal.
Its public text is every `output_text` and `refusal` part back to back, saved once as one row; each part keeps only its length and replay reads parts as ranges of that row, rebuilding each message with its phase and every part.

Unknown consequential discriminators (item, content block, Action subtype, compaction variant, terminal status) produce `unsupported_provider_output` with a bounded typed rejection and request/causal provenance, and no Conversation, continuation or effects.
Raw framing, token deltas and partial or late output stay scratch, never continuation authority.

A sealed-response validation failure keeps at most 512 UTF-8 bytes of classification on the Operation's Resolution: typed reason, stage, capture byte offset and optional output index.
It copies no provider text, arguments, private continuation or arbitrary discriminator values, and an offset does not make the discarded capture retrievable; identifying an unfamiliar discriminator may need an explicitly authorized private capture.
HTTP request correlation the provider returned stays on the Operation; a scheduled retry records none, and the Attempt that settles the Operation decides it.
The settlement type separates failures with no provider answer (a code only) from answered failures (correlation required) and from validation rejections (classification also required), saved in the same Attempt-checked terminal transaction so provenance is never silently lost.
Neither is an answer, Conversation entry or continuation item, and existing failures are not retroactively populated.

#### Choosing and validating compacted context

**Model Context** is an optional selected Compaction Base followed by one complete ordered suffix of canonical host input and accepted Operation results.
A **Compaction Base** is the derived role of an accepted compaction result selected within a later Operation's view; its producing Operation's admission position is the covered frontier, and later applicable inputs form the suffix.
Ownership identifies the boundary, so there is no input list, coverage record, durable copied request body, checkpoint row or history of failed Attempts.
The [history memo](#history-memo) never selects or certifies a base, and provider caches and previous-response IDs are optional only when their loss permits local reconstruction.

User Messages have no token-admission quota and are never silently split or truncated.
The **Compaction Trigger** estimates pressure, anchored on provider usage where available; it is not a content ceiling.
Compaction covers only context already applied. At an ordinary input boundary the next assistant-response request includes pending Messages and instructions, including arrivals during compaction, even if the estimate stays above the threshold. A Turn started by a [Session retry](admission.md#retrying-a-failed-session) first responds from its saved Conversation. Later Messages stay queued through that response boundary.
Overflow recovery applies only within an active Turn; a terminal Turn's overflow does not force compaction in a new Turn.
A Session stop excludes the pending prefix, so the successor exemption never suppresses proactive checks for later work.
Context overflow reported before accepted output or effects resolves the rejected Operation without removing its applied input, and compaction continues as a new Operation, not an equal-manifest retry.
Unchanged context after an accepted base, or overflow during compaction itself, fails `ResourceExceeded` instead of repeating compaction.
There is no separate compaction-attempt limit, aggregate Turn request allowance or whole-Turn deadline.

The provider capability owns policy defaults; a Session stores only nullable overrides for `compaction_trigger` and `output_reservation` (heuristic headroom, not a provider output limit).
An omitted update preserves an override and explicit `null` (CLI `default`) resets it.
Policy resolves once before purpose selection and freezes on the admitted Operation, together with the model's effective context window, read in the same INSERT with no extra Store round.
Only absence of a catalog source selects shipped facts; an authoritative saved generation with a missing model or null window uses the unlisted estimate, and a non-null window, zero included, is preserved.
A retry keeps the original window; an overflowing compaction's settlement and successor admission derive escalation from that failed Operation's frozen window and reservation.
Later settings or capability changes never change its purpose or retry policy.

Default trigger: the connection's provider trigger, capped at 90% of the selected catalog window and at 90% of the model's listed price step (the input size above which the provider charges more).
The provider triggers, known price steps and unlisted estimate live in [product defaults](../../src/product_defaults.zig).
An explicit count above the exact model's known window is `compact_at_too_large`; an unlisted model has no known-window refusal (D166).
Inspection's `context_estimate` is null unless the next call's purpose depends on it, so when shown it reaches the trigger exactly when a call admitted now compacts, which is what the footer's `0% context left` means.

Pressure and usage:

- The Store keeps four counts (uncached input, cache read, cache write, output), all present or all absent; pressure is their saturating sum.
- Usage anchors pressure only when its frozen request had the same Binding, selected base (or none) and effective history floor as the next request; otherwise estimate retained context without it.
- A missing, invalid or duplicate count, or a cache read above input, leaves usage absent: a missing counter is not zero, and a provider total is not a count.
- Without an eligible anchor, add the built-in instruction body's length to uncovered bytes before the four-bytes-per-token estimate; anchored usage already covers it.
  No built-in version is stored, so the estimate cannot tell old wording after a binary upgrade.
- The threshold fires at equality.
- Admission reads Session facts with its selection inside the Store hold, before its transaction, and not the appended bytes: where only their count decides, it writes an assistant call whose first write guards that count, and a failed guard rolls back and admits compaction.

Select the newest accepted base in the current lineage, then validate it and the complete suffix.
Core validates lineage, completeness, content/digests and stored format; the adapter validates demonstrated wire compatibility.
Both must pass and no validity flag is stored.
Failed or unresolved compaction cannot replace a base.
Unsupported selected material fails `continuation_unavailable` without falling back to an older base.
Missing or corrupt canonical state fences the Host rather than failing one Operation.
Configuration changes never prevalidate or discard saved continuation; request preparation validates the frozen recipe.

Replay is keyed by Binding, and served-model evidence never substitutes for it.
`replay_binding.decide` maps each stored item's kind and use with its producing and the request's Binding to `exact`, `neutral` or `omit`.
A visible message or tool call on the same wire replays exactly even across models (D192); another connection or dialect replays its neutral fields with every bag withheld; reasoning and compaction replay exactly only on the same Binding, and a web search call only on the same wire.
A selected base made for another Binding is not replayable: use the visible canonical history it covered, including exchanges its floor omitted.
A Session's connection and codec are fixed today, so Bindings differ only by model until connection switching lands.
A model change applies from the next Turn, a running reply finishes on its model, and Rui never moves a chat to another connection by itself.
A switch rebuilds from visible history, costing one cache miss, changes no canonical output and needs no Store column; old-model compaction floors and successor exemptions do not apply.
If complete retained input cannot fit, fail `ResourceExceeded`; never discard pending instructions to fit or impose a durable-history limit.

#### Example: compaction coverage and availability

A compaction C covers the historical view fixed at its admission.
A Message M admitted while C runs stays pending; accepting C's result makes its base usable without widening coverage to M, and M applies in the next assistant-response request.

#### Ordered Message and Tool Result input

Preparation lowers Message and Action Resolution parts in recorded order: Text becomes input text and PNG/JPEG bytes stream unchanged through the encoder, after any recorded peer sender facts.
The frozen cutoff and history floor select whole Messages and their skills, and floors weigh a compound value by its parts.
An `agents_md` entry renders as user input text, like a skill, and floors keep it like a System Instruction ([AGENTS.md](conversation.md#agentsmd)).
Pressure counts uncovered Text bytes and, where sourced, exact-model image estimates separately; usage already covering an image is not counted again.
Only OpenAI `gpt-6-astra` and `gpt-4.1` have sourced auto-detail estimates; other routes and ambiguous sizing stay unknown, and unknown images alone never trigger compaction.

Image capability is checked against current sourced model facts on every Attempt, including retries and model switches.
A known-negative model with a retained image fails `model_image_input_unsupported` before HTTP; supported and unknown-capability models proceed, and inputs are never dropped or rewritten.
This deliberately differs from #1472's instruction to freeze policy facts: capability is an admission check, not request content, so a later fact update may change whether a retry proceeds without changing its frozen bytes.
For `gpt-6-astra`, preparation also refuses an image whose dimensions provably exceed the sourced patch limit.
A request may hold at most 1,500 selected images and 512,000,000 encoded bytes (framing and base64 included); exceeding either saves `local_ordered_input_limit` before transfer, with no retry hint.

#### Adapter historical reads

Core supplies an Operation-bound read-only view and owns visibility, source relationships and structural coverage; the adapter owns provider interpretation, context selection and wire encoding.
Only the Storage Owner touches SQLite, so adapters get no connection or caller-chosen cutoff predicates, only closed semantic variants and opaque handles, and no transaction spans adapter processing or network activity.
Generic content access cannot open private continuation.

One output item grammar judges each item once, at import, and also checks the Operation (a compaction item outside a compaction Operation, or a call inside one, is unsupported).
The Store saves each item with the replay rule the grammar judged, such as private `reasoning_text` not being replayed.
The Store format fixes the grammar, so a change to what it accepts or omits is a new format, and replay applies the saved rule without judging again.
Replay verifies every part and bag against its digest and fences the Store on any missing or misfit part or bag.

For managed Codex, one opaque cache-affinity value derives from the Store selector and exact Session reference, not from an Operation, Attempt or configuration revision.
The codec sends its lowercase hex as `session-id` on every transfer, including continuations, retries and fresh-Host reconstruction, plus `originator: rui`.
Different references or selectors give separate values with no raw name or path in headers; recreating a Store at the same selector deliberately gives the same value.
A cold-prefix native comparison found immediate reuse with `session-id` but not `prompt_cache_key` alone; no 100-Session cache-hit target is claimed.

The Host keeps per-Turn sticky routing for every provider, following the pinned Codex client ([client contract](https://github.com/openai/codex/blob/968835997714baaff199cfed5f89a2c65d8ca77d/codex-rs/core/src/client.rs#L256-L283)) without asking which provider it serves.
The codec names the header (`x-codex-turn-state` for `openai-responses/1`); the first value in a successful response to a Turn's request is sent unchanged on every later request of that Turn and no other.
Later values, any value on an interim or error response, and an empty, non-printable-ASCII or over-4,096-byte value are ignored without failing the transfer.
It belongs to the owner that received it (a ChatGPT sign-in's account and FedRAMP binding, or the one owner of a key or of no credential).
Refresh keeps the binding; observing another owner clears that provider's cached Turns and advances its routing epoch, matching the pinned owner-change rule rather than Rui's per-refresh credential generation.
A transfer delivers the value under its provider and launch epoch, so a late reply cannot repopulate the table after an owner change, even if the account returns.
It lives only in bounded Host memory; losing it loses only stickiness because every request carries complete input.

Preparation is one shared owner at most across execution slots: resumable orchestration, not durable authority.
History is read in batches held as plain heap values for the view's life, because history below admission never changes; retention must preserve referenced versions through required recovery.

Preparation advances under byte and item allowances (scanned and emitted bytes both count, even when replay discards a field), then returns to the **lifecycle-service boundary**, which reconciles accepted controls, advances Bash and services due cleanup.
Every execution turn gives preparation one bounded step, so large scans and many small items yield and no history monopolizes orchestration.
Restart derives work from canonical Store facts and removes owned scratch before admission or refuses startup.

Control publication is a hint: the Store advances an in-memory control generation after each accepted control commits, and the lifecycle owner reconciles whenever it moved, so a lost or coalesced hint cannot suppress or delay cancellation past the next service.
An Action Attempt loses custody without a saved outcome only after dispatch is fenced or the Host is shutting down, so uncertain Actions come only from an earlier Host.
Before transport handoff the owner rechecks superseding controls: stop or shutdown cancels preparation, closes readers and prevents launch.
Canonical read faults fence dispatch; other read, encode, write or seal failures settle the Attempt under existing policy.
Unconfirmed scratch reclamation keeps custody and blocks unsafe reuse.

Preparation writes the complete request into charged scratch before transport can consume it, streaming large strings, opaque objects and unknown open fields.
Source integrity, output completion and scratch sealing must succeed before the atomic transport handoff, and no partial failure exposes an incomplete request.

Model transport is Rui's own HTTP/2 client in `src/http/` on pinned nghttp2 and OpenSSL, a separate build module that imports nothing from Rui.
TLS settings and trust loading shared with the Store's Postgres and MySQL wire live in `src/tls_client/`, so the Store does not depend on HTTP/2.
Each Attempt owns its stream, sealed request file and capture; a connection, TLS session or stream has no semantic authority, and concurrent Attempts to one origin share a lazily opened pool.

- HTTPS offers ALPN `h2` and `http/1.1`, and the protocol is chosen only after the peer is trusted, so an untrusted peer reports `untrusted_peer` first; a peer that selects `http/1.1` or nothing is spoken to in HTTP/1.1, one exchange per connection at a time.
  Loopback `http://` starts with h2c by prior knowledge; a peer that answers the preface with an HTTP/1 status line is remembered as HTTP/1.1 for its origin, and the streams that waited for that connection, none of them sent, go out over HTTP/1.1.
- A sent HTTP/1.1 request is never resent, and an HTTP/1.1 connection is reused only when the response was framed by length or chunks, did not ask to close, followed the whole request, and left no byte behind; a cancelled exchange closes its connection.
- The one automatic resend is a stream the server proved unprocessed (REFUSED_STREAM, or above a GOAWAY's last stream id); any other failure goes to the Attempt transport-failure owner.
- Requests send `accept-encoding: identity` because nothing decodes content codings; a final head naming another coding ends the stream `encoded_response`.
- Request bodies are read from the sealed file and response bytes go straight to the capture file, charged to shared scratch, with the stream window reopened only after the write returns, so Rui holds no pending capture queue.
  A request's scratch charge retires once its body is sent and the response started, since a refused stream may be resent before that.
- A compaction transfer reserves a bounded continuation workspace in its capture from the same scratch allowance before launch; failure to reserve fails the capture before transfer.
- The transport runs on its own thread so streams, PINGs and flow control keep moving while the execution owner waits on a Store round.
  The owner makes every decision as a short call under the transport lock, never holding it across a Store call, and the transport thread never touches the Store.
  Writes are synchronous, so a stalled disk pauses every stream until it returns: the accepted trade for no writer thread and no queued capture bytes.
- When a stream finishes the owner seals the capture in the same turn and settles from the sealed bytes; a control cancels it and releases custody in the same turn.

The [provider-wire probe](../../research/README.md#provider-wire-contract) supports this shape, not production qualification.

##### History memo

A request's `input` history is one contiguous span, a pure function of the Session's history below the Operation's admission position, the selected anchor and the requested Binding; history below an admission position never changes.
For views of only single-Text Message and Action Resolution inputs, a sealed request's span bytes are copied into a derived, non-durable scratch file per Session with their 64-bit Wyhash digest, appending only past a span the memo itself supplied.
The copy is part of preparation and yields in chunks under the byte allowance; a preparation stopped or failed during it keeps no memo.
Process memory keeps only a fixed-size index entry (Session, Binding, anchor, positions, the codec's carry, the keys the producing view read its history by, span length and digest).
When the next request selects the same Binding and anchor and its view contains the producing position, preparation reads the file into the request in bounded chunks, requires the recorded length, hashes as it goes and encodes only later entries; the copy counts only once the whole span matches its digest, and the request is byte-identical to a full rebuild.
Views with compound Message or Action Resolution input bypass the memo, rebuild their parts and still verify the prefix seal.

The span is append-only: request N+1 begins with request N's span, and whatever depends on being last comes at or after `history_end`.
The shell resumes the codec's whole state from the last carry before every history element, so a memo copy continues exactly as a rebuild does.

`anthropic-messages/1` is Anthropic's Messages API, a served codec no provider pins yet.
Its `compacts` is false, so a compaction Operation is never admitted to it and an overflow ends its Turn `ResourceExceeded`; it requires `max_tokens`, from the catalog or 32000.
Its stream needs the codec's `normalize` step, since a content block arrives as many deltas; a violation or `error` event inside an open block discards the partial fragments and is classified as between blocks, and a stream ending inside one is `provider_connection_closed` (temporary).

Any other case (no memo, another anchor or Binding, an older frozen view such as a retry of an earlier Operation, restart, eviction, a damaged file) rebuilds the span from the Store, which stays the only authority.
Losing a memo never fails an Operation or fences the Host.
The memo is derived, never durable and never read by recovery.
A memo hit skips only re-reading and revalidating covered entries, which happened when a request first encoded them; every request still checks its Attempt, settings, the complete accepted-output population and base selection.
At most one memo exists per unit of Active Capacity and 1 GiB of memo bytes in total, replacing the least recently used Session; a larger span is not kept.
Memo bytes have their own bound instead of a shared scratch charge, because shared scratch accounting is the Host's observable owned-work total and returns to zero at idle.
Eviction and Host stop delete the file, and startup removes any a crash left.

##### Prefix seal

The provider caches by prefix, so a Host that encodes the same history differently after an upgrade or bug would lose a Session's cache without any sign.
Each Session stores one 56-byte prefix seal: the anchor and admission position of the view whose fully rebuilt span it records, the span length and its SHA-256.
A full rebuild under the same Binding and anchor, from a view containing the sealing view, must begin with exactly the sealed bytes; the seal's Binding derives from the existing Operation, so another Binding's seal does not change the encoding.
After the request seals, preparation hashes the span from it in chunks, handing each to the memo being written; a mismatch, or a shorter span, replaces the seal with the whole rebuilt span, writes one optional stderr diagnostic and lets the request proceed.
The seal flags a lost cache and never blocks a Session; a memo copy is this Host's own earlier encoding and is not rehashed.
A rebuilt span at least twice the sealed length replaces the seal, so writes are logarithmic per anchor and the seal covers at least half the span.
A seal of another anchor is replaced; one of a later view, as when an earlier Operation is retried, neither binds nor is replaced.
The write is its own Attempt-checked transaction recording a deterministic encoding, so a request never sent still leaves a valid seal.
It covers only the history span, not the settings and instructions before it, so a legitimate settings change never reads as drift.

##### Effort inside the history

A Session pins its codec at creation; new Sessions pin `openai-responses/2`, and one on `/1` keeps it and its exact bytes.
Under `/1` the top-level `reasoning.effort` is the Operation's frozen effort, so an effort change costs the provider cache.
Under `/2` it is the effort the Session's first Operation for the requested Binding froze, and later changes ride inside the history.
`/3` is `/2` for an endpoint that refuses the `configuration_update` input item: as under `/1`, no request writes an effort update and no provider error is an effort-change refusal.
No provider pins it yet.
A rebuilt history preserves effort boundaries only from Operations on the requested Binding, since other Bindings' efforts may be unsupported by this model.

The history view yields an Operation element at each earlier same-Binding Operation's admission position, and the codec restores its effort only when it differs from replay carry.
Admission saves the current request's actual emission decision against that same replay recipe (newest base, compatibility, effective floor, anchor) and the frozen first-Binding top, and the unrefused request emits exactly that decision rather than a new comparison.
Historical boundaries and refused retries are representation restorations, preserving pinned bytes and memo/rebuild parity even on the first successor after compaction.
A compaction base covers the Operation elements before its anchor, so carry restarts at the frozen top and an unchanged admitted effort may need a non-refusable restoration after it.
Every Operation is placed whatever its outcome; effort may start unspecified and later acquire a value, but admission refuses a boundary back to unspecified.

An unambiguous provider error can refuse only a saved emitted update that changes the previous same-Binding admitted effective effort.
A restoration of an unchanged choice, a configure cycle ending at the unchanged wire effort, a top-level request, a repeated refusal and an ambiguous error are ordinary provider failures.
An eligible refusal appends a `session_changed` row with the bounded provider report and a foreign key to the exact Operation and source, atomically with its retry or exhaustion transition; it creates no compensating revision and never edits the Operation's admission snapshot.
Refusal settlement invalidates the prefix seal, so an earlier memo cannot reintroduce the rejected item.

Configure owns configured-choice identity: each immutable revision freezes its source, inheriting it for labels, no-ops and effective-snapshot copies and establishing a new one for a real model or effort choice.
A refusal maps its source revision to the Operation's frozen previous override (null included) and request fallback to its independently frozen previous effective effort, without searching older, possibly unadmitted choices; `operation_effort` owns these projections.

##### Tools inside the history

Under `openai-responses/2` and `/3` function tools are declared inside the history too, so adding, rewording or removing one keeps the provider cache (D53-D55, D75).
After each Operation element the view declares, as `{"type":"additional_tools","role":"developer","tools":[…]}`, the tools that Operation's frozen set holds and the previous Operation's lacks; a reworded tool is a new record and is declared again.
The first Operation after the span's start or a base's anchor declares its whole set, since the base covers earlier declarations.
A removed tool stays declared, and a call to it gets the result `This tool was removed.`
The top-level `tools` holds only provider-run tools (web search), which OpenAI ignores inside the history ([live check](../../research/responses-tools-probe/README.md)), so toggling one costs that one request the cache.
Under `/1` the top-level `tools` holds the whole set.

MCP tool lists (D110): the Host lists every configured server at startup and re-lists on ask.
A named server uses either loopback HTTP or one Host-owned local stdio child. The child starts with the configured executable, arguments, directory and environment, and serves lists, subscriptions and calls across Sessions.
Stdio probes `server/discover` for MCP `2026-07-28` before sending requests. An incompatible probe gives a startup diagnostic for that server and keeps its last saved tools.
The Host waits for the failed child to be reaped and its outstanding lists, subscriptions and calls to release their tickets before starting a replacement on monotonic backoff. A replacement probes, re-lists and re-subscribes through the existing owners. Host shutdown closes input and reaps the child.
One owner on the execution loop keeps at most one list per server in flight, folds asks that arrive mid-list into one more list, and publishes only a complete list in one Store step. A retained final stdio page can complete the list after child exit. An interrupted page sequence keeps the previous catalog.
A failed list keeps the previous tools and retries with backoff (1 second doubling to 5 minutes); an unreachable server keeps its saved tools until a retry lists it, and startup publishes every first list with the others' saved tools in one merge.
A positive `ttlMs` re-lists after the smallest page ttl (at least one minute, plus jitter) on the monotonic awake clock; anything else sets no timer, and nothing persists across restarts.
One `subscriptions/listen` stream per server asks for `toolsListChanged`, and each acknowledgment or `notifications/tools/list_changed` asks a re-list through the same owner.
A server that refuses the subscription is not asked again until a client's `tools_reload` or `find_tools` reload asks it or its list recovers.
Streams never count as a list in flight.
The model's `find_tools` with `reload` true asks every configured server through the same owner as `tools_reload`, settles at once without waiting on a list, and finds new tools on a later call.

The merge is deterministic and independent of list order, and the Host never refuses to start or publish over MCP tool names or counts.
Each server keeps its last complete list and every publish merges all of them.
A name a server lists twice leaves both out.
Among the tools the 1024-record limit keeps (built-ins, then servers in configured order), a built-in keeps its name and an MCP tool whose name is offered more than once is offered as `<server>__<name>`.
A prefixed name over 64 bytes or still clashing leaves its tool out, logged with its reason.
Calls send the listed name (`remote_name`) while the model and Sessions see only the offered one, and Operations keep their frozen offer.

The Session's configured and loaded tool sets hold caller **intent**, snapshotted per configuration revision and written only by configure and `find_tools`; Host tool changes never write intent or create revisions.
`store/domain/tool_offer.zig` owns the one projection from intent and the Host's saved tool set: permitted MCP names resolve to today's identity, unavailable names disappear and built-ins keep their saved identity.
Configured names stay a ceiling, including for a K1-narrowed child, so a new Host tool with an unpermitted name is never granted automatically.
An unavailable name returns only while still intended, and an explicit equal-valued narrowing is authoritative whatever its command-key spelling.
Admission freezes the projected loaded offer in `model_operation.tool_set_id`, atomically; retries, declarations, settlement and MCP dispatch use that offer, never a new projection.
`find_tools` searches the same projection and keeps previously loaded names that are temporarily unavailable without loading unavailable names never selected.
Schema 65 added the Operation offer reference, backfilled so historical requests stay exact; existing Session sets became intent as-is, so a name already missing does not return unless asked again.

#### Codex wire binding

Every request sets `text.verbosity` to `low` and `parallel_tool_calls` to `true` for every model, since the Host decodes, dispatches and replays several calls in call order.
A codec never branches on a model name ([provider_locality.py](../../tests/ci/provider_locality.py) fails CI when it does); a fact that differs by model belongs in `src/model_catalog.zig`.
The field sits before the history span, so changing it under `/1` leaves seals and memos valid.
These are source-parity settings, not live backend qualification.

The [pinned evidence](../../research/README.md#provider-wire-contract) selects ChatGPT Codex `POST /backend-api/codex/responses` with `store:false`, `stream:true` and explicit `include:["reasoning.encrypted_content"]` (explicit to avoid depending on changing defaults).
The manifest freezes the requested model string and behavior-affecting settings, and the full local input is rebuilt, so neither `previous_response_id` nor a provider conversation is needed.
A non-null frozen effort renders as `"reasoning":{"effort":"VALUE"}`; null omits the whole field, never sending `none`, `null` or `{}`.
A replacement Attempt reconstructs the originating Operation's effort even if the Session or catalog changed, and a provider rejection is that Operation's visible failure with no effort downgrade or model substitution.
The baseline instruction renders once, as top-level `instructions` under `/1` and the first `developer` input message under `/2` and `/3`.
This follows the first-party managed Responses builder and does not prove the live backend accepts the whole recipe.

The baseline message adds Rui's coding-agent role, the immutable Workspace from the Operation's historical settings and the exact requested model's built-in guidance to the saved baseline.
Workspace renders as a JSON string literal labeled as path data, so a newline in a directory name stays escaped path content.
This context never changes saved instructions or adds Conversation entries, and replay reads neither the Host's cwd nor the caller's directory.
Static prompt text follows the running binary, so a deliberate upgrade may change built-in wording on retry.
The model catalog selects built-in guidance for exactly six case-sensitive IDs (`gpt-6-luna`, `gpt-6.1-terra`, `gpt-6.1-sol`, `gpt-6-astra`, `gpt-6.2-sol`, `gpt-6.2-astra`) independent of provider; other IDs get the shared frame with no specialized body, and similar spellings, namespaces and aliases never borrow guidance.
[Source provenance](../../src/model_instructions/README.md) records the pinned Codex literals and Rui's compatibility edits.

Accept completed items in provider output order, not delta arrival order, and require successful `response.completed` before settlement.
The managed route can send an empty `response.completed.output` after completed items, which discards nothing; a nonempty terminal output must match every streamed item in order, kind, ID and exact raw bytes, except reasoning and compaction items, which the provider re-encrypts for `completed` and so agree only by order, kind and ID, keeping the streamed copy.
Response ID, correlation, terminal status, usage and reported model stay evidence on the Operation, never replay input.
Null `usage` or `model` means absent evidence; other malformed or duplicate consumed fields reject.

SSE decoding is independent of chunk boundaries and joins each event's `data` with exactly one LF, dispatching only at a blank line, so JSON fragments are never concatenated without it.
Empty or malformed data, pending data at EOF, contradictory completion and late output reject; `[DONE]` counts only after successful completion.
Other non-completion events (such as `response.metadata` and future kinds) are validated for envelope and `type`, then ignored with no authority; unknown `response.output_item.*` events reject.

Replay rebuilds each item from its neutral form and bags, keeping absence versus null and every unknown field inside open records; IDs and statuses are input-supported, not response-only.
- `reasoning`: `reasoning_text` content stays in canonical output as private evidence but is never replayed, following the [pinned first-party serializer](https://github.com/openai/codex/blob/968835997714baaff199cfed5f89a2c65d8ca77d/codex-rs/protocol/src/models.rs#L1611-L1618).
  An empty `summary` does not justify dropping the item; absent or empty `encrypted_content` fails `continuation_unavailable` for this binding.
- Assistant `message`: `commentary`, `partial_answer` or `final_answer` phase is kept when present and never fabricated.
- `compaction`: exact nonempty `encrypted_content`, private.

Legacy reasoning `text` and `compaction_summary` variants are rejected pending replay evidence rather than normalized or dropped.
Consequential variants close before acceptance: item/content type, role, phase, status, annotation variant, Action control.
V1 accepts only its text/function catalog and one provider-hosted tool, web search; `caller:program`, asynchronous execution, a nonempty namespace or encrypted arguments reject as `unsupported_provider_output`, and preserving an unknown open field never authorizes an effect.
A `web_search_call` records a search the provider already ran: no Action, kept whole in its bag and replayed so the next request sees what the model searched.
Provider metadata cannot fabricate host-owned tool records, permissions, instruction updates or completed work, so `cell_id`, `executed_tool_calls` and `tool_calls_complete` inside `internal_chat_message_metadata_passthrough` reject; other open metadata is kept privately with provenance.

Requested and served identity are separate facts.
Retain the exact requested string plus any served-model header and body model, each with its source; missing evidence stays absent and differences are evidence, never rejection, though malformed metadata and conflicting duplicates of one header reject.
Compatibility requires the same requested binding and replay format with retained local material; aliases are never resolved by stripping dates or matching families.
No cross-model continuation is qualified, and a provider rejection of saved continuation fails explicitly without retrying after deleting reasoning.
Native same-model qualification exists for exact `gpt-6-luna` on Linux x86-64 and macOS arm64; other models are unqualified.

#### Authentication and transport lifetime

The model adapter owns Codex request grammar, output interpretation, managed-route headers and authentication policy; the shared transport owns the HTTP/2 Client, sealed bytes and caller-selected response-header observations.
Core stores no credentials; the Host schedules acquisition and holds an opaque lease through the final launch check.
Resume uses the persisted provider binding, never fixture or provider substitution.
Configuration and saved-result inspection need no credential.

Allowance observation: a managed native response's six numeric primary/secondary used-percent, window-minutes and reset-at headers are captured from one final head (interim heads and trailers change nothing), and the hidden foreground option `--observe-allowance` (default off) only adds a bounded stderr line after completion.
Missing, malformed or conflicting fields stay unavailable without refusing the stream, the account stays unconfirmed, and the observation proves neither a current account nor usage availability.
The Host keeps the latest readable observation per served connection name in memory only (`ConnectionUsage`, `host_info` `usage`).
A reading belongs to the owner epoch its request started under, so another account's first request drops it and a late reply of an older epoch is never kept, even if that account returns (CM-71).
A signed-out connection keeps its reading until another request starts, since `host_info` reads no credentials.
Headers arrive only with a model call, so a reading would outlive a window ChatGPT reset or another client used since; a `host_info` read therefore asks, at most once a minute, for a fresh reading of each device-code connection whose reading is missing or a minute old (`usage_fetch.zig`, `UsageAsks.zig`, USG-1 to USG-7).
The execution thread sends `GET …/backend-api/wham/usage` (the source the Codex app reads) on that connection's listing slot, which a device-code sign-in leaves free because it lists no models, with the same credential and owner binding a Turn uses; its main limit becomes the same two windows, admitted by the same epoch rule. A failed read leaves the last reading and its age.
Each ChatGPT connection also names its signed-in account: the email in the ID token of the credential its request or usage read leased, carried on that request's usage observation and kept with the reading under the same epoch rule (`ConnectionUsage.fact`, `host_info` `account`, ACC-1 and ACC-2). A reading and its account are one fact, so a new owner shows neither until its own observation and Settings never shows one account's usage under another's email. A token naming no email, or one with a space, quote, backslash or non-ASCII byte, leaves `account` null; nothing reads a credential file to answer `host_info`.

Token claims decoded from a trusted-TLS-peer token are routing metadata, not verified identity, and refresh preserves the account binding.
Access tokens may be opaque or compact (a compact one needs a valid consumed `exp`): the pinned first-party login tests accept opaque tokens without `exp`, so mandatory `exp` would reject supported exchanges.
Account IDs are opaque strings, not UUIDs.
There is no JWT verification, JWKS/discovery or generic OAuth framework.

Providers:

- An explicit `providers` object selects exactly the providers a new Host serves (`providers={}` none).
  When omitted, every new-Host entry uses automatic selection: device-code sign-in (`codex`) even while signed out, browser sign-in (`chatgpt`) with a usable local credential and OpenAI (`openai`) with a usable local key; offering the device-code route does not imply a request can succeed before sign-in.
  Divyansh chose automatic omission on November 14, 2026, answering "yes, automatic" to automatic services from sign-ins and API keys versus none until explicit setup (#1461, under #1459); this supersedes the unresolved finding in #1452, whose merge did not itself approve the policy.
- A saved `host set` of `providers.NAME...`, or `unset` of an automatically served one, on a document with no `providers` first saves the automatic set so the edit changes only that provider; `--set` on `host start` is unchanged.
  Upgrade replay preserves the previously observed selection rather than re-evaluating against new defaults or credentials.
- `codex` is the device-code ChatGPT sign-in in an owner-only `~/.config/rui/codex.json` (or `RUI_CODEX_CREDENTIAL_FILE`), one global account, with no Session account binding or Codex CLI credential fallback.
  Credential files and their lock reject symlinks, wrong ownership and permissive modes; symlinks above the directory are followed, as macOS's `/var` needs.
- `openai` reads one key at startup (`~/.config/rui/openai.key` or `RUI_OPENAI_KEY_FILE`) and sends it as `authorization: Bearer` only to `https://api.openai.com/v1/responses` and its sibling `/v1/models`, or to the configured `providers.openai.endpoint` for an OpenAI-compatible `https://` endpoint with a host and no credentials or fragment, with no ChatGPT account header.
  It uses the same Responses codec and catalog as Codex.
  A missing or unreadable key fails startup; a 401 is final (`provider_api_key_rejected`) with no refresh or resend, and the Host keeps the key it started with.
- `chatgpt` serves a ChatGPT plan sign-in in the same credential format and custody (`~/.config/rui/chatgpt.json`, `RUI_CHATGPT_CREDENTIAL_FILE`), its account being the ID token's `sub`.
  It speaks `openai-responses/3`, sends the access token only to `https://api.openai.com/v1/responses` and `/v1/models` with no account or FedRAMP header, has route `chatgpt_plan` and accepts structured output.
  Its token must carry `exp` and refreshes within 300 seconds of expiry, never on the eight-day opaque clock; a 401 forces one refresh over the plan's token wire.
  The Host's one sign-in worker serves both ChatGPT sign-ins.
- Browser sign-in (`src/chatgpt_plan_login.zig`) also accepts a pasted callback address, so a machine whose browser cannot reach the loopback listener can still sign in.
  A returning sign-in reuses the saved issued client id and refuses an answer for another client.
  Either ChatGPT sign-in fills- `rui auth logout chatgpt` ends both ChatGPT logins, each whether or not the other could be ended (Divyansh chose this on 2026-11-13).
- `rui auth login chatgpt --connection NAME` signs in one named account into the connection's own record, leaving built-in sign-ins and the default provider alone.
  A record serves one way in, so the other kind is refused until its logout ends it.
  A browser record revokes its refresh token (retrying server failures); a device-code record has no revocation Rui sends and is only marked locally.
  Both publish `signed_out`- `subscription_sharing_usage_limit_exceeded` and `subscription_sharing_usage_unavailable` are quota refusals, never retried.

Refresh:

- The credential owner serializes mutations across Hosts and login processes, and login advances a generation.
  A compact token with `exp` refreshes within 300 seconds of expiry, otherwise eight days after the last successful exchange.
- Under one stable exclusive lock: durably replace `ready` with `refresh_pending`, exchange remotely, verify the same account ID and FedRAMP routing claim, then durably install the replacement; a changed claim leaves the record pending and requires explicit login.
- The exchange runs on Rui's HTTP/2 client, which counts a request as sent once its HEADERS frame is packed, before any byte reaches the socket, so a partial or failed send is never taken as unsent.
  A preparation failure or an end before that point (URL, resolution, connection, TLS or verification failure, a non-HTTP/2 peer, connect or total timeout) restores `ready` at the same generation, and a later acquisition can refresh.
  Every failure after packing, including timeouts, lost connections, interrupted waits and received rejection bodies, leaves the record pending.
- Remote rotation and local replacement are not one transaction, so a claimant crash releases the lock but leaves `refresh_pending` and requires explicit login rather than retrying a possibly consumed token.
  A competing Host waits outside Store/Host launch locks and then reads the committed generation.
- Every failure only a new sign-in resolves saves a code under `failure_class.sign_in_prefix`, so core reads it as a sign-in without knowing the source; unknown bodies stay the generic authentication failure, and no response text enters these codes.
- Files replace atomically through a synced same-directory temporary; abandoned temporaries are never authority.
  Waiting work selects the latest generation, and launched work keeps copied headers until its stream ends.

One Host-wide authentication worker builds each Lease in final storage and wipes it before another acquisition or shutdown; file and network waits stay outside Store/Host launch locks.
Failed load, refresh or save is an explicit authentication/backend failure, with no model request or alternate backend.
The worker's descriptors can coexist with Bash spawn and clients, so startup budgets them independently of the serial execution transition.
Per-transfer HTTP version, connection reuse and hashed correlation are opt-in test-phase traces, never required for settlement; warnings follow the [shared optional stderr contract](diagnostics.md#shared-optional-stderr), and diagnostic loss has no canonical authority.

Credential preparation grants no extra model dispatch, with one exception: a stale managed token.
When the endpoint answers a managed Attempt with HTTP 401, the Store first claims the Operation's single forced refresh, which needs an absent claim and an open replacement allowance, and the Attempt stays uncertain while it holds the claim.
The worker then refreshes only while the committed generation still equals the rejected lease's:

- A committed refresh settles the Attempt `provider_http_401` with the provider's correlation and makes one replacement due immediately within the allowance, with no backoff or jitter.
- If another Host or a login already advanced the generation, the Attempt fails as answered with no refresh and no replacement.
- A refresh failure saves its own code (such as `provider_sign_in_required`) and sends no replacement.

A second 401, a stop, a crash after the claim or restart recovery never refreshes the same Operation again.
Other statuses, transport authentication failures and unmanaged endpoints keep the ordinary failure policy.
Cancellation requests local teardown without asserting remote termination.

#### Response-owned compaction

V1 follows the current Codex client's evidenced route: a compaction Operation appends a request-only `{"type":"compaction_trigger"}` to its frozen complete context and uses ordinary Responses streaming.
The trigger derives from the manifest's protocol operation and is never a Conversation entry or output item.
That client has no standalone compact call, which does not prove the subscription server rejects `/responses/compact`, so V1 depends on neither that endpoint nor automatic `context_management`.
Under `/3`, for an endpoint that refuses the trigger item, a compaction request appends no item and ends with top-level `"tool_choice":"none","context_management":[{"type":"compaction","compact_threshold":1000}]` after the history span, leaving span and carry unchanged.
The provider refuses thresholds under 1000 and compaction runs only on large contexts, so 1000 always compacts, and `tool_choice` keeps the provider's reply from calling a function or searching.
That response is `compaction`, `message`, `compaction` and its last compaction item alone carries the memory; only `chatgpt` pins `/3`.

Explicit compaction requires a completed response with at least one nonempty supported compaction item, and the last one is the new base.
A later compaction item supersedes everything before it, and the first supersedes nothing.
Superseded items are never stored, so one owner decides what replays: the Store receives exactly one compaction item and every later reader (anchor, replay, feed row, drop-unit accounting, memo) reads that one.
The kept output is stored once on that Operation: the whole response with one compaction item, else the last compaction item through the end of the response.
The anchor is the Operation ID and that item's ordinal within the output.

The replacement recipe is the covered original host User/System Instruction inputs in order, then the slice from that item through the end of the same output, then the complete later suffix.
Retained host inputs are existing canonical references recovered through the source recipe, earlier bases included, never copies or a stored request body.
That follows the subscription client's retained user/developer input shape; retaining every host input without truncation is Rui policy awaiting live qualification, and it avoids assuming the encrypted item alone replaces them.
If retained inputs cannot fit, fail explicitly.

A compaction Operation produces no tool execution or Conversation projection, and an unexpected Action rejects the candidate.
Its admission position fixes the covered frontier, prior base and already-applied inputs included; acceptance decides only when the base becomes available.
Pending messages and later instruction updates stay outside the frontier and appear once afterward.
Call/result pairs stay intact when selecting the frontier, and missing or unknown compaction variants, truncated output and failed compaction cannot advance it.
Automatic compaction, if a protocol later enables it, must likewise produce a slice of its Operation retaining every item after the anchor, with its own capability evidence first.
Another client's message truncation, local summary or model fallback policy is not copied.

## Required evidence

#### Allowance observer

`test-native -Dtest-filter=allowance` covers the observer.
The fixture is synthetic; actual provider header availability and stderr delivery are unverified.

### Asynchronous peer collaboration

These rows target the accepted [peer composition](#agent-identity-and-peer-composition) and [non-interactive CLI](cli.md#cli-modes-and-commands).
Extend existing owners and gates, keeping capture, original-result, control, delivery and cleanup coverage.

#### Native behavior and failure cases

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Self-address, help pointer and label command; peer start and reply taught only by tool descriptions; separate sender, local-result and how-to-reply facts; Host-recorded sender | `peer_integration.py`, `human_cli_integration.py` | Scripted provider proves workflow and rendered facts, not model compliance. Native Linux x86-64 and macOS arm64. Compaction and replacement Attempt identity: none located |
| A `message_agent` report carries the call's sender; plain answers are saved results with no implicit delivery | `peer_integration.py` | No sender is inferred for human or script sends, including from a Session's Bash |
| Peer page identities and TUI labels share the full six-character ID | `activity_integration.py`, `session_view.zig` | No label allocation or abbreviation collision machinery |
| Exact `--session ID` grammar; six CSPRNG Crockford characters allocated under unique insertion; `session start` allocates and admits its first Message atomically | `peer_integration.py`, `store/tests/`, `server.zig` | Noncanonical references are never coerced or prefix-matched. Forced draws exercise the collision branch. An ID is admission, not execution |
| Message and instruction stdin preserve NUL, UTF-8 and trailing newlines | `peer_integration.py`, `admission_integration.sh` | Linux/synthetic evidence is separate from physical Mac qualification |
| Action-issued handle for `rui action publish`; exit, stop and restart retire authority | `'APV-8 stopped and retired senders reject new values'` | Single Host only |
| 60 s mutation reply inactivity, shared with transfers | `ResponseTiming.zig`, TS `unit.test.ts` | Intake independence, held credit, peer burst and native stall: none located |
| Peer selection progress and Host stop | `host-stop-integration` | Peer input: none located. Iterated stops are not group cancellation |

#### Per-call accounting and 100-agent acceptance

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Per-call cost decomposition of a real send | planned | None |
| 100 collaborating Sessions | planned | A live task needs spending authorization |
| ≤25,000,000 bytes Rui memory and 95% of sends in ≤1 s | planned | Includes CLI helpers. No throttling to pass |

### Context, provider output and compaction

#### Historical inputs and settings

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Frozen request inputs](#operations-and-frozen-requests) | `'selection freezes its'`, `'request preparation'` | Sizes are qualification workloads |
| [Built-in model instructions](#codex-wire-binding) | `model_catalog.zig`, `model_adapter.zig`, `turn_policy.zig`, `store/tests/compaction.zig`, `dispatch_integration.py`, `measurement-check` | Omitting built-in bytes must fail the intended pressure assertion. No live provider acceptance or quality claim |
| [Reasoning effort](conversation.md#selecting-current-settings), listed-model admission and unlisted-model passthrough | `'reasoning effort checks listed models'`, `'unlisted effort passes configure preset Message creation'` | Listed unsupported efforts and null stay refused. No live backend qualification |
| Effort update refusal (D77, D137, D218) | `codecs/responses.zig`, `model_adapter.zig`, `store/tests/`, `store/sqlite_tests/`, TS feed `'a refused effort change'` | Format-65 migration tests run on SQLite and, when a live server is configured, MySQL. No live-provider refusal qualification |

#### Provider validation and output ownership

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Requested and reported model identity](#codex-wire-binding); [answer and tool-call acceptance](execution.md#accepting-an-answer-or-tool-calls); [refusal preservation](#codex-wire-binding) | `output_decode.zig`, `model_adapter.zig`, `dispatch-integration` | Synthetic streams, not recovered live captures. The partial-answer shape comes from the pinned first-party fixture, not executed upstream-test proof |
| [Saved call lines](execution.md#accepting-an-answer-or-tool-calls) | `store/tests/`, `session_work.zig`, `overview_view.zig`, `tool_presentation.zig` | 200-byte MCP lines survive every read path; Bash and Labels remain 100 bytes |
| [Usage counts](#choosing-and-validating-compacted-context) | `"responses usage maps onto Rui's four counts"` | No live cached-token report |
| [Session codec binding](store.md#store-format-and-upgrades) | `'a Session pinned to a codec this Host cannot build fences its settings'` | No second served provider yet |
| [MCP image results](#operations-and-frozen-requests) and image model admission | `tool_result.zig`, `result_layout.zig`, `image_intake.zig`, `server_mcp_tests.zig`, `model_adapter.zig`, `read_image_integration.py mcp-mixed` | Reverting mutations must fail the relevant checks. No live provider vision is qualified |
| Additive Responses image encoding under `/1`, `/2` and `/3` | `test_image_input_fixtures.py`, `codecs_tests.zig`, `responses.zig`, `request_encoding.zig` | Six full-request goldens pin each codec's regular and compaction bytes. These checks alone do not qualify MCP image ingress or live model vision |
| [Message text stored once](#retaining-accepted-output); [prefix seal](#prefix-seal) | `'replay fences part damage that keeps every digest'`, `'prefix seal'` in `model_adapter.zig` and `prefix_seal.zig` | A memo hit reads no part text, so it checks nothing. No upgrade between real Host versions |
| [Codec encode contract](execution.md#effect-interfaces-and-evidence) and the append-only history span | `'request preparation'` goldens, `"request N+1 begins with request N's history span"`, `'CM-45 input boundary transitions cover each version and carry state'` | Only the built-in native codec |
| `provider_codec_failed` | `server_execution.zig`, `model_adapter.zig` | `provider_codec_unavailable` is not reachable: the Store fences a Session pinned to a codec this Host cannot build |
| [Codec request headers, classify and interpret contracts](execution.md#effect-interfaces-and-evidence) | `model_adapter.zig`, `providers.zig`, `output_decode.zig`, `transport_policy.zig`, `failure_class.zig`, `codex-h2-integration` | An oracle over 153 accepted and 369 rejected streams proved parity with the deleted `provider_output.zig` validation. Codec headers count toward h2's 16 fields. Only the built-in native codec |
| [Reasoning text is private evidence, not replay input](#codex-wire-binding) | `'every replayed output item parses equal to the item the provider sent'`, `'without its private reasoning text'` | Synthetic saved items. Not live backend acceptance evidence |
| Empty selected answers complete with no result text | `'completed empty assistant answers'`, `dispatch_integration.py empty-answers` | Missing-final, duplicate-final, malformed and incomplete controls remain required |
| [Codex per-Turn sticky routing](#adapter-historical-reads) | `'turn state observation'`, `'owner changes invalidate paused Turns'`, `codex-integration` | Synthetic h2c fixture; its credential cannot switch accounts, so owner transitions are value tests. Not live routing evidence |
| Codex credentials, H2 and cache affinity | `codex-integration`, `codex-credential-integration`, `codex-h2-integration`, `'refresh transport'`, `'sent or uncertain refresh'` | Synthetic. H2 needs `h2==4.3.0` ([requirements.txt](../../tests/integration/requirements.txt)) and is not in `check-full`. Live refresh HTTP is unverified |
| [One forced refresh after a managed model 401](#authentication-and-transport-lifetime) | `'a refresh claim'`, `'a forced refresh runs only'`, `codex-integration` | The fixture republishes synthetic tokens, not remote refresh HTTP. Cross-Host generation exclusion is a unit test; crash recovery is Store reopen, not a Host-process cut. Stop during refresh is untested |
| [Codex request envelope](#codex-wire-binding) and supported-model compaction defaults | `codex-integration`, `codex-h2-integration`, `'supported model compaction'` | Synthetic bodies. Unknown IDs retain no inferred trigger and no parallel calls. No live backend qualification |
| Live Codex journey | `python3 tests/integration/codex_live.py /absolute/path/to/rui --live --model EXACT_MODEL` | Opt-in with authorized credentials. Never a gate |
| Compaction on context overflow; [superseded compaction prefix](#response-owned-compaction) | `'compaction overflow'`, `dispatch-integration`, `output_decode.zig` | Synthetic. Live compaction: none located; the superseding shape is from the plan-route probe, not a gate |
| [Release-supported model IDs](cli.md#supported-model-ids) and [runtime model catalog](cli.md#supported-model-ids) | `human_cli_integration.py compiled-models`, `store/tests/` `runtime catalog` cases on SQLite and MySQL, `codex_h2_cases.py saved_catalog_run` | Fixture endpoints do not prove account entitlement or live qualification. The Store round-budget test pins one catalog-read round and one added configuration-admission round |
