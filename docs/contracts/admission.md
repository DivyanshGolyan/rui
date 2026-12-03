# Admission and Session configuration

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Admission and public requests

#### Names, references, IDs and idempotency keys

| Term | Meaning |
| --- | --- |
| Name | Caller-chosen stable text within a documented scope. Not an editable display label: changing a name can select different work. |
| Reference | Complete value that addresses an object. A Session reference is its exact six-character ID. |
| ID | Host-assigned identity of a durable object. |
| Idempotency key | Identifies a submission across retries so its original committed answer can be recovered. It does not promise exactly-once external effects. |
| Label | Optional, freely editable, non-identifying text, set through configuration: one non-blank line of 1–100 UTF-8 bytes, validated at the door; a read shows a stored Label as one tidy line and never refuses it. Never an address, never model input, selects no work; two Sessions may share one. |

#### Naming and configuring a Session

Owners: `src/store/domain/configuration.zig`, `src/required_settings.zig`, `switchRejection`.

The Store allocates a Session ID in the creating configuration transaction.
There is no caller-named creation, prefix, abbreviation, checksum or alias, and possessing or guessing an ID grants no access.
Unknown or noncanonical references (including old UUID and NUL-bearing ones) are rejected, never normalized, and create nothing.

Configure, creating Messages, `start_agent` and connect-time presets share one plain camelCase agent spec (the wire types own its members).
An absent member keeps the current value on an update and is resolved by the Host on creation; a direct value sets; explicit null requests the Host default for effort and compactAt and clears other nullable settings.
`outputSchema` and instructions stream to sealed content files, not metadata.
Every JSON object in `outputSchema` is a schema, never a content reference.
`appTools` is the one array document on the wire; only a lane root may carry it, a child refuses it `app_tools_on_child` ([App lane](sessions.md#app-lane)).
Configuration identity hashes the parsed, compacted schema bytes, not the request's whitespace or string-escape spelling.

A creation requires an exact nonempty model; the Host resolves every other omitted setting from product defaults and model capabilities (an explicit empty tools list means no tools).
`connection` defaults to the Host's single served connection; a Host serving several has none, so creation must name one (D133, D221).
A named built-in connection is accepted even when this Host does not serve it; any other unserved name is `connection_unserved`.
A creation lacking a model, a Workspace (standalone) or an undefaultable connection is refused once as `missing_settings`, listing every missing one in the order model, workspace, connection ([#937](https://github.com/DivyanshGolyan/rui/issues/937)); the Store saves the list so a replay returns it.
A Skills reload carrying any setting, preset or `require_model` is refused `settings_on_reload`.

A connection's `models.allow` limits model selection on fresh configuration and Message admission. The Host refuses a disallowed selected model as `model_not_allowed`, including a model on an inherited connection or an already-bound Session. A committed answer replays unchanged after the Host policy changes.
Existing configuration validation, including missing required settings and invalid Workspace, takes precedence over `model_not_allowed`. A preset supplies its model before this validation.

A standalone creation carries the caller's Workspace even without Bash; a child inherits its parent's.
Workspace is immutable after creation.
Creation commits Session, baseline, Workspace bookkeeping, access scope and request answer atomically.
The creation answer saves a `configuration` object; same-key replay returns it unchanged after later revisions or restart, in work independent of Session history. Addressed configure and ordinary Message answers do not carry it.

The creation spec may carry personal saved effort and Permission Mode in `preferences`, separate from explicit settings.
They apply only to omitted creation settings and only when valid: an unsupported saved effort, or a saved permission that widens parent authority, falls back to the Host default.
Explicit settings, including null effort, are validated as given and never fall back to a saved value.
Preferences are create-only; an update carrying them is refused.

Addressed configure preserves omitted settings. The model may change within the connection (D192); the connection may change to another served connection of the same wire format, so a person can move a chat to another account (#2362).
A model change is an ordinary revision with a `session_changed` row for `model`; effort is validated against the new model only when the catalog lists it, and `compactAt` must fit the new window (D229/D137).

A different connection must be a name a Session may be created on and speak the Session's own codec.
The wire format is the codec including its version: a browser ChatGPT sign-in (`openai-responses/3`) and a device-code one (`/2`) do not switch to each other.
The target must also run every provider-owned tool the Session holds (`provider_tool_missing`); `connection_unserved` and `connection_wire_differs` reject the whole update with no revision, and nothing falls back to another connection.
An accepted switch is an ordinary revision with a `session_changed` row for `provider`.
Replay keys opaque provider state on the connection, so another account's private state is never reused.
On a connection switch, a default-derived `compactAt` uses the destination connection and model default. An explicit `compactAt` stays unchanged, including when it equals the old default. An explicit reset restores default behavior.
To use another wire format, create a new Session: V1 has no fork, history transfer or cross-provider handoff.

A creating spec may name `parent`, a Session ID relation, never a revisioned setting (D178).
The child inherits the parent's Workspace and connection and may only narrow its tool names and Permission Mode, through the same admission owner as `start_agent` (D122, D140).
For an omitted child `compactAt` the Host uses the inherited connection, not the personal saved one: the saved binding can give a different threshold for the same model.
Naming connection or Workspace (even equal values), a wider tool set, or bypass under an asking parent is refused naming the field; nothing is silently intersected.
Missing parents and parents with archive intent are `unknown_session`; an update naming `parent` is `parent_on_update`.
A native configure creation admits no task Message.
`parent` joins the creation request digest only when present, so earlier digests and the Store format are unchanged.

A creation-only `preset` seeds configure from a connect-time spec; resolved answers bind the resolved configuration for replay (D22).
A preset lookup or update rejection instead binds the original request, including the preset name, and replays that rejection even if the Host can later resolve the preset.

An accepted fresh configuration records a revision even for equal values; matching replay records none.
Configuration enqueues no message; queued input stays governed by the queue invariant.
Incomplete initialization and messages to unknown Sessions reject without partial Sessions.
Message admission validates the command and immutable content without provider I/O; acceptance guarantees valid canonical Conversation input if later selected.
No separate creation, reservation, attachment or must-be-new operation is selected.

#### Retrying a failed Session

The work read offers retry for the latest Turn when it ended in a model failure, the Conversation contains an applied Message, and the Host serves the Session’s selected provider. A failure at the [ordered-input limit](model-io.md#ordered-message-and-tool-result-input) makes that Conversation ineligible. The Session must have settled its outstanding work, including background Actions. The failed Turn and its offer appear in the same read. A caller submits the Session reference, that offer and a fresh idempotency key. The Host first resolves replay of the key. In the same transaction that admits fresh work, it checks that the offered failure is still eligible. Only one admission can consume the offer, including across Host restart.

A Stop, Archive, newer Turn or already queued input can invalidate the offer. A configuration edit alone can leave it usable. A refusal is a saved command answer. The caller reads fresh work to find the current offer.

#### Recovering a submission after a lost reply

A **core idempotency key** binds one state-changing caller command to its complete canonical inputs and original committed admission answer (acceptance or definite rejection).
Message acceptance identifies one immutable queue admission, not necessarily a Turn; the [processing boundary](conversation.md#conversation-entries-and-pending-messages) binds its result once, and messages processed in one Turn share it.

Every state-changing command requires a key: configuration, Message submission, Session retry, Session stop, Session archive, Permission Decision and exact Model Interruption.
Once committed, inputs, admission-time selection and original answer never change; a retry recovers that decision rather than selecting new work, across intervening work and crashes.
Reads and waits keep no command identity.
This does not authorize replaying uncertain effects, which keep their Operation/Attempt authority.

All callers share one Store-wide key domain.
The key, target, operation kind, complete canonical inputs and original answer bind atomically with the mutation.
Target and kind are bound inputs, not lookup scope; changing either or the inputs conflicts.
Recovery requires authorization; a key grants no access.
Core takes an exact UTF-8 string of at most 128 bytes, does not interpret UUID syntax, and treats an empty string as an identity, not a request to generate one.
Client helpers default to lowercase hyphenated UUIDv4 text from platform CSPRNG.
Core enforces bindings, not uniqueness: separate clients choosing the same string share an identity, and it cannot tell a retry from a new command with the same key and inputs (V1 accepts UUIDv4's probabilistic uniqueness).
Every new command needs a fresh key, even with equal inputs.

Matching admission answers are recovered before current conditions are checked; changed inputs conflict without replacement.
A retried configuration cannot revert later settings; a retried message recovers the same admission, never enqueues again, changes an established binding or revives excluded input.
A rejection before Session initialization stays rejected afterward.
Typed results distinguish committed acceptance or rejection, proven key conflict, and failure to establish a trustworthy answer; invocation or storage failure, unusable envelopes and failed commits never claim a saved answer.
Acknowledgment follows durable commit, without provider dispatch or waiting for the final answer.

Observation by key returns one of:

| Result | Meaning |
| --- | --- |
| Absent | No authoritative answer is recorded. |
| Original rejection | The committed rejection, even if current conditions now permit the command. |
| Original acceptance | The committed acceptance plus current progress, which never rewrites the answer. |

The original admission stays `accepted` even when later work fails or is cancelled.
The Host derives a Message's `state`; clients never derive a lifecycle from metadata. A terminal Message result takes precedence over Session work, and `binding` stays present after work ends, so it is no running-state signal.
New observation metadata needs an intentional typed contract (`src/client.zig`), not unknown-field passthrough.

Direct clients durably retain the destination Store, operation, exact key and captured inputs before transmission; retries reuse that record, never a new token, and an uncertain reply is recovered by identity, not by guessing from content.
Immutable retained content references may replace inline payloads; mutable paths or digests alone cannot.
A record from another wire version is refused with the incompatibility named and left available to a compatible build.
Capture, recovery and the descriptor bound are owned by [CLI capture and recovery](cli.md#caller-capture-and-recovery).
The Client decodes the six mutation replies into typed facts; an invalid or mismatched reply is an unconfirmed invocation, never a durable rejection or proof of noncommit, and the recovery key is retained.
Global `request list` enumerates filename-valid generated handles even if unreadable; session-local `/requests` filters readable ones by Store and Session. Neither transmits requests or establishes Host work status.

Within the mutation envelope, omittable consequential fields accept a typed value when present, never explicit null: null is not absence and cannot bypass invocation/answer exclusivity or operation applicability. Session-stop `selection.turn` is required but nullable, to represent no selected Turn.
Unknown extension values are syntax-validated and discarded, never outcome authority.

**Unchanged observations.**
`observe-command`, `activity-page` and the Current profile of `inspect-session` accept an optional `since` hint (`<32-hex instance>.<generation>.<6-character Session>`; malformed is 400 `invalid_since`).
A repeat read can answer `delta:"not_modified"` with only version, type, key and token; otherwise a full observation carries the generation captured before its reads.
Tokens are hints, not revisions or durable state: foreign, future, uncovered or pre-restart tokens get a full observation, and editing one can mislead only its caller.
Store owns both tiers; the shared change-ring recorder expands each written Session through saved `parent_ref` (at most four upward edges from at most four touched Sessions, else the ring's conservative all-changed fallback), never for a standalone agent's starter. Failed expansion forgets coverage and falls back to ordinary Store fencing, never an unchanged answer.
Activity pages in `retrying` or `pending` grant no token, because a retry deadline can change the footer without a commit, including when the wall clock steps back; unread, pinned and backward pages grant none either.
Current is excluded: its Host-global execution custody and scratch counters change without a commit to the inspected Session, so it always returns `delta:"full",since:null`.
`request inspect` always asks for full facts and never exposes the token.

#### Example: acceptance and answer arrive separately

If the reply to `message-1` is lost, resending the same key and inputs recovers its original acceptance and work, even after newer work; a deliberate second submission uses a new key.

This is recoverable admission, not exactly-once effects.
Controls use the same saved-key protocol; their owners keep command-specific validation, target selection and completion semantics.
A fresh key requests a fresh decision against current state and does not override an already-settled target.

Authoritative intents, retry bindings and content needed for original-answer recovery are retained without expiration in V1, including after terminal completion; storage exhaustion cannot silently discard them.
Recovery assumes committed history survives: database rollback, Store replacement or loss of one owner's history is not ordinary crash recovery, and detectable missing or corrupt authoritative state is never treated as fresh work.

## Required evidence

### Authority, Session identity and admission

#### Capture, configuration and command identity

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Capture, recovery and descriptor bound](cli.md#caller-capture-and-recovery) | `'capture retransmits'`, `'capture publication'`, `'saved request wire mismatch'`, `human_cli_integration.py`, `saved_request_resources.py BASELINE CANDIDATE` | The `fsync` cut is Linux-only and not power loss. The resource fixture needs `/proc` and samples descriptors without asserting the bound |
| Configuration revisions, Message admission and selection | `'start_agent and configure parse the same plain agent spec'`, `'initial Message ingress streams the plain spec'`, `'model revisions'`, `'model switch'`, `'message admissions remain'`, `'runnable discovery'`, `dispatch_integration.py`, `canonical_failure_integration.py` | Workload sizes are not request quotas |
| Creation receipt | `ADM-38` in `store/tests/message.zig`; `'creation receipt rejects mismatched revision identity and malformed tool sets'` and `'fresh creation rejects reused corrupt tool sets'` for corrupt storage | Configure and Message, SQLite and live MySQL |
| Host-resolved creation settings | `configuration_defaults.zig` domain matrix; `core_tools.zig` sparse-spec cases; `empty_creation_cases.py` through settings integration | CLI, TUI and TypeScript on SQLite and live MySQL. Retain a reverting mutation at the defaults owner |
| Missing creation settings | `required_settings.zig` `'check names every missing setting'`; `store/tests/configuration.zig` `'Store configuration requires Workspace and model'`; `caller_error.zig` `'a missing-settings line names each missing setting'`; `store/domain/configuration.zig` `'a null or empty model is invalid'` | Both creation paths, SQLite and MySQL. TypeScript creation requires a model |
| [Loaded tools](execution.md#authorizing-exact-actions) | `store/tests/` `'loaded tools configure'`; loaded-set history and call rejection regressions in `store/sqlite_tests/`; schema 53-to-54 forward migration | Strict subsets require a future `find_tools` catalog entry; visibility tests seed stored subsets |
| [MCP missing tool admission](conversation.md#selecting-current-settings) | `'MCP missing tools'`, `'start_agent narrows configured tool names'`, `'replies the Host renders'`, `'openapi requests parse'`, TypeScript request-error tests | Must include a mutation removing the server check. Native Store cases cover SQLite; live MySQL requires its configured fixture |
| Core key domain, including empty keys | `'core preserves empty keys'` | 128-byte accept and 129-byte reject bounds, recovery-binding retention: none located |

### Submission recovery

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Same-key caller recovery](cli.md#caller-capture-and-recovery) | `human_cli_integration.py`, `control_integration.py` | Direct clients only |
| [Label](#naming-and-configuring-a-session) | `store/tests/` `'a Label is configured, replayed, cleared and validated like any setting'`, `cli.zig` `'a Label argument sets, clears or refuses before capture'`, `peer_integration.py`, `human_cli_integration.py` (`/rename`) | Same idempotency and conflict rules as other settings |
| Message `require_model` | `store/tests/` `'a creating Message with require_model creates nothing without a model'` and `'a Message to an existing Session with require_model is refused only while its provider is unserved'`; `wire_request.zig` `'a Message carries require_model whether it creates or addresses a Session, and it binds the digest'`; `client.zig` `checkAddressedMessageCapture`; `SessionSubmission.zig` `'a chat Message captures require_model so the Host refuses a Session whose provider is unserved'` | Low-level `session start` and scripted Messages without the condition stay available |
