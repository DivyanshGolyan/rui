# Diagnostic records and stderr

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Diagnostics

#### Shared optional stderr

All Host warnings and opt-in traces share process-local, try-only custody of stderr.
Contention drops the diagnostic rather than wait on a logging mutex or queue; the mechanism adds no heap allocation, worker or queue, and warnings use one bounded 1,024-byte buffer.
Traces keep their fixed `ResponseBuffer`, per-Host sequence and sticky atomic loss fact; a dropped, partial or failed trace marks loss, and later success never clears it.

The OS boundary may temporarily enable `NONBLOCK` for one bounded write, never waits for output credit and never retries a partial write.
Every attempted enable is followed by an attempt to restore the saved flags, even when enabling reports failure.
Failed restoration disables optional borrowing process-wide; it neither claims the flags were restored nor fences canonical work.
This mechanism adds no SIGPIPE owner.

Required stdout readiness is outside optional diagnostics.
Startup takes exclusion right after the Store lease and holds it through readiness delivery or failed unwind, including when fd 1 and fd 2 alias one open file description.
Execution writers can run during readiness but drop optional output rather than borrow flags.
A startup diagnostic-file failure is retained for a best-effort notice after readiness.
Optional stderr loss cannot change canonical settlement, fence authority, wake service or retained cleanup ownership.

Limits: custody coordinates Rui's own writers, not external aliases of the borrowed description, which can observe temporary flags; borrowing assumes no uncoordinated external flag mutation.
Restoration is not guaranteed after an OS restore failure or abrupt death.
`NONBLOCK` avoids waiting for pipe or socket credit but does not bound filesystem, device or scheduling latency.

The persistent diagnostic-file writer is a separate owner under [diagnostic records and export](#diagnostic-records-and-export).
The conversation frontend keeps its [formatting and restoration contract](session-ui.md#staged-persistent-input); its optional notices use this same stderr boundary, not a second mechanism.

Native integration checks can opt into a private inherited observation pipe, separate from optional stderr.
It exists so evidence about owner boundaries never delays or alters classification, settlement or cleanup.
Each selected owner boundary attempts one atomic record of at most 512 bytes, with no retry, writer lock, queue or reader acknowledgment.
Backpressure, closed output or encoding failure invalidates the evidence instead of waiting.
With observation disabled, descriptor, synchronization and clock behavior are unchanged; it adds no public Host operation or signal owner.

Phase and subject select evidence before optional trace construction, so unselected diagnostics never enter observation custody or touch sequence/loss state.
A scope-local handle holds publication custody through construction, decoding, encoding, reservation and the single write attempt.
Native custody retires before optional stderr is attempted, and failed construction marks sticky loss.
The fixture accepts only complete selected prefixes and rejects loss, duplicate sequences, malformed records and population overflow.

One fixed, fixture-owned unlinked shared mapping retains final sequence, sticky loss and active-publication count through reap, including SIGKILL, so no final pipe write or graceful shutdown is needed.
Ordinary disposal atomically seals publication admission, then drains existing custody within its original budget before SIGKILL.
A selected attempt increments custody before checking the seal; a late attempt marks sticky loss and cannot publish.
Sealed disposal proves no outstanding publication handle, not runtime-owner quiescence, and does not replace independently complete required endpoint populations.
A missing final endpoint cannot be inferred from sequence continuity or sealed admission.
Intentional crash tests stay unsealed.
After reap both paths validate exact count, zero loss, process/run identity and zero active custody; sealed disposal also requires the seal still set.
Owner: `src/TestObservation.zig`, `src/HostDiagnostics.zig` and `tests/integration/host_process.py`; finite plans and storage bounds belong to [Verification](#native-owner-observations), not a runtime registry.

#### Diagnostic records and export

One bounded append writer owns newline-delimited diagnostic records with identity, timing, classification and available versions; it alone mutates the files.
It rotates oldest closed files before growth, preserves mandatory fields (marking omitted optional text) or omits a record that cannot fit, and rejects a cap that cannot fit one record per file.
There is no age-based expiry, compression, separate diagnostic DB or per-record fsync.
Restart keeps records, drops an incomplete tail and prunes reduced caps before growth.
A failed write or deletion stops or drops diagnostic writes with a bounded notice, never a semantic failure, false reclaimed space or RAM backlog.
After readiness the Host keeps the writer open because a detached Host's stderr is discarded.
The call that moves dispatch to `fenced` or `stopping` appends one record naming the phase and error, under the lock ordering the transition; repeated fences and fences before readiness add none.

Raw provider bytes of failed model Attempts are kept as private **failed-response records** in `diagnostics/failed-responses/` (directories `0700`, files `0600`), not as chunks in these files.
Before settling a failure and disposing the capture, the execution owner copies the same capture it classified; it never re-requests.
This covers an HTTP error body, a rejected 2xx body and the bytes received before a transport or capture failure; successes and zero-byte transfers add none.
Each record is an exact body file plus a JSON metadata file named `response-<sequence>-<Operation>-<Attempt>`.
`complete` needs a complete transfer with every byte retained; a body cut to its first 16 MiB, or an interrupted capture, is `partial`; an unreadable or unwritable body is `omitted` with its reason and no body file.
Before growth the writer removes interrupted temporaries, then oldest records until the new body plus an 8 KiB metadata reservation fit 64 MiB and 256 records.
It deletes only canonically named files; an entry it cannot delete fails that retention rather than claim the space.
Retention is best effort: a fault leaves at most an optional stderr notice and never changes settlement, retries, custody or cleanup.
Records never authorize recovery or continuation, hold no request, header or credential bytes and are never exported automatically, since bodies can contain private prompts, code and tool arguments.

`rui session inspect ... --failed-response body|metadata` exports one retained stream through the existing protected Host connection.
The Store authenticates Session, Operation and admitted Attempt before reading diagnostics.
It writes exact stored bytes with no decoding or added newline, excludes `--profile`, and verifies stored length and SHA-256.
Partial bodies export their retained prefix; omitted bodies fail explicitly while metadata stays readable; missing, evicted, ambiguous or invalid records fail before payload delivery.
Each invocation is independent and changes no canonical record, retention or write timestamp.
Export captures bounded windows into ordinary charged report scratch before delivery and closes source handles between windows so slow delivery cannot pin deleted records.
As with ordinary Session reports, an unconfirmed scratch unlink fences dispatch and stops the Host rather than accumulate uncharged names; startup owns that cleanup.
None of these failures changes the saved model failure.
A delivery failure can leave a partial destination.
Diagnostics cannot authorize effects or replace accepted/private continuation; absent detail may require reproduction.

General diagnostic-log export is unimplemented.
It must export recent complete records in bounded turns into charged scratch, record cutoff and rotation gaps, close source handles between turns and fail explicitly on scratch failure.
Source-handle population derives from the writer and current bounded export reads, including rotation overlap.


## Required evidence


### Diagnostics

#### Native owner observations

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Bounded channel, ordering, loss, startup credit, final state | `host_process_test.py`, `'private owner observations'` | Startup credit covers one inspection cohort, not a whole plan |
| Cleanup custody retires before publication | `'cleanup publication follows'` | Reversed retirement must fail. Not lease release |
| Receipt versus publication retirement | `prove_intentional_crash_retirement`, `prove_observation_disposal` | Crash paths stay unsealed; ordinary teardown seals |
| No-launch crash cut | `bash_integration.py` `prepared-before-handoff`, `prove_gate_broadcast` | Released gate must fail. Marker absence and publication retirement are not evidence |
| Required stop receipts | `prove_required_receipts`, `transport_h2_integration.py` held cases, `terminal_restoration_integration.py stop-receipt` | Single cases are partial |
| Descriptor witness and refusal | `descriptor-capacity-integration`, `prove_capacity_refusal_oracle` | `BrokenPipeError` is not refusal. FD snapshots cannot replace endpoints |
| Readiness drains PTY and notification pipe | `host-launch-integration` (`check_action_ready`) | Keep withheld-credit tests distinct |
| Failure retention: 16 roots, 128 files, 1 MiB/file, 16 MiB, 3 days | `tests/ci/test_failure_artifacts.py` | Cumulative. Failure keeps original error and teardown |

#### Shared optional stderr

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Shared optional stderr](#shared-optional-stderr) | `terminal-restoration-integration` (`check_forwarding`), `'required Bash observations publish'` | No universal latency or restoration claim |
| Canonical work unaffected by diagnostic failure | `host_diagnostic_cases` | Wake fallback: none located |

#### Diagnostic records and export

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Records](#diagnostic-records-and-export): 128 MiB, 16 files, 4 KiB | `'startup diagnostics rotate'` | Reduced cap only |
| [Fence records](#diagnostic-records-and-export): one record per dispatch transition after readiness | `'SH-53 a dispatch fence records'` | In-process Host; detached launch is not exercised |
| [Failed-response records](#diagnostic-records-and-export) and their export | `'failed response'` tests; `dispatch_integration.py failed-response-export` in `dispatch-integration` | Truncation, eviction and omitted bodies use reduced caps or an unreadable capture in unit tests. The integration fault is an undeletable record entry, not disk exhaustion. Atime and WAL housekeeping are not compared. No live provider or automatic upload |
| General bounded rotated-log export | none located | Unimplemented |
