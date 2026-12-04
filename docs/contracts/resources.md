# Resources and selection progress

## Accepted contract

### Resources, storage and diagnostics

#### Capacity and selection progress

##### Capacity ownership

**Active Capacity** is one startup-fixed array of content-free, process-local custody records, never durable slots.
One occupied record is one Active Credit from reservation through execution and safe cleanup; there is no second pool, no per-waiter execution resource and no permanent Edit lane.
Permission waits retain only durable facts; Edit validation, build and copyback acquire shared capacity after authorization.
Attempt admission rollback samples custody after `releaseUnused` in the same owner turn.
Scanning the full array is an algorithm choice, not a ban on bounded indexes.

Without capacity, eligible work stays in SQLite with no Attempt, consumed allowance, materialized request or wait flag.
Each resource owner rediscovers eligible facts and picks a legal candidate; cross-Session winner order is not public.
Approval, retry and restart preserve identity, authorization, deadlines and allowance, not scheduling rank.

Discovery uses bounded storage queries, not per-Session resident tasks, and needs no SQLite watcher.
Retry scans use a due-time index, run at most once per second, and after finding nothing rerun only on a commit, a relevant capacity change or the earliest retry falling due by the wall clock the Store admits by.
An idle Host sends the Store no query, and missed ticks do not queue.
The post-commit survey of which kinds of dispatch work exist is a hint: each admission rereads its own facts, and a wrong hint costs one empty round.
Retry deadline crossings are published independently of execution capacity or provider availability.
Full capacity or an empty array must not cause spinning.

Session work has one fixed preference order of four kinds: authorized Bash, due model retry, message-driven model admission and tool-only model continuation.
Try kinds in that order at legal admission opportunities, oldest eligible identity first within a kind; after a committed Attempt admission, move only the winning kind to the back.
Skipped, unavailable, no-work and rolled-back kinds keep their position.
A circular pointer that forgets skipped kinds does not satisfy this policy.

An eligible candidate is eventually admitted under sustained competition, given a healthy continuing Host, satisfied prerequisites, recurring matching capacity and finite effects that retire.
It may wait behind its finite older-identity prefix.
Blocked permission, future retries, retained custody and unavailable preparation are not eligibility.
The guarantee is not equal shares, preemption, a completion deadline or model success; preferences may reset on restart.

The four-kind order adds fixed-size discovery policy, not per-Session workers, timers, a resident ready queue, durable scheduling phases or another credit pool.
Replace discovery algorithms only for a demonstrated need, preserving canonical authority, one-shot dispatch, safe custody reuse, eligibility and these guarantees.
Lost or stale hints and restart cannot lose work or grant launch authority.
Any index or hint needs an owner, population bound, failure behavior and release point.

#### Memory ownership and configured bounds

##### Resident-memory invariant

At fixed capacity and live-exchange population, retained orchestration memory and open handles do not grow with durable history or payload item count.
Large values travel through bounded windows, owned scratch stages or a read-only map of their capture's page cache, never a payload-sized copy.
Dormant Sessions and terminal Turns retain no resident graph, worker, socket or credit.
The Session change ring and the Session environment register are fixed-size and independent of Session count.
An open overview holds the Store's rows in the client process, not the Host.
This is not a ban on allocation after startup; library and transport allocations are bounded separately.

Measure allocator-live, retained allocations and physical footprint separately; release need not lower RSS immediately.
[Verification owns the Host qualification targets](#resources-and-accepted-host-qualification-targets) and the [aggregate peer qualification](model-io.md#per-call-accounting-and-100-agent-acceptance).
The Host boundary includes in-process transport, TLS and network libraries; the peer boundary also charges live CLI/helpers and routing shells.
Workload subprocesses and kernel resources are reported separately; overlapping counters are not additive.

On macOS, `rui host serve` sets `MallocMaxMagazines=1` and `MallocSpaceEfficient=1` only when each is absent, re-executing itself before opening the Store because libmalloc reads them before `main`.
Explicit values, including empty ones, win; `RUI_HOST_MALLOC_DEFAULTS=0` disables both defaults, and a failed re-execution aborts startup before any Store effect.
These are Apple implementation settings, not a compatibility guarantee: correctness must not depend on them.
The measured macOS 15.7.7 tradeoff does not qualify other releases or Linux; keep the opt-out rather than adding an allocator replacement or periodic trimming.
Enforced by `tests/integration/host_allocator_test.py`.

| Boundary | Selected value and scope |
| --- | --- |
| Active Capacity | Startup default 100 shared model/Bash/MCP/Edit executions and cleanup, for every start path; no independent hard maximum. A running Host keeps its startup value. MCP also keeps its 16-call limit and 4 MiB answer buffer per call. |
| Shared scratch | Startup default 8 GiB logical owned bytes, including pending growth and overlapping copies; no allowance-sized allocation or reservation. |
| History memo | At most 1 GiB of [memo](model-io.md#history-memo) file bytes in the scratch directory, additional to shared scratch; one fixed-size index entry per unit of Active Capacity. |
| Session change ring | Fixed size, mapped at Store open and faulted in as recorded, so an idle Host keeps none resident. Overflow degrades `since` to `full`. The size is a guess until #557 measures the commit rate. |
| Session environment register | Fixed size. At most 128 distinct [environments](execution.md#bash-environment), shared by equal value, of at most 1 MiB in total and 64 KiB each. Eviction drops the environments the fewest Sessions share, least recently used first; a replaced Session falls back to the system `PATH` as after a restart. |
| Clients | [Demand-scaled intake and control progress](inspection.md#connection-capacity-and-control-headroom), independent of execution capacity. |
| Exchange bounds | Request line and headers 16 KiB. Each in-flight Message exchange also holds its environment (at most 64 KiB) from its header until admission, where it becomes the register's copy or is freed. Reject oversized requests before mutation. |
| Client deadlines | [Transport inactivity](cli.md#client-transport-and-observations) and [absolute discovery/header deadlines](inspection.md#connection-capacity-and-control-headroom). |
| Model retries | Startup default 3 after the initial try; 2/4/8 s backoff or a later valid Retry-After, then positive jitter up to a quarter of the backoff; conserved per Operation. |
| Provider inactivity | Startup default 5 min awaiting the first body and between chunks; body bytes and heartbeats reset it; no total deadline on a progressing stream. |
| Bash | Startup default 5 min from process start, output does not reset it; per-call positive finite override, no policy maximum. |
| Tool excerpt | Startup default 20,000 UTF-8 bytes across the whole Bash Tool Result, no line quota; omission and path metadata are additional. |
| PR watch pending checks | Up to 1,000 numeric Check Run IDs, bounded by ten pages of 100 runs. Partial or truncated checks observations do not compare or replace them. |
| Edit copy window | Reusable 16 KiB; not an expected-text, line, replacement or file limit. |
| Diagnostics | Startup default 128 MiB, at most 16 files of floor(cap/16), 4 KiB encoded record; exports consume scratch. [Failed-response records](diagnostics.md#diagnostic-records-and-export) are separate: first 16 MiB per capture, 64 MiB and 256 records per Store, oldest first. |

The [qualification procedure](../verification/qualification.md#qualification-workload-and-measurement-boundary) is owned by Verification; recorded results stay in [current qualification](../../tests/qualification/README.md) with their original targets.

For allocation, buffer, thread or resource-lifetime changes, record build and workload, allocation origin and owner, population multiplier, lifetime and attribution gaps.
Distinguish live allocations, allocation volume, physical footprint and virtual reservation.
The [small Host memory trial](../../research/memory-trial/README.md) is a collection example, not a quota or a substitute for simultaneous-workload qualification.

#### Scratch, tool output and accounting

##### Shared scratch ownership

One shared temporary owner covers request, response, metadata, ingress, reports, exports, Edit output and retained spillover.
Canonical SQLite and persistent diagnostics are separate; temporary copies count.
File roles may overlap; they derive accounting, not file quotas.
Ownership transfer preserves charges.
Optional **Spillover Output** becomes disposable once its excerpt or result is saved and execution releases it.
Evict the oldest eligible retained files to satisfy byte reservations or retained-file capacity; not LRU, a background expiry service or a per-tool pool.

Scratch files are flushed from Rui's buffers and sealed by checking that their length equals the bytes written; none is fsynced.
Scratch never decides recovery and restart removes it, so a sync adds no crash durability, and on the execution loop it would stall every agent (a 200 MB Bash capture's fsync took about 250 ms, #2084).
Durability lives in the Store.

Serialized provider validation keeps the immutable raw capture as failure evidence and assembles decoded SSE data into one additional private unlinked file through a 4 KiB window.
Metadata ranges and Store imports address the decoded source; rejection offsets stay in the raw capture.
The decoded payload overlaps the raw capture and consumes the unchanged shared allowance.
It is one validation file across all execution slots, not one per Attempt; random metadata reads and terminal-item agreement outlive individual events, so a one-event buffer cannot replace it.
Acquisition unlink failure keeps the named-scratch owner and fences dispatch until reclamation.

Startup removes regular files with an owned scratch name and refuses other filesystem types; lookalikes, unrelated files, canonical Store files and diagnostics are preserved.
The expected endpoint path is removed only when it is a Unix socket.
Temporary content never reconstructs semantic state, a dispatch permit or a saved result.

Reserve growth before I/O; charge sparse gaps and simultaneous copies, not overwrites.
A provably unused reservation is returned after a short or failed write; an unknown partial write retains its submitted increment until safe cleanup.
Failed removal retains the charge until the owner reclaims the file or startup cleanup removes it.
No writable alias may bypass accounting, and no global lock is held across disk I/O.
Logical bytes do not model block rounding, cache or compression, and reserve no real disk space.

##### Retained output and its queue

Published spillover is an ordinary absolute path, never reused for different output.
Rui-produced bytes are charged while the name is retained; external additions, links and external readers after removal are outside the allowance, and unknown readers neither pin FIFO eligibility nor require a registry.
Optional retained files hold neither execution credits nor per-file handles.

Optional full output is retained in a bounded in-memory FIFO owned by the temporary owner, each entry a generated file identifier and charged length.
The fixed retained-file capacity is derived at startup from the queue's allocated orchestration memory and actual entry cost, container overhead included; it is not a user-facing setting or proportional to the scratch allowance.
Every retained physical file counts, including empty files and separate stdout/stderr files; active files are bounded by their own owners and additional.
Evict the oldest eligible output when either the byte allowance or the file capacity requires it.
Early eviction despite spare bytes is accepted because full output is optional; saved Tool Results, excerpts, permission/Edit evidence and provider continuation are unchanged.
No disk retention index is required.

Reserve a queue entry before execution releases a file to retention; only saved-and-released output is eligible, and a failed handoff leaves the file with its execution cleanup owner.
Failed deletion retains both entry and charge; never overwrite an occupied entry or move failures into unbounded tracking.
Restart may discard the queue and its spillover, but startup cleanup failures must prevent unsafe admission.

##### Tool excerpts and full output

Bash output has no per-call total capture cap.
Short output is complete; larger output saves status, head-and-tail excerpts, exact omitted-byte counts and the path of each truncated stream, on valid UTF-8 boundaries, before provider JSON framing.
A failed full capture cannot masquerade as successful preservation.
Full output is read through ordinary Bash permissions, timeouts and excerpts, not a new Read tool or whole-file context injection; FIFO eviction or Host exit may remove it, leaving saved results unchanged.
Permission, Edit intent and outcome evidence are not disposable spillover.

The excerpt layout is pinned by the `'Bash excerpts'` tests.
After a cleanup failure fences dispatch, the Bash owner retains custody and retries reclamation; a Tool Result saved before the failure already holds its complete untruncated streams, so reading it and continuing the model after restart need no file.
Saved results from older Hosts keep their `stdout tail:` / `stderr tail:` sections and `[earlier output omitted]` notice; readers accept both shapes without rewriting.

MCP answers are bounded by the existing 4 MiB per-call buffer.
Resolution keeps the first 10,000 rendered text bytes, image diagnostics included, cut at a UTF-8 boundary, plus the omitted-byte suffix; a fitting result creates no retained file.
When bytes are omitted and the Operation's frozen offer includes Bash, the whole rendered answer streams once to optional scratch and `Full output: PATH` (or `Full output was not retained.`) is appended.
Without Bash in that frozen offer, keep the suffix but retain nothing and append no hint (D242); later Session settings do not change this.
MCP shares Bash's retention queue, scratch budget, capacity, eviction and cleanup.
Valid images stay image parts and image base64 never goes to model input as text; an oversized or truncated answer retains its raw JSON prefix, which may contain base64, while optional full output is rendered text with image placeholders and never contains base64.
Retention and its hint respect the 1,500-part limit.
Under scratch pressure optional spill yields before required capture is refused; an unconfirmed deletion retains its charge and can leave too little quota, so required capture may settle `storage_failed`.
Scratch loss never changes a call's outcome, partial failed captures are not advertised, and the Store saves exactly the model-facing resolution, never rewritten when scratch disappears.

##### Exhaustion and cleanup

If safe reclamation cannot provide space before admission, wait without an Attempt.
Exhaustion after admission stops the affected execution safely with explicit storage failure: no RAM fallback, silent truncation, indefinite quota-holding wait or redispatch.
Custody and evidence are retained through settlement; real volume exhaustion is independent of the configured cap.
Small controls need no execution credit or content scratch but still need canonical writes.

A read handoff does not duplicate charges; a physical copy does, including temporary import copies and request overlapping response.
On write failure retain every submitted byte not proven unwritten, and stop the producer before releasing its resources.

File and descriptor populations follow their concrete owners, independent of payload item count and durable history.
Startup derivation includes overlapping preparation and capture, partially constructed resources, spawn duplicates and delayed cleanup.
This needs a cost derivation per implementation, not a generic handle registry or descriptor-credit pool.

A failed shrink, removal or close is never recorded as reclaimed capacity: keep the resources charged and owned, and service other work without spinning or reallocating.
If cleanup cannot establish safe handle release, keep custody unavailable and use effect-aware shutdown.
Never rewrite a saved outcome to claim cleanup success.
Startup under exclusive Store ownership may remove identifiable leftover temporary artifacts; failures stay accounted for or prevent startup.

### Resources and accepted Host qualification targets

Targets (Host-only; CLI/helpers separate):

- ≤25,000,000 bytes macOS lifetime-peak physical footprint at Active Capacity 1/8/16/100 and cold/retained idle.
- ≤256 MiB physical footprint, eventual 1,000-operation model/Bash/Edit/mixed load.
- Idle CPU <1% of one core.
- Retry discovery ≤2 s after due at free capacity/light load.
- ≤2 cores observed model-fixture CPU and ≤120 CPU s complete work, two same-Host rounds.
- p95 durable control acknowledgement ≤1 s with 100 live streams and 100 occupied custody records.
- 0/100/1,000/10,000 Dormant Sessions at fixed capacity.
- Session environment register bounds: 4,096 Sessions, 128 values, 1 MiB; least recently used replaced; a value freed when no entry names it.
- Behavior failure, invalid measurement and target miss are distinct outcomes, reported by `measurement-check`.

These are workload acceptance targets, not runtime admission limits or per-module quotas; the [qualification procedure](../verification/qualification.md#qualification-workload-and-measurement-boundary) is owned by Verification.

#### Descriptor startup capacity

Required: minimum ten-client intake; the budget covers the wake pair, 100 ordinary exchanges, two controls and one discovery, not as runtime quotas; managed auth adds 8 (Linux) or 10 (macOS).
Auth allowances are not a physical peak.
Startup raises only its own soft descriptor limit and never reduces Active Capacity: below the minimum it refuses before the Store lease and names the limit to raise; between minimum and full it starts with reduced intake.
Startup limit fit is verified only on native Linux and macOS; cross-compilation is not equivalent.

#### Transport

Original result and release deadlines use one deadline per population, forwarded through reads and global release: a clean reply at or after the deadline fails, and held cleanup must refuse through the deadline.
Repeat-work footprint is measured on macOS ReleaseSmall, opt-in, and fails above 25,000,000 bytes; it is not the Go repeat-work profile.
Address racing (RFC 8305): a never-answering address is a loopback listener with a full accept queue; name resolution itself is not raced (RFC 8305 section 3).
Proxy tunnel (CONNECT over an `http://` proxy): no `https://` proxy, no proxy auto-configuration or system proxy settings.

#### Scratch and cleanup

The scratch allowance is a startup default of 8 GiB of logical owned bytes; see [shared scratch ownership](#shared-scratch-ownership).
No test fills a real disk.

#### Host startup availability

A signed-out Codex route is not authenticated availability or a successful model call.
Limit and schema refusal takes under 5 s on Linux and Apple Silicon macOS.
An installed upgrade keeps saved work and configuration without replay, and there is no reset policy.
Historical external installers are outside the standalone stable Upgrade guarantee.
Real released cross-wire transitions are not exercised by the inline Upgrade relaunch checks; scroll position intentionally resets.

#### Canonical reads, retained output and SQLite

Checkpoint/reuse is not a hard WAL file-size quota.
A down MCP server is listed by its backoff retry and offered to the next Operation (D110); startup publishes all first lists in one merge, and a clashing name is offered under its prefix with excess tools left out, never refused.
Session sets are intent only; a Host tool-set change neither modifies them nor creates revisions.
Admission alone freezes effective offers, preserving old requests and cache prefixes; K1 child narrowing remains a ceiling.
The restart witness is a Store close and reopen, not a crash.
Missing defaults and unfinished values stay unknown until established; a stop after send is durably indeterminate, a stop before send is cancelled, and neither is retried.
Over-limit replies retain only the marked prefix.
A retention failure keeps the result and does not fence the Host.
Direct stops release unreferenced spills; Session-stop retention follows the settled value.
No OS-crash or power-loss qualification.
Process-crash recovery is tested on a file snapshot of an open Store, not an OS crash; no power-loss test exists.
