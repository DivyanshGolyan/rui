# Model requests and provider context

Code and tests own model requests, continuation and compaction; this file keeps only decisions, platform facts and rules no check enforces yet.

### Model requests, continuation and compaction

#### Operations and frozen requests

An **Operation** is one model request or Action; its optional **Resolution** is its immutable final result, and the Operation ID names both.
Accepted output, call rejection and Action Resolution become visible at their acceptance positions, not the producing Operation's admission position.
Replacement Attempts may differ in JSON spelling.
The caller may change adapter rules between Attempts, so identical requests across such a change are not promised.
Such a change never mutates saved settings, binding, output contract, effect authorization or retry accounting, and never permits unsupported continuation.
Credentials, endpoints and transport stay late-bound.

MCP results:

- Bash's confirmed local stop stays cancelled even when settlement races it.
- An oversized or truncated answer keeps its raw JSON prefix as text, never interpreted as image parts, so it may contain base64.

A named MCP server uses either HTTP (HTTPS, or plain HTTP to a loopback host) or one local stdio child shared by the Host.
Stdio requires `server/discover` for MCP `2026-07-28`; there is no legacy fallback.
On a child crash, the Host reaps the old child and settles its outstanding requests before restarting it.
A live configuration edit can start a replacement while the previous connection finishes calls. The Host switches new calls after the replacement lists successfully. Disabling or removing the server withdraws its tools across Sessions.
A complete final page received before exit can update the catalog; interrupted pagination leaves the saved catalog intact.
Stopping a partially written call retires the connection. A definite reply already received takes precedence over stop, and Rui never replays an uncertain call.

#### Agent identity and peer composition

The address in each request derives from the originating Operation, so replacement Attempts, compaction and Host restart agree, and it stays apart from user instructions.
The address is not a PID, slot, Workspace or provider identifier and grants no authority.
Shared guidance tells the model to link Sessions as `[label](rui-session:EXACT_ID)` only with exact same-Store IDs known from Rui tools or context.
Shared instructions do not teach reaching other Sessions: the `start_agent` and `message_agent` descriptions are the one place it is explained.
No identity tool, alternate CLI-path variable or bundled skill is required.

`rui session start` and `rui session send` serve people and scripts; from a Session's Bash they send unsigned whatever `RUI_ADDRESS`, `RUI_STORE` or `RUI_SENDER_HANDLE` hold.
The sender handle is private identity evidence, never model context or permission authority.
The receiver uses the existing input boundaries; there is no inbox, callback or resident waiter for a future reply.

Clients cannot use `rui.core/` keys, so an owed stop's key is always free.
A Permission Decision addressed to an ancestor may name the child's Action only after that ancestor received its forwarded request.

Peer composition supports one Host, which owns one Store.
There is no cross-Host authentication, RPC, foreign Store read or claimed-sender mode.
An ID is admission, not execution.
Iterated stops are not group cancellation.

#### Retaining accepted output

Persist neither the raw item, a second replay copy nor a serialized request body; the Host-local [history memo](#history-memo) is the only other copy of request bytes.
Private reasoning, encrypted material, signatures and compaction items stay opaque to generic content reads.
Identifying an unfamiliar discriminator may need an explicitly authorized private capture.
Existing failures are not retroactively populated with classification or correlation.

#### Choosing and validating compacted context

**Model Context** is an optional selected Compaction Base followed by one complete ordered suffix of canonical host input and accepted Operation results.
A **Compaction Base** is the derived role of an accepted compaction result selected within a later Operation's view; its producing Operation's admission position is the covered frontier.
Ownership identifies the boundary, so there is no input list, coverage record, durable copied request body, checkpoint row or history of failed Attempts.
Provider caches and previous-response IDs are optional only when their loss permits local reconstruction.

A Session with compaction instructions writes its own Compaction Base (#1650): the compaction Operation sends those instructions and keeps the model's text reply as the summary.
The writer is derived, not stored: from the base Operation's settings revision, and from the import item that wrote the Operation, since an imported compaction carries the source's summary as plain text (#2081).
A Host summary replays on any later model or connection, because it is plain text where a provider's compaction item is opaque to that provider.

User Messages have no token-admission quota and are never silently split or truncated.
There is no separate compaction-attempt limit, aggregate Turn request allowance or whole-Turn deadline.

Inspection's `context_estimate` is null unless the next call's purpose depends on it. Reaching the trigger requests compaction when the selected replay supports it.
If provider compaction cannot replay the history, Rui warns the user and checks whether an ordinary reply fits the context window with the output reservation. The reply must independently pass replay validation. If it cannot fit, the Host holds the pending Messages. A provider overflow after projection leaves the current Turn unresolved when recovery cannot compact it.
Rui never replaces provider compaction with a readable summary automatically.

On the Codex device-code route, provider compaction cannot carry tool updates, and replay after a provider base cannot introduce them. This includes a clock added on the first persistent Operation. A retained activation in the selected base lets persistent reasoning continue without another clock addition. The adapter checks the activation reason and deadline in the retained item. It never renews the deadline by inferring activation from the item kind.
No built-in instruction version is stored, so the pressure estimate cannot tell old wording after a binary upgrade.

A model change applies from the next Turn, and a running reply finishes on its model.
Rui never moves a chat to another connection by itself.
A switch costs one cache miss and needs no Store column.
There is no durable-history limit.

#### Ordered Message and Tool Result input

Image capability is an admission check, not request content, so a later fact update may change whether a retry proceeds without changing its frozen bytes; this deliberately differs from #1472's instruction to freeze policy facts.

#### Adapter historical reads

Core owns visibility, source relationships and structural coverage; the adapter owns provider interpretation, context selection and wire encoding.
Adapters get no Store connection or caller-chosen cutoff predicates, and no transaction spans adapter processing or network activity.
The Store format fixes the output item grammar, so a change to what it accepts or omits is a new format.

Recreating a Store at the same selector deliberately gives the same cache-affinity value.
A cold-prefix native comparison found immediate reuse with `session-id` but not `prompt_cache_key` alone; no 100-Session cache-hit target is claimed.
Turn-state routing follows the pinned owner-change rule rather than Rui's per-refresh credential generation.
The routing value lives only in bounded Host memory; losing it loses only stickiness because every request carries complete input.

Preparation is one shared owner across execution slots: resumable orchestration, not durable authority.
History read for a view is held as plain heap values for the view's life; retention must preserve referenced versions through required recovery.
Control publication is a hint: a lost or coalesced hint cannot delay cancellation past the next lifecycle service.
An Action Attempt loses custody without a saved outcome only after dispatch is fenced or the Host is shutting down, so uncertain Actions come only from an earlier Host.

- A request's scratch charge retires once its body is sent and the response started, since a refused stream may be resent before that.
- A compaction transfer reserves its continuation workspace in its capture before launch; failure to reserve fails the capture before transfer.
- The transport runs on its own thread; the owner decides under the transport lock without holding it across a Store call, and the transport thread never touches the Store.
- Writes are synchronous, so a stalled disk pauses every stream: the accepted trade for no writer thread and no queued capture bytes.
- When a stream finishes the owner seals the capture and settles in the same turn; a control cancels it and releases custody in the same turn.

The [provider-wire probe](../../research/README.md#provider-wire-contract) supports this shape, not production qualification.

##### History memo

The memo is derived, never durable and never read by recovery.
A memo hit skips only re-reading and revalidating covered entries; every request still checks its Attempt, settings, the complete accepted-output population and base selection.
Memo bytes have their own bound instead of a shared scratch charge, because shared scratch is the Host's observable owned-work total and returns to zero at idle.

##### Prefix seal

The provider caches by prefix, so a Host that encodes the same history differently after an upgrade or bug would lose a Session's cache without any sign.
Each Session stores one 88-byte prefix seal: the anchor and admission position of the sealing view, the span length, its SHA-256, and a SHA-256 of the provider, dialect and model that encoded it.
A memo copy is this Host's own earlier encoding and is not rehashed.
A rebuilt span at least twice the sealed length replaces the seal, so writes are logarithmic per anchor.
A seal of another anchor or another model is replaced; one of a later view, as when an earlier Operation is retried, neither binds nor is replaced.
The seal covers only the history span, so a legitimate settings change never reads as drift.

##### Effort inside the history

Refusal settlement invalidates the prefix seal, so an earlier memo cannot reintroduce the rejected item.

##### Tools inside the history

The first Operation after the span's start or a base's anchor declares its whole tool set, since the base covers earlier declarations.
OpenAI ignores provider-run tools inside the history ([live check](../../research/responses-tools-probe/README.md)), so toggling one costs that one request the cache.
Schema 65 added the Operation offer reference, backfilled so historical requests stay exact; a name already missing does not return unless asked again.

#### Codex wire binding

`parallel_tool_calls` is always `true` because the Host decodes, dispatches and replays several calls in call order.
A fact that differs by model belongs in `src/model_catalog.zig`.
These fields sit before the history span, so changing them under `/1` leaves seals and memos valid.
These are source-parity settings, not live backend qualification.
`include` is explicit to avoid depending on changing defaults.
The recipe follows the first-party managed Responses builder and does not prove the live backend accepts it whole.
Request preparation never reads the Host's cwd or the caller's directory.
Static prompt text follows the running binary, so a deliberate upgrade may change built-in wording on retry.
Legacy reasoning `text` and `compaction_summary` variants are rejected pending replay evidence rather than normalized or dropped.
No cross-model continuation is qualified, and a provider rejection of saved continuation fails without retrying after deleting reasoning.
Native same-model qualification exists for exact `gpt-6-luna` on Linux x86-64 and macOS arm64; other models are unqualified.

#### Authentication and transport lifetime

The model adapter owns Codex request grammar, output interpretation, managed-route headers and authentication policy; the shared transport owns the HTTP/2 Client and sealed bytes.
Configuration and saved-result inspection need no credential.
Live provider allowance-header availability and stderr delivery are unverified.
An observation proves neither a current account nor usage availability.
A connection's reading survives requests under the same owner and clears when its owner changes.
A failed usage read leaves the last reading and its age.
Access tokens may be opaque: the pinned first-party login tests accept opaque tokens without `exp`, so mandatory `exp` would reject supported exchanges.
There is no JWT verification, JWKS/discovery or generic OAuth framework.

Providers:

- Offering the device-code route does not imply a request can succeed before sign-in.
- Divyansh chose automatic omission on November 14, 2026, answering "yes, automatic" to automatic services from sign-ins and API keys versus none until explicit setup (#1461, under #1459); this supersedes the unresolved finding in #1452.
- Upgrade replay preserves the previously observed provider selection rather than re-evaluating against new defaults or credentials.
- `codex` is one global account with no Session account binding.
- The Host's one sign-in worker serves both ChatGPT sign-ins.
- `rui auth logout chatgpt` ending both ChatGPT logins was Divyansh's choice on 2026-11-13.

Refresh rotation and local replacement are not one transaction, so a crash requires explicit login rather than retrying a possibly consumed token.
A competing Host and the authentication worker wait outside Store/Host launch locks.
Failed load, refresh or save is an explicit authentication/backend failure, with no model request or alternate backend.
Per-transfer HTTP version, connection reuse and hashed correlation are opt-in test-phase traces, never required for settlement; warnings follow the [shared optional stderr contract](diagnostics.md#shared-optional-stderr).
Cancellation requests local teardown without asserting remote termination.

#### Response-owned compaction

The Codex client has no standalone compact call, which does not prove the subscription server rejects `/responses/compact`, so V1 depends on neither that endpoint nor automatic `context_management`.
The provider refuses thresholds under 1000 and compaction runs only on large contexts, so 1000 always compacts, and `tool_choice` keeps the provider's reply from calling a function or searching.
That `/3` response is `compaction`, `message`, `compaction`, and its last compaction item alone carries the memory.
Retaining every host input without truncation follows the subscription client's retained input shape and is Rui policy awaiting live qualification; it avoids assuming the encrypted item alone replaces them.
Automatic compaction, if a protocol later enables it, must likewise produce a slice of its Operation retaining every item after the anchor, with its own capability evidence first.
Another client's message truncation, local summary or model fallback policy is not copied.

### Context, provider output and compaction

Synthetic fixtures do not qualify live provider behaviour, and no live provider vision is qualified.
Fixture endpoints prove neither account entitlement nor live qualification.
Synthetic streams are not recovered live captures; the partial-answer shape comes from the pinned first-party fixture, not executed upstream-test proof.
Only the built-in native codec is served.
The Store fences a Session pinned to a codec this Host cannot build.
Live refresh HTTP is unverified, and stop during refresh is untested.
Live compaction is unverified; the superseding shape comes from the plan-route probe, not a gate.
Live Codex journey: `python3 tests/integration/codex_live.py /absolute/path/to/rui --live --model EXACT_MODEL` is opt-in with authorized credentials and never a gate.
These checks alone do not qualify MCP image ingress or live model vision.

#### Per-call accounting and 100-agent acceptance

Planned targets, not yet measured:

- Per-call cost decomposition of a real send.
- 100 collaborating Sessions; a live task needs spending authorization.
- At most 25,000,000 bytes of Rui memory and 95% of sends in at most 1 s, including CLI helpers, with no throttling to pass.
