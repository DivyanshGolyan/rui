# Diagnostic records and stderr

Code and tests own diagnostic records and stderr; this file keeps only decisions, platform facts and rules no check enforces yet.

## Shared optional stderr

All Host warnings and opt-in traces share one stderr custody.
This mechanism adds no SIGPIPE owner.
Optional stderr loss cannot change wake service.

Custody coordinates Rui's own writers, not external aliases of the borrowed description, which can observe temporary flags; borrowing assumes no uncoordinated external flag mutation.
Restoration is not guaranteed after an OS restore failure or abrupt death.
`NONBLOCK` avoids waiting for pipe or socket credit but does not bound filesystem, device or scheduling latency.

The conversation frontend keeps its [formatting and restoration contract](session-ui.md#staged-persistent-input).

With native observation disabled, descriptor, synchronization and clock behavior are unchanged; it adds no public Host operation or signal owner.
Sealed disposal does not prove runtime-owner quiescence.
Finite plans and storage bounds belong to tests, not a runtime registry.

## Diagnostic records and export

There is no age-based expiry, compression, separate diagnostic DB or per-record fsync.
The Host keeps the writer open after readiness because a detached Host's stderr is discarded.

Failed-response records never authorize recovery or continuation and hold no request, header or credential bytes.
They are never exported automatically, since bodies can contain private prompts, code and tool arguments.
Export closes source handles between windows so slow delivery cannot pin deleted records.
A delivery failure can leave a partial destination.
Diagnostics cannot authorize effects or replace accepted/private continuation; absent detail may require reproduction.

General diagnostic-log export is unimplemented.
It must export recent complete records in bounded turns into charged scratch, record cutoff and rotation gaps, close source handles between turns and fail explicitly on scratch failure.
Source-handle population derives from the writer and current bounded export reads, including rotation overlap.
