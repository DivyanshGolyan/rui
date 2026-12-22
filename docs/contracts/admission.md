# Admission and Session configuration

Code and tests own admission and Session configuration; this file keeps only decisions, platform facts and rules no check enforces yet.

## Admission and public requests

### Names, references, IDs and idempotency keys

| Term | Meaning |
| --- | --- |
| Name | Caller-chosen stable text within a documented scope. Not an editable display label: changing a name can select different work. |
| Reference | Complete value that addresses an object. |
| ID | Host-assigned identity of a durable object. |
| Idempotency key | Identifies a submission across retries so its original committed answer can be recovered. It does not promise exactly-once external effects. |
| Label | Selects no work. |

### Naming and configuring a Session

Possessing or guessing a Session ID grants no access.
A Skills reload carrying a preset is refused `preset_on_update` before the Store answers `settings_on_reload`, which still refuses one carrying a setting.
A connection switch exists so a person can move a chat to another account (#2362).
A model or connection change takes effect on the next model request.
A request already sent finishes in its original API format.
If tools are still running when you switch formats, the request that sends their results uses the new format, even within the same reply.
A Session using a client clock for persistent reasoning requires a connection that supports that same clock (`connection_wire_differs`).
A fresh Session can import another harness's conversation; until the import is sealed it refuses Messages and new agents under it with `session_importing`, and other agents' messages to it fail.
The Host transfers that history over three doors (`/v1/history-import-begin`, `-item`, `-seal`), one `transcript/1` item per request, and a reader that crashed resumes from the `next_ordinal` a repeated begin answers.
An item carries no key of its own: its step, the import and the ordinal, is the key. A reader resumes only through begin: the item at `next_ordinal` lands only what is still missing, and an item before it answers `not_next`.
An imported `instructions` item is the Session's own next instructions revision, so the last one landed is its system prompt, and each reaches the model at the next Operation in the order native Rui gives a pending configuration; while the import runs, an ordinary configure of that Session is refused `session_importing` too.
An imported `head` item is one compaction of the Session's own: its summary becomes the base of the history above the item it keeps from, so the next request starts at the newest imported summary exactly as it would after a compaction Rui ran itself (#2081).
A head binds only the input its summary replaced, the Messages that landed before the item it keeps from, which it places below its own floor as the Operation that answered them would have; it leaves every Message it keeps queued for the item after it.
So a head joins the Session's open Turn, or opens one over the input it binds, or one pinned to the import's newest admission when it binds none; a head before the Session has taken any admission has nothing to pin a Turn to and answers `head_before_input`.
The Host reads `transcript/1` alone, and refuses by the name of the rule that refused it.
`parent` is a Session ID relation, never a revisioned setting (D178).
Message admission validates the command and immutable content without provider I/O; acceptance guarantees valid canonical Conversation input if later selected.
No separate creation, reservation, attachment or must-be-new operation is selected.

### Recovering a submission after a lost reply

Message acceptance identifies one immutable queue admission, not necessarily a Turn; the [processing boundary](conversation.md#conversation-entries-and-pending-messages) binds its result once, and messages processed in one Turn share it.
Reads and waits keep no command identity.
A retry does not authorize replaying uncertain effects, which keep their Operation/Attempt authority.
Recovery requires authorization; a key grants no access.
Core does not interpret UUID syntax.
Core enforces bindings, not uniqueness: separate clients choosing the same string share an identity, and a retry cannot be told apart from a new command with the same key and inputs (V1 accepts UUIDv4's probabilistic uniqueness).
Every new command needs a fresh key, even with equal inputs.
Acknowledgment follows durable commit, without provider dispatch or waiting for the final answer.
New observation metadata needs a typed contract (`src/client.zig`), not unknown-field passthrough.
The capture's fsync cut is Linux-only and is not power-loss durability.
Capture, recovery and the descriptor bound are owned by [CLI capture and recovery](cli.md#caller-capture-and-recovery).

**Unchanged observations.**
Tokens are hints, not revisions or durable state; editing one can mislead only its caller.
A failed change-ring expansion forgets coverage and falls back to ordinary Store fencing, never an unchanged answer.
Activity pages in `retrying` or `pending` state grant no token because a retry deadline can change the footer without a commit, including when the wall clock steps back.
`request inspect` always asks for full facts and never exposes the token.

Authoritative intents, retry bindings and content needed for original-answer recovery are retained without expiration in V1; storage exhaustion cannot silently discard them.
Recovery assumes committed history survives: database rollback, Store replacement or loss of one owner's history is not ordinary crash recovery.
