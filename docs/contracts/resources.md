# Resources and selection progress

Code and tests own resources and selection progress; this file keeps only decisions, platform facts and rules no check enforces yet.

### Resources, storage and diagnostics

#### Capacity and selection progress

There is no second credit pool, no per-waiter execution resource and no permanent Edit lane.
Permission waits retain only durable facts; Edit validation, build and copyback acquire shared capacity after authorization.
Scanning the full custody array is an algorithm choice, not a ban on bounded indexes.
Cross-Session winner order is not public.
Approval, retry and restart preserve identity, authorization, deadlines and allowance, not scheduling rank.
Discovery uses bounded storage queries, not per-Session resident tasks, and needs no SQLite watcher.
Within a kind, try the oldest eligible identity first.
A circular pointer that forgets skipped kinds does not satisfy the four-kind preference order.

An eligible candidate is eventually admitted under sustained competition, given a healthy continuing Host, satisfied prerequisites, recurring matching capacity and finite effects that retire.
It may wait behind its finite older-identity prefix.
Blocked permission, future retries, retained custody and unavailable preparation are not eligibility.
The guarantee is not equal shares, preemption, a completion deadline or model success; preferences may reset on restart.

The four-kind order adds fixed-size discovery policy, not per-Session workers, timers, a resident ready queue, durable scheduling phases or another credit pool.
Replace discovery algorithms only for a demonstrated need, preserving canonical authority, one-shot dispatch, safe custody reuse, eligibility and these guarantees.
Any index or hint needs an owner, population bound, failure behavior and release point.

A model request blocked by its selected history yields to the next eligible request, including one on the same connection.
Discovery and admission must agree on eligibility even when rebuilding readiness. A new block warrants one more scan, then the Host can sleep if no eligible work remains.
A change that can affect the decision wakes dispatch. Unrelated work can wake the Host without requiring another assessment of unchanged history.

A capacity block depends on the current model window. Refreshing that window must wake affected Sessions even when no new message arrives. Preserve the saved compaction trigger if the window shrinks below it. A label change or a catalog update for another model leaves the block in place.

The Store may retain one transient decision per affected Session. A block lasts only while its pending work and supporting facts remain valid.
Informational warnings may survive reply settlement. Bound their population by the Session change ring capacity and refresh observers when the oldest warning is evicted.
Only a new pressure assessment can restore an evicted warning. Evicting a warning cannot release blocked work.
Release preparation and execution capacity while blocked. A cold Host must reconstruct eligibility from the Store before admitting the work.
If readiness cannot be rebuilt, surface the read or allocation failure rather than treating an unchecked request as eligible or the queue as empty.

#### Memory ownership and configured bounds

##### Resident-memory invariant

At fixed capacity and live-exchange population, retained orchestration memory and open handles do not grow with durable history or payload item count.
Large values travel through bounded windows, owned scratch stages or a read-only map of their capture's page cache, never a payload-sized copy.
Dormant Sessions and terminal Turns retain no resident graph, worker, socket or credit.
This is not a ban on allocation after startup; library and transport allocations are bounded separately.

Release need not lower RSS immediately.
[Verification owns the Host qualification targets](#resources-and-accepted-host-qualification-targets) and the [aggregate peer qualification](model-io.md#per-call-accounting-and-100-agent-acceptance).
The Host boundary includes in-process transport, TLS and network libraries; the peer boundary also charges live CLI/helpers and routing shells.
Workload subprocesses and kernel resources are reported separately; overlapping counters are not additive.

The macOS `MallocMaxMagazines` and `MallocSpaceEfficient` defaults are Apple implementation settings, not a compatibility guarantee: correctness must not depend on them.
The measured macOS 15.7.7 tradeoff does not qualify other releases or Linux; keep the opt-out rather than adding an allocator replacement or periodic trimming.

Active Capacity applies to every start path with no independent hard maximum, and a running Host keeps its startup value.
The Session change ring's size is a guess until #557 measures the commit rate.
A Session whose environment the register evicts falls back to the system `PATH`, as after a restart.
Clients get [demand-scaled intake and control progress](inspection.md#connection-capacity-and-control-headroom), independent of execution capacity.
Each in-flight Message exchange holds its environment (at most 64 KiB) from its header until admission, where it becomes the register's copy or is freed.
Client deadlines are [transport inactivity](cli.md#client-transport-and-observations) and [absolute discovery/header deadlines](inspection.md#connection-capacity-and-control-headroom).
Provider inactivity runs awaiting the first body and between chunks; body bytes and heartbeats reset it, and a progressing stream has no total deadline.
The Edit copy window is not an expected-text, line, replacement or file limit.
Diagnostic exports consume scratch.

The [qualification procedure](../verification/qualification.md#qualification-workload-and-measurement-boundary) is owned by Verification; recorded results stay in [current qualification](../../tests/qualification/README.md) with their original targets.

For allocation, buffer, thread or resource-lifetime changes, record build and workload, allocation origin and owner, population multiplier, lifetime and attribution gaps.
Distinguish live allocations, allocation volume, physical footprint and virtual reservation.
The [small Host memory trial](../../research/memory-trial/README.md) is a collection example, not a quota or a substitute for simultaneous-workload qualification.

#### Scratch, tool output and accounting

##### Shared scratch ownership

File roles may overlap; they derive accounting, not file quotas.
Eviction takes the oldest eligible retained files, not LRU, a background expiry service or a per-tool pool.

Scratch never decides recovery and restart removes it, so a sync adds no crash durability, and on the execution loop it would stall every agent (a 200 MB Bash capture's fsync took about 250 ms, #2084).
Durability lives in the Store, not in scratch files.

Metadata ranges and Store imports address the decoded source; rejection offsets stay in the raw capture.
Random metadata reads and terminal-item agreement outlive individual events, so a one-event buffer cannot replace the decoded validation file.

Temporary content never reconstructs semantic state, a dispatch permit or a saved result.

Charge sparse gaps and simultaneous copies, not overwrites.
No writable alias may bypass accounting.
Logical bytes do not model block rounding, cache or compression, and reserve no real disk space.

##### Retained output and its queue

External additions, links and external readers after removal are outside the allowance, and unknown readers neither pin FIFO eligibility nor require a registry.
Optional retained files hold neither execution credits nor per-file handles.

The retained-file capacity is not a user-facing setting or proportional to the scratch allowance.
Active files are bounded by their own owners and additional to retained files.
Early eviction despite spare bytes is accepted because full output is optional; saved Tool Results, excerpts, permission/Edit evidence and provider continuation are unchanged.
No disk retention index is required.

Restart may discard the queue and its spillover.

##### Tool excerpts and full output

Bash output has no per-call total capture cap.
Full output is read through ordinary Bash permissions, timeouts and excerpts, not a new Read tool or whole-file context injection; FIFO eviction or Host exit may remove it, leaving saved results unchanged.
Permission, Edit intent and outcome evidence are not disposable spillover.

A Tool Result saved before a cleanup failure already holds its complete untruncated streams, so reading it and continuing the model after restart need no file.

Scratch loss never changes a call's outcome, and the Store saves exactly the model-facing resolution, never rewritten when scratch disappears.

##### Exhaustion and cleanup

If safe reclamation cannot provide space before admission, wait without an Attempt.
Real volume exhaustion is independent of the configured cap.

A physical copy duplicates charges, including temporary import copies and request overlapping response.

File and descriptor populations need a cost derivation per implementation, not a generic handle registry or descriptor-credit pool.

Never rewrite a saved outcome to claim cleanup success.

### Resources and accepted Host qualification targets

Targets are Host-only; CLI/helpers are measured separately.

- ≤256 MiB physical footprint, eventual 1,000-operation model/Bash/Edit/mixed load.
- Idle CPU <1% of one core.
- Retry discovery ≤2 s after due at free capacity/light load.
- ≤2 cores observed model-fixture CPU and ≤120 CPU s complete work, two same-Host rounds.
- p95 durable control acknowledgement ≤1 s with 100 live streams and 100 occupied custody records.
- 0/100/1,000/10,000 Dormant Sessions at fixed capacity.

These are workload acceptance targets, not runtime admission limits or per-module quotas; the [qualification procedure](../verification/qualification.md#qualification-workload-and-measurement-boundary) is owned by Verification.

#### Descriptor startup capacity

Managed-auth descriptor allowances are not a physical peak.
Startup limit fit is verified only on native Linux and macOS; cross-compilation is not equivalent.

#### Transport

Original result and release deadlines use one deadline per population, forwarded through reads and global release: a clean reply at or after the deadline fails, and held cleanup must refuse through the deadline.
The repeat-work footprint measurement is not the Go repeat-work profile.
Name resolution itself is not raced (RFC 8305 section 3).

#### Scratch and cleanup

No test fills a real disk.

#### Host startup availability

A signed-out Codex route is not authenticated availability or a successful model call.
Limit and schema refusal takes under 5 s on Linux and Apple Silicon macOS.
An installed upgrade keeps saved work and configuration without replay, and there is no reset policy.
Historical external installers are outside the standalone stable Upgrade guarantee.
Real released cross-wire transitions are not exercised by the inline Upgrade relaunch checks; scroll position intentionally resets.

#### Canonical reads, retained output and SQLite

Checkpoint/reuse is not a hard WAL file-size quota.
Session tool sets are intent only; a Host tool-set change neither modifies them nor creates revisions.
The restart witness is a Store close and reopen, not a crash.
Missing defaults and unfinished values stay unknown until established.
A retention failure keeps the result and does not fence the Host.
Direct stops release unreferenced spills; Session-stop retention follows the settled value.
Process-crash recovery is tested on a file snapshot of an open Store, not an OS crash; there is no OS-crash or power-loss qualification.
