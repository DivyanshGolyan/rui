# Admission and Session configuration

## Admission and public requests

### Names, references, IDs and idempotency keys

| Term | Meaning |
| --- | --- |
| Name | Caller-chosen stable text within a documented scope. Not an editable display label: changing a name can select different work. |
| Reference | Complete value that addresses an object. |
| ID | Host-assigned identity of a durable object. |
| Idempotency key | Identifies a submission across retries so its original committed answer can be recovered. It does not promise exactly-once external effects. |
| Label | Optional, freely editable, non-identifying text set through configuration and replayed under the same key rules as other settings. One non-blank line of 1–100 UTF-8 bytes, enforced by the Label tests in `src/store/tests/`; a read never refuses a stored Label. Never an address or model input; selects no work; two Sessions may share one. |

### Naming and configuring a Session

Owners: `src/store/domain/configuration.zig` and `src/required_settings.zig`.

There is no caller-named Session ID, prefix, checksum or alias, and possessing or guessing an ID grants no access.
Unknown or noncanonical references are rejected, never normalized, and create nothing.

Configure, creating Messages, `start_agent` and connect-time presets share one plain camelCase agent spec.
An absent member keeps the current value on update and resolves on creation; a direct value sets; explicit null requests the Host default for `effort` and `compactAt` and clears other nullable settings.
Every JSON object in `outputSchema` is a schema, never a content reference.
Only a lane root may carry `appTools`; a child is refused ([App lane](sessions.md#app-lane)).
Configuration identity hashes the parsed, compacted schema, not the request's whitespace or string-escape spelling.

Creation requires a nonempty model; the Host resolves other omitted settings, and an explicit empty tools list means no tools.
A Host serving several connections has no default, so creation must name one (D133, D221).
A built-in connection name is accepted even when this Host does not serve it; any other unserved name is `connection_unserved`.
A creation lacking a model, a Workspace (standalone) or an undefaultable connection is refused once as `missing_settings`, listing each missing one in the order model, workspace, connection ([#937](https://github.com/DivyanshGolyan/rui/issues/937)); the Store saves the list so a replay returns it.
A Skills reload carrying any setting, preset or `require_model` is refused `settings_on_reload`.

A connection's `models.allow` limits model selection on fresh configuration and Message admission.
The Host refuses a disallowed selected model as `model_not_allowed`, including a model on an inherited connection or an already-bound Session.
A committed answer replays unchanged after the Host policy changes.
Existing configuration validation, including missing required settings and an invalid Workspace, takes precedence over `model_not_allowed`; a preset supplies its model before this validation.

A standalone creation carries the caller's Workspace even without Bash; a child inherits its parent's.
Workspace is immutable after creation.
Creation commits Session, baseline, Workspace bookkeeping, access scope and request answer atomically.
The creation answer saves a `configuration` object; same-key replay returns it unchanged after later revisions or restart.

The creation spec may carry personal saved effort and Permission Mode in `preferences`, separate from explicit settings.
They apply only to omitted settings and only when valid: an unsupported saved effort, or a saved permission that widens parent authority, falls back to the Host default.
Explicit settings, including null effort, are validated as given and never fall back to a saved value.
Preferences are create-only; an update carrying them is refused.

Addressed configure preserves omitted settings.
The model may change within the connection (D192); the connection may change to another served connection of the same wire format, so a person can move a chat to another account (#2362).
A model change is an ordinary revision with a `session_changed` row for `model`; `compactAt` must fit the new window (D229, D137).

A different connection must be one a Session may be created on and must speak the Session's own codec.
The wire format includes its version: a browser ChatGPT sign-in (`openai-responses/3`) and a device-code one (`/2`) do not switch to each other.
The target must also run every provider-owned tool the Session holds (`provider_tool_missing`).
`connection_unserved` and `connection_wire_differs` reject the whole update with no revision; nothing falls back to another connection.
An accepted switch is an ordinary revision with a `session_changed` row for `provider`.
Replay keys opaque provider state on the connection, so another account's private state is never reused.
On a connection switch, a default-derived `compactAt` uses the destination connection and model default; an explicit `compactAt` stays unchanged, even when it equals the old default, and an explicit reset restores default behavior.
To use another wire format, create a new Session: V1 has no fork, history transfer or cross-provider handoff.

A creating spec may name `parent`, a Session ID relation, never a revisioned setting (D178).
The child inherits the parent's Workspace and connection and may only narrow its tool names and Permission Mode, through the same admission owner as `start_agent` (D122, D140).
Naming connection or Workspace (even equal values), a wider tool set, or bypass under an asking parent is refused naming the field; nothing is silently intersected.
A missing parent or one with archive intent is `unknown_session`; an update naming `parent` is `parent_on_update`.
For an omitted child `compactAt` the Host uses the inherited connection, not the personal saved one.
`parent` joins the creation request digest only when present, so earlier digests and the Store format are unchanged.
A native configure creation admits no task Message.

A creation-only `preset` seeds configure from a connect-time spec; resolved answers bind the resolved configuration for replay (D22).
A preset lookup or update rejection instead binds the original request, including the preset name, and replays that rejection even if the Host can later resolve the preset.

An accepted fresh configuration records a revision even for equal values; matching replay records none.
Configuration enqueues no message.
Incomplete initialization and messages to unknown Sessions reject without partial Sessions.
Message admission validates the command and immutable content without provider I/O; acceptance guarantees valid canonical Conversation input if later selected.
No separate creation, reservation, attachment or must-be-new operation is selected.

A Message's `require_model` refuses a creating Message without a model, and an addressed one while its provider is unserved; low-level `session start` and scripted Messages without it stay available.
Enforced by its tests in `src/store/tests/`, `src/wire_request.zig` and `src/client.zig`.

### Retrying a failed Session

The work read offers retry for the latest Turn when it ended in a model failure, the Conversation contains an applied Message, and the Host serves the Session’s selected provider.
A failure at the [ordered-input limit](model-io.md#ordered-message-and-tool-result-input) makes that Conversation ineligible.
The Session must have settled its outstanding work, including background Actions.
The failed Turn and its offer appear in the same read.
A caller submits the Session reference, that offer and a fresh idempotency key.
The Host first resolves replay of the key; in the same transaction that admits fresh work, it checks that the offered failure is still eligible.
Only one admission can consume the offer, including across Host restart.

A Stop, Archive, newer Turn or already queued input can invalidate the offer.
A configuration edit alone can leave it usable.
A refusal is a saved command answer.
The caller reads fresh work to find the current offer.

### Recovering a submission after a lost reply

A **core idempotency key** binds one state-changing caller command to its complete canonical inputs and original committed admission answer (acceptance or definite rejection).
Message acceptance identifies one immutable queue admission, not necessarily a Turn; the [processing boundary](conversation.md#conversation-entries-and-pending-messages) binds its result once, and messages processed in one Turn share it.

Every state-changing command requires a key; `src/command_spec.zig` lists them.
Reads and waits keep no command identity.

Once committed, inputs, admission-time selection and the original answer never change; a retry recovers that decision rather than selecting new work, across intervening work and crashes.
This does not authorize replaying uncertain effects, which keep their Operation/Attempt authority.

All callers share one Store-wide key domain.
The key, target, operation kind, complete canonical inputs and original answer bind atomically with the mutation.
Target and kind are bound inputs, not lookup scope; changing either or the inputs conflicts.
Recovery requires authorization; a key grants no access.

Core takes an exact UTF-8 string of at most 128 bytes, does not interpret UUID syntax, and treats an empty string as an identity, not a request to generate one.
Core enforces bindings, not uniqueness: separate clients choosing the same string share an identity, and a retry cannot be told apart from a new command with the same key and inputs (V1 accepts UUIDv4's probabilistic uniqueness).
Every new command needs a fresh key, even with equal inputs.

Matching admission answers are recovered before current conditions are checked; changed inputs conflict without replacement.
A retried configuration cannot revert later settings; a retried message recovers the same admission, never enqueues again, changes an established binding or revives excluded input.
A rejection before Session initialization stays rejected afterward.

Typed results distinguish committed acceptance or rejection, proven key conflict, and failure to establish a trustworthy answer.
Invocation or storage failure, unusable envelopes and failed commits never claim a saved answer.
Acknowledgment follows durable commit, without provider dispatch or waiting for the final answer.

Observation by key returns absent (no authoritative answer recorded), the original rejection, or the original acceptance with current progress.
Progress never rewrites the answer, and the original admission stays `accepted` even when later work fails or is cancelled.
The Host derives a Message's `state`; clients never derive a lifecycle from metadata, and a terminal Message result takes precedence over Session work.
`binding` stays present after work ends, so it is no running-state signal.
New observation metadata needs a typed contract (`src/client.zig`), not unknown-field passthrough.

Direct clients durably retain the destination Store, operation, exact key and captured inputs before transmission; retries reuse that record, never a new token, and an uncertain reply is recovered by identity, not by guessing from content.
The capture's fsync cut is Linux-only and is not power-loss durability.
Immutable retained content references may replace inline payloads; mutable paths or digests alone cannot.
A record from another wire version is refused with the incompatibility named and left for a compatible build.
Capture, recovery and the descriptor bound are owned by [CLI capture and recovery](cli.md#caller-capture-and-recovery).

The Client decodes the mutation replies into typed facts; an invalid or mismatched reply is an unconfirmed invocation, never a durable rejection or proof of noncommit, and the recovery key is retained.
Omittable consequential fields accept a typed value when present, never explicit null: null is not absence and cannot bypass invocation/answer exclusivity or operation applicability.
Unknown extension values are syntax-validated and discarded, never outcome authority.

**Unchanged observations.**
`observe-command`, `activity-page` and the Current profile of `inspect-session` accept an optional `since` hint; a malformed one is refused `invalid_since`.
A repeat read can answer `delta:"not_modified"` with only version, type, key and token; otherwise a full observation carries the generation captured before its reads.
Tokens are hints, not revisions or durable state: foreign, future, uncovered or pre-restart tokens get a full observation, and editing one can mislead only its caller.

Store owns both tiers.
The shared change-ring recorder expands each written Session through saved `parent_ref` (at most four upward edges from at most four touched Sessions, else the conservative all-changed fallback), never for a standalone agent's starter.
A failed expansion forgets coverage and falls back to ordinary Store fencing, never an unchanged answer.

Activity pages in `retrying` or `pending` state grant no token, because a retry deadline can change the footer without a commit, including when the wall clock steps back.
Unread, pinned and backward pages grant none either.
Current is excluded: its Host-global execution custody and scratch counters change without a commit, so it always returns `delta:"full",since:null`.
`request inspect` always asks for full facts and never exposes the token.

Authoritative intents, retry bindings and content needed for original-answer recovery are retained without expiration in V1, including after terminal completion; storage exhaustion cannot silently discard them.
Recovery assumes committed history survives: database rollback, Store replacement or loss of one owner's history is not ordinary crash recovery, and detectable missing or corrupt authoritative state is never treated as fresh work.
Controls use the same saved-key protocol; their owners keep command-specific validation, target selection and completion semantics.
A fresh key requests a fresh decision against current state and does not override an already-settled target.
