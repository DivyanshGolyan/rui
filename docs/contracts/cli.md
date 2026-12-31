# CLI operations and configuration

Code and tests own the CLI's operations and configuration; this file keeps only decisions, platform facts and rules no check enforces yet.

## Public operations

Driving is internal; there is no public `advance`.
Renaming adds no runtime entity or authority, deeper hierarchy or compatibility alias.

#### CLI modes and commands

The live human mode handles input, approvals and resume while attached.
The non-interactive mode serves agents and scripts.
There is no compatibility waiting mode.
`request wait` holds no capture record between reads.
Sessions should use Message delivery and end their Turn while waiting for another agent's answer.

`request` means a submitted caller command, not a provider model request.
A keyed result read never streams private provider items.

#### Search Session history

`rui session search QUERY` reads public Activity across the selected SQLite Store, including archived Sessions.
It searches Session labels, a person's Messages, assistant messages, and tool call names and descriptions; label matches come first.
`--kind user|assistant|call|label` limits results to one kind, and `--limit N` sets the page size from 1 to 16.
`--json` writes one search page with exact Activity addresses and the continuation cursor.
Pass that cursor as `rui session search --cursor TOKEN --json` to continue the same query and filters.
The command uses the running Host and does not admit work or start a Host.
The [inspection contract](inspection.md#search-session-history) defines search scope, word matching, and page statuses.

#### Configuration and input

`session configure` without an ID and `session start` both select a model and connection for a new Session.
The same selection rules apply with `--parent`.
Only `session configure` accepts a named preset.
Neither command takes `--workspace` or `--reload-skills`.
Addressed configuration does not probe existence, inherit the configuring agent's settings or apply creation defaults to an existing peer.
A later send failure does not undo accepted configuration.
Domain validation and saved rejection stay with the existing owners.

#### Help and prerequisites

Ordinary non-interactive calls never implicitly start a Host, sign in or enter setup.
The receiving Host owns provider authentication and refresh; client-local credential readiness is not an admission prerequisite.
There is no second catalog, generic JSON-command input mode, schema generator or registry.

A nonzero exit may follow acceptance; it does not authorize a new identity.
HTTP statuses, wire spellings and stdout JSON are independent of the exit policy.
Splitting today's ambiguous saved codes and saving witnesses belongs to a later wire/Store change.
The static saved-code facts are replay-affecting and must not be silently reinterpreted in a compatible Store.

#### Session listing

Nothing is cached or persisted as a Session phase, and there is no mutable last-activity order or second Session registry.
`not_modified` is answered before any Store entry, lock or scratch and never while the Store is fenced.
Sessions are never deleted, so `created_seq` keeps creation order.
A full walk lists Sessions newest first. Its `next.before` is the oldest `created_seq` the page took, and a Session created during the walk is above it, so the first page's `since` token reports it.
Selective archive filters may scan the whole scope before finding eligible rows.
Like the [history memo](model-io.md#history-memo), the change hint is derived, never durable and never read by recovery.
`session list` covers the selected Store.
It has no directory filter or `--all` option.
Concurrent captures follow the live-exchange resource contract.
`rui session list` prints one JSON value only after the last page; a failed page prints nothing and exits nonzero, and a `full` restart drops collected rows.
This read never starts a Host, imports local records or selects a Session for resume.
Exhausting the fixed scratch fails explicitly, without truncation.
There is no resident population cache, new transport exchange or successful partial page; Current/attention and Full remain separate report families.

#### Store selection and defaults

`host serve` may create a missing selected explicit or HOME Store.
`/effort LEVEL` saves LEVEL as the next-Session default once the Session accepts it, because the effort a person picks is the one they want next time; chat info's Effort field changes only its Session.
Interactive output escapes dynamic fields without changing stored bytes.

## Caller capture and recovery

Non-interactive mutations are prompt-free and independent of TTY.
A failed pre-send announcement prevents original transmission but leaves the capture recoverable.
Records are recovery custody, not a Session directory, job database, dispatch queue or work-status authority.
Read-only observation closes its capture reader before waiting.
If the caller exits before delivering its handle, enumeration cannot reliably correlate one concurrent invocation; callers needing pre-known identity use the explicit key/record capability.
No automatic retry or fresh-key replacement follows from a failed process exit.
`request inspect` uses the recorded Store and key to check a saved command without submitting it.
An incompatible capture remains inspectable, but `request recover` cannot reissue it or translate it into today's format.

## Client transport and observations

Local requests still identify the selected Store and use the Host instance check.
The wire version must match before dispatch.
Messages carry JSON without a caller environment prefix.
The Host rejects `X-Rui-Environment-Bytes` even when its value is zero.
The client can still read its own environment for startup and settings.
Named MCP servers retain their own configured launch settings.

The 100 ms cancellation quantum is not an end-to-end return bound.
The Zig and TypeScript clients share one 60-second inactivity rule.
Source-file and synchronous sink work are not preemptible.
The selected terminal outcome outranks Session work.
The exact Action ID is the attention target, without periodic reminders.
Current inspection and keyed observations are separate snapshots, and no reader substitutes a successor's result for the originally selected Message.
Semantic JSON trades roughly five input traversals for fixed storage and independence from JSON field order.

## Supported model IDs

There is no catalog default effort or per-Adapter context cap.
Offline help shows the built-in default connection. The CLI warns about an ID missing from all bundled catalogs, but does not assign another provider’s limits to it. The Host uses the selected connection’s facts.
Inclusion claims neither account entitlement nor cross-model continuation qualification.
Missing or unreadable future defaults do not stop a Host serving saved work.
See [model request compaction](model-io.md#model-requests-continuation-and-compaction) for threshold policy.
ChatGPT device sign-in has no live model list because its backend publishes none.
