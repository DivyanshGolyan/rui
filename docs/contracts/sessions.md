# Session stops and outcomes

Code and tests own Session provenance, app lanes, stops, pins, archive and Turn outcomes; this file keeps only decisions, platform facts and rules no check enforces yet.

## Session provenance

Creator is provenance; `session.parent_ref` is lifecycle attachment.
A creator alone grants no parent-caused stop, child-ending Message or ancestor Activity forwarding.

## App lane

Owned by SES-22 in src/store/tests/agent.zig, SH-144 and SH-162 in src/store/tests/tool_set.zig, and `clients/ts/test/app-tools.test.ts`.

## Stops and terminal outcomes

### Stopping selected work

A stop also excludes unselected input between a Turn's failure and its successor's admission.
Stop completion proves neither remote provider termination nor the end of billing, and is not safe resource release.
Concurrent use of one Session by retrying callers is outside expected usage.
`rui session stop --all` does not stop a Session that starts work after its listing page is read.

### Pinning a Session

The client keeps no second pin comparator beside `overview_view`.
There is no pin marker or menu.

### Archiving a Session

`active` means unarchived, not necessarily running.
There is no archive worker or recovery queue.
Archive preserves Conversation, results and files.
Frozen child-ending suppression keeps old child results from waking a restored parent without dropping their forwarded history.

### Interrupting one model operation

Do not add a selected Operation or completion flag to a stop, a stop identifier, a second Turn-outcome identity, per-message stop flags, or a uniqueness constraint that would stop independent stops selecting the same Turn.
Stopping active Bash is best-effort process-group interruption.
Edit, when built, can stop without changes before mutation; afterward Rui retains custody for safe execution, observation and cleanup, with no rollback promise.

### When retained history prevents admission

A saved preference can become incompatible with the history selected for the next request.
Before starting a model call, Rui must check that selection against the requested settings, including after a restart or a change in compaction needs.
If the connection cannot apply those settings or Rui cannot verify the required history, leave pending messages in order with their original identities and show the reason.
A change to the settings or retained history gives the same input another chance at admission. Rui must preserve the requested effort until the user changes it.

A scheduled retry must pass the same check using its frozen request. A blocked retry keeps its attempt number and leaves queued messages untouched. Changing the Session’s preference cannot change the frozen request.

If compaction is unavailable, an ordinary request can proceed only while compatible and within the available context, including the output reservation.
Keep the warning visible across an ordinary reply while pressure persists. Distinguish a queued request that cannot fit from a Turn already awaiting recovery after provider overflow.

### Failing and continuing a Turn

A definitive inability to continue fails a Turn only after no unresolved Operation or effect, actionable permission or missing terminal outcome can change its meaning.
Failure has no earlier failure-intent stage; an Operation-caused failure references the resolved Operation instead of copying its evidence.
Tool errors, retryable failures, recoverable overflow and direct interruption do not fail the Turn automatically.
