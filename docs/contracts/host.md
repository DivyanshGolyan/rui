# Host ownership and lifetime

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Platforms and server lifetime

#### Platform capabilities

Support Linux x86-64, Linux ARM64 and macOS Apple Silicon through capabilities, not distribution allowlists.
Minimum OS/kernel/libc follows build/API requirements; incompatibility rejects.
Platform-sensitive changes require affected native checks on both supported systems before merge.
Optional cross-compilation of Linux ARM64 and Intel macOS is experimental and does not extend support.
Keep platform memory metrics and unavailable counters distinct.

| Owner | Selected mechanism |
| --- | --- |
| Transport | Rui's own HTTP/2 client on pinned nghttp2 and OpenSSL; HTTP/1.1 and HTTP/3/QUIC are absent. Name lookup runs on short-lived threads and addresses are raced by family (RFC 8305: the next attempt starts after 250 ms or on failure, two in flight at most). `localhost` is never looked up: it connects only to 127.0.0.1 and ::1, so plain `http://localhost` stays on the machine. `https://` origins tunnel through the `http://` proxy named by `https_proxy`/`HTTPS_PROXY` (a set lowercase name decides, even empty), read once at transport start; loopback and `no_proxy`/`NO_PROXY` hosts connect directly. Any other proxy scheme fails a provider-serving Host's startup with `proxy_unusable` (exit 6) and only disables models.dev discovery on a provider-free Host. Trust: Apple SecTrust on macOS; on Linux `SSL_CERT_FILE`/`SSL_CERT_DIR` when set (an unloadable path fails, never falls back), else the hashed certificate directory, else the CA bundle; explicit `--set network.caFile=PATH` takes precedence. A directory's roots are read only when a peer's chain names one, so a Host parses the few it uses instead of the whole bundle (about 0.7 MB on Linux), and a damaged root fails the first connection needing it as `untrusted_peer` rather than startup, while a missing store still fails startup (Divyansh, 2026-11-12). Missing trust fails; never disable verification. |
| Storage | Bundle pinned thread-safe SQLite with single-owner access and native VFS. Local filesystems only; network/shared-mounted Stores are unsupported. Enable macOS fullfsync. |
| Credentials | One Rui-owned file on Linux and macOS, with ownership/access checks, preserved account binding and atomic refresh; no fallback to Codex CLI state or another backend. The file is readable by same-user programs, including authorized Bash; credentials never enter semantic data, logs or child environments. |
| Files/processes | Configurable disk-backed scratch and installed Bash with optional executable path. Report known memory-backed scratch as incompatible with disk-first guarantees; unknown backing is a deployment assumption. A target-header C shim supplies non-consuming child observation and queued-pipe-byte counts; lifecycle policy stays in Zig. Process-group cleanup promises neither detached-descendant containment nor rollback. |

#### Exclusive Store ownership

On SQLite, `rui host serve` takes an exclusive OS-held Store lock before recovery, stale-endpoint reclamation or dispatch, and keeps it until no dispatch or semantic write is possible.
Locking and pathname Unix-socket discovery share one bounded canonical Store selector, so equivalent paths cannot create two owners.
The selector is at most **492 bytes** so its 504-byte `/rui.sqlite3` path plus SQLite's eight-byte journal suffix fits the pinned Unix VFS 512-byte bound.
A longer raw alias is accepted when the OS resolves it within that bound; canonical overflow rejects before anything has an owner.
No Linux abstract sockets.
PID metadata, socket existence, timeout and absent results prove neither ownership nor effect termination.
Once `rui.lock` exists, a free exclusive lock on the inode its interface directory names and a free legacy `rui.lock` together prove no Host serves that directory.
For this release the residual race is a previous-release Host that creates `rui.lock` after that check, since it does not take the directory's lock.

Remove a Host socket only while holding its interface directory's lock (`host_endpoint`); discovery and startup both reclaim proven-dead endpoints.
Clients never auto-start or touch SQLite, and disconnects or timeouts do not cancel work.

There is no `host.lock`: every Host holds an exclusive flock on its interface directory for life, so two Stores can neither share nor reclaim each other's live endpoint.
A census, a starting Host's neighbour sweep and an occupancy probe also hold that lock, each for a moment, so a starting Host refuses the directory at once only when its socket answers, and waits out any other holder for up to two seconds.
The endpoint has no regular file for an OS temp cleaner to age: macOS clean-tmps and tmp_cleaner delete only regular files and empty old directories, and systemd-tmpfiles spares live sockets and, from v242, locked directories.
A Host refreshes its directory times when it claims, binds and unbinds, so an empty directory is never old while served; a Host stalled between claim and bind for a cleaner's whole age finds it gone and fails with `EndpointLost`.
A previous-release Host does not check the directory's lock, so it must not share a MySQL Store with a current Host, per the no-backward-compatibility policy.

A MySQL Host starts from saved `DIR/host.json` (`rui --store DIR` or `rui host start --store DIR`) or a foreground settings document (`rui host serve --settings -` or `FILE`).
`store.mysql.url` is `mysql://USER:PASSWORD@HOST[:PORT]/DATABASE`, with a Unix socket as an absolute path in place of HOST.
TCP verifies TLS with system trust unless its only query option is `ssl-ca=<absolute PEM path>`, trusted exclusively; unknown or repeated keys, relative paths, `ssl-ca` on a Unix socket and any verification-disabling option are refused (D224).
The URL travels as a literal only on stdin; a document file names a secret source for it, and it never appears in argv or refusal messages.
Parsing wipes all JSON allocations, failed parses included; the handshake wipes its authentication buffer once login finishes or fails.
The Store keeps its own copy of the login for the Host's life, wiped at close, so it can reconnect; TLS trust is loaded at open and retained across reconnects.
An unloadable `ssl-ca` refuses startup with `mysql_unreachable` and a static message that never names the path.

The `store_owner` row owns the Store: open raises its `epoch`, and every write transaction first advances `commit_seq` only where both match what this Host last saw, so a Host that lost the Store fails its next write.
`GET_LOCK` only refuses a second Host on the same database early.
One MySQL server is the one writer: multi-primary topologies, where `GET_LOCK` is local to a member, are unsupported; there, reclaim after a lost COMMIT may rerun a batch an old session still commits, and the fence then stops the duplicate and the Host fences.
Every message starts with its session settings, so none relies on settings an earlier one left on the connection.

When the connection is lost around a COMMIT, the Store reconnects (up to three times, a second apart), ends the old server session with `KILL`, retakes `GET_LOCK`, and reads `store_owner.commit_seq`, which every write transaction advances by exactly one.
Landed is success.
Not landed means nothing was saved: the Store keeps the new connection, gives back the ids the batch took and runs the batch's writes once more, so writers never see the loss.
A second loss in that rerun fences, as does a lost read, which may already have streamed part of its answer.
Only when no reconnect succeeds does the outcome stay unknown (`CommitOutcomeUnknown`).
The transaction is saved once COMMIT's own OK arrives: a loss before it is settled as above, a loss after it keeps the commit and fences, and the batch never reruns.
Row counts are checked inside the message, so COMMIT never saves past a wrong count.
The post-commit dispatch survey rides in the commit message as reads after COMMIT, whole or not at all; a failed survey read fences, and the commit stands.

An admission refusal is one stdout line `{"rui_start_error":{"code","message"}}` and exit 1: `store_locked`, `store_schema_missing`, `store_schema_behind` or a MySQL start refusal (D222).
Refusals precede metadata repair, ownership changes and sender cleanup, and expose no saved values or secrets; MySQL DDL, backup and forward migration stay operator-owned.
Exactly one cause is reported, in order: version/MariaDB (MariaDB wins), read-only replica, `innodb_flush_log_at_trx_commit`, `sync_binlog`, binlog format.
Messages are bounded static text, never server diagnostics, host names, users or URLs.
Readiness and `host_status` also report `innodb_doublewrite`, including `OFF` (D200).
A running Store that fences writes the same envelope with `store_fenced` before shutting down and exits 1 (D211).

Requests use the persistent `store_meta.store_id` (32 lowercase hex characters), never the URL or runtime path.
The id survives a restore to a differently named database, but canonical identity is validated separately: MySQL requires a saved `store_selector` matching the one passed at admission (the database name for a launched Host), so restoring under another database name means updating the saved selector.
A mismatch or malformed saved id refuses startup before any write; a missing selector is repaired atomically with ownership acquisition without changing the id.
An initial MySQL `host_info` probe may send an empty `store` to discover the id; every other request must match it.
An explicit private `interface.dir` selects `interface.dir/rui.sock` (D211); otherwise a short private per-user interface directory derived from the canonical Host directory is used for SQLite and MySQL alike, so long names do not lengthen the socket path.
Host admission, the starter and directory-based clients share that derivation, and clients read saved sources without resolving the MySQL login.
An unsaved Store/interface placement on a detached start is refused when it differs from the saved one; save it with `rui host set`, and pause the Host before changing saved placement.
An unsaved foreground placement keeps its legacy Store-identity route and, for MySQL, the non-secret `RUI_RUNTIME_DIR` socket hint.
An opaque id alone cannot launch a replacement Host; a saved Host directory can.
Bash gets `RUI_STORE` as the selected Host directory when its saved placement reaches this endpoint.
Scratch and diagnostics live in `runtimeDir`.

A detached Host reports `settings_digest`, the SHA-256 of the frozen settings it started with; restart compares it with the target build's check, so a same-build restart happens exactly when saved settings changed.
A foreground `host serve` reports none, and a same-build restart leaves it running as already current.

Host information is a read-only, bounded `/v1/host-info` exchange for the canonical selected Store.
A client first probes the lock without creating a Store or lock: no owner means unavailable even if a stale socket exists.
One absolute probe deadline covers connect through full body, and the parser rejects ambiguous framing.
A complete compatible reply means ready.
The reply comes from Host memory and never touches SQLite; usage readings are owned by [Model I/O](model-io.md).
**Slots in use** (`custody_occupied`) counts held custody records, including detached cleanup, and is what Current reports as `execution.custody_occupied`.
`started_at` is the Host Unix second read once before execution starts and, like every Host time, orders nothing across clock changes.
Missing credentials do not change readiness.
A Host on another wire (such as v0.88.0's wire 22) is never read by ordinary status or client readiness: Upgrade and restart-all observe it through its own executable's `host status` and stop it with `host pause --instance`, so no per-wire decoder exists.

When the current endpoint is absent and the Store is owned, discovery also probes the legacy flat socket.
An owned Store with no usable listener or reply, or a valid bounded 503 capacity/fencing error, is **owned but unavailable** (starting, busy or shutting down; nothing finer); a complete malformed or unknown 503 reply is incompatible, distinct from an access failure.
Lease and socket observations may race replacement, so they are not an ownership certificate and must not authorize effects; after listener closure only the lease can establish ownership, and without it completion is unconfirmed.
Unavailable and owned-but-unavailable never claim outstanding effects have finished.

#### Detached launch admission

`rui host start` attaches to a ready Host without changing it.
When bare `rui` or `host start` finds an older incompatible managed Host and the selected managed installation is the running client, it submits the `host_coordinator` restart-all task scoped to that Store.
The coordinator takes custody once the task is complete, so the handover continues if its caller departs or the retiring Host kills it.
It verifies the Host and sources, checks the target, stops the exact instance and confirms replacement readiness; an unrecognized or unconfirmed owner is never stopped.
A target-check or replacement-start refusal keeps its typed code and message and names its attempt.
An unexpected effect failure is the `faulted` outcome, retaining cause and effect: a fault before the stop leaves the Host running, one from the stop onward is unconfirmed, and restart-all preserves that uncertainty in its exit status, mixed batches included.

Otherwise the starter retains one pointer-stable, wiping-owned unresolved Settings allocation and its provider intent through launch.
The admitted allocation determines local placement and a versioned source-only frame, whose complete composed bound (every typed field, encoding expansion, preset, intent and framing) is checked before directory creation or child launch.
Before serialization the schema owner proves every Secret, vacant slots included, owns no credential bytes and MySQL has no parsed value.
The child decodes through the file-origin schema policy, then applies defaults, credential resolution and service admission; it never reopens saved settings, explicit documents or assignment files.
An omitted provider set stays automatic and an explicit empty one stays none.
Source descriptions freeze the selected environment/file reference, not its future contents or resolved credentials.
The public sources stay in the child's argv as replay provenance only.

A later upgrade deliberately makes a new admission from their then-current contents.
The target's private versioned settings check emits the admitted frame, which the lifecycle holds as opaque wiping-owned bytes across exact retirement and forwards to the same target starter.
Capability and the composed bound are established before stopping: a missing or unsupported private version, including earlier source builds that supported only the public check/start pair, leaves the old Host running, with no mutable-source fallback.
No launch record, registry, Host-info, Store or wire change carries the frame.

A running Host keeps the capacity it started with, across Rui upgrades, until a new Host starts; `execution.backgroundAfterMs` (default 30,000 ms) applies to every live Host-run Action and is a Host startup setting, not a Session setting.
Settings apply only to a new Host: when `host start` finds or loses a race to a ready Host it reports that Host and exits zero, and stderr says so when settings were given.
`host set` or `host unset` against a served Store says the running Host keeps its old settings; `rui host restart --all` restarts a Host whose saved settings changed even on the same build, but a saved `execution.activeCapacity` or `--set` flags need `rui host pause` then `rui host start`.
Startup raises only its own soft descriptor limit and never reduces Active Capacity: it fails before the Store lease, naming the limit to raise, when even minimum intake cannot fit.
The requirement includes 16 descriptors for the open-line pool, outside intake (see [descriptor startup capacity](resources.md#descriptor-startup-capacity)).

| Platform | Detached launch |
| --- | --- |
| Linux | Double fork with `closefrom`. |
| Darwin | Same-executable helper spawned with `POSIX_SPAWN_CLOEXEC_DEFAULT`, `/dev/null` stdin/stdout, startup stderr and an exec-error channel; the helper creates the detached grandchild. Isolation covers handles above a lowered soft FD limit and does not scan a potentially unlimited hard limit. |

The grandchild changes to `/` before exec to release the launcher's cwd (Bash still uses its Session Workspace).
A launcher error can occur after the Host executes, so the CLI leaves execution and readiness unconfirmed and prints an exact Store-specific status command.

Host startup replaces any inherited SIGCHLD disposition, ignore included, with a handler that has `SA_NOCLDWAIT` cleared, before Store ownership or child launch, `host serve` too, so waitable child identities survive until their signaling owners retire.
The handler never reaps; it wakes the execution loop so Bash retirement starts when a command exits.
It also catches SIGINT, SIGTERM and SIGHUP before Store ownership: each is the same asked stop as `host-stop`, applied on the intake loop, and a second changes nothing.
Bash children start with every signal at its default.

Competing launchers may create candidates, but one holds the lease; all probe the winner for up to ten seconds from readiness-check start without killing an unconfirmed owner.
A Host that migrates its Store announces the migration's start and end on its startup channel, and the launcher runs no deadline between the two (the backup takes time proportional to Store size), then ten seconds after the end (`HostStartupWait`).
The interactive launcher shows the start announcement as it arrives.
A launcher still without readiness reports `host_starting`, a wait, never an internal fault.
Each Host-info probe is capped at one second, and these deadlines are separate from [ordinary transport inactivity](cli.md#client-transport-and-observations).
Credentials are not required for managed readiness, and a timeout reports uncertainty, not effect failure or cleanup.

Both platforms inherit the caller's environment unfiltered (macOS allocator defaults still apply at `host serve`).
Exec-channel closure proves only a successful exec, never readiness or Store ownership.
Unsupported Store errors name the Store, observed and supported schema versions, and compatible-build or backup/fresh-Store options; refusal never migrates or deletes work.

After the lease, the Host writes allowlisted startup phase records under its private `diagnostics/` directory (4 KiB records, up to 16 files of at most 8 MiB, 128 MiB total, oldest deleted first) and closes the writer before normal service.
Diagnostics never authorize recovery or contain request or credential bytes, and a failed write disables further writes without affecting service.
Direct `host serve` requires the caller to supply open stdout, and a failed readiness write records failed startup rather than claiming ready; managed launch supplies `/dev/null` and observes readiness through Host-info.

Each serving Host generates a random 128-bit opaque instance identity before advertising readiness; it changes on replacement and has no PID or recovery authority.
Protected exchanges accept an optional lowercase-hex `X-Rui-Host-Instance` header, compared after validating the request but before dispatch; a mismatch returns `host_instance_changed` without mutation.
Omission preserves existing clients, except for Host stop.
A caller retaining the identity still uses the ordinary Store selector, wire checks and command idempotency.

On shutdown the intake owner retires requests not yet handed to local work and retains handed-off work and delivery, while the execution owner drains every process, transport and retained-cleanup owner.
Only after both drain may the Store connection close and the lease release; these owners are the release proof, with no parallel shutdown registry.

#### Infrastructure shutdown

Infrastructure shutdown prevents new effect launches, interrupts supported effects and collects evidence while retaining resources until cleanup is safe.
It is a dispatch fence followed by cleanup, not a promise to let admitted model work finish, and it invents no user stops.

The execution owner suppresses unlaunched work, cancels provider streams and requests Bash termination, then services retirement and retained cleanup in shared passes.
A cancelled provider stream releases its custody at once, so a peer still holding its response cannot delay shutdown, and skips ordinary model settlement; launched Bash keeps its shutdown evidence and settlement policy.
A failed reclamation retains its resources without blocking another effect's termination or independent cleanup.
No second scheduler, shutdown registry or generic effect interface owns these transitions.

If the OS cannot establish effect retirement or reclamation, shutdown has no completion deadline: the Host stays in a low-frequency blocked drain with lease, storage and custody intact.
Forced termination instead loses custody without confirming cleanup, and restart relies on committed uncertainty and owned-leftover cleanup; remote effects and duplicate model cost remain possible.
Orphan tools may keep a bounded unlinked stdin file until exit; replacement Hosts cannot reclaim it and no aggregate scratch bound spans dead-Host generations.

A Host with `interface.lifetime` `stdin` (the TypeScript client's default with `rui host serve --settings -`) has bounded shutdown.
Its starter writes one length-prefixed JSON settings frame to stdin, overlaying defaults and saved settings, with later `--set` assignments overriding its leaves.
The key stays in memory, never on disk, in argv or in the environment.
Presets (at most 64 named complete agent specs, held only in Host memory; D22, D112) may be named and overridden by `start_agent`, which still refuses connection or Workspace fields, including those a preset supplies (D221).
A relative `caFile` resolves against the Host's working directory, which is `/` for Hosts started by bare `rui`, `host start` or upgrade, and an unloadable file never falls back to system trust.
When stdin closes the Host stops as `host-stop` does, and an alarm ends the process 10 seconds later if the drain has not finished, a forced termination as above.
A refusal at open is one `rui_start_error` stdout line (`settings_invalid`, `invalid_preset`, `store_locked` or `proxy_unusable`) with a nonzero exit set by the cause.

`rui host pause` observes the ready Host once, then sends `host-stop` with the observed instance, validated before fencing; a lost reply prints a retry command retaining it, and a replacement returns `host_instance_changed` without action.
Pause affects all work in the Store and records no Session stop, so a later Host resumes from committed facts.
Acknowledgement means a fence was requested, not that effects retired or the lease released.
So pause then probes only the lease, never the Host, for up to `product_defaults.host_shutdown_seconds` (10): a free lease reports `"retirement":"confirmed"` (the old Host let go of the Store, nothing about cleanup), a held one `"unconfirmed"`.
Pause adds no PID signal, force escalation, Session stop or separate shutdown authority.

`rui host pause --drain` (`host_drain.zig` owns the bounds) holds new Turns, then stops the Host through the ordinary stopping path once a pass has been quiet for a second or at the deadline.
Work parked on a person, a held new Turn or a retry past the deadline never holds a drain open, and quiet looks at work holding execution, not work found but not started.
A repeated drain can only bring the deadline earlier, and a plain `host-stop` during a drain stops at once and reports `superseded`.
Any stop record reads as an asked stop, so a fence or crash mid-drain leaves `draining`, which the next start reads as an asked stop and does not start the Host by itself.
The deadline counts awake time, so after a system sleep the CLI's wall-clock wait can end first and report `unconfirmed`.

Holding new Turns (`host-pause`, D193) is a different control, answered from Host memory and idempotent.
While held, Messages are still admitted and queue and running Turns continue, but model admission selects only a Session whose open Turn takes input at its next model call.
Clearing it needs no commit: the next admission pass reads the flag beside the commit generation.
The flag is not saved: a Host starts with it clear.

Peer collaboration has no Rui-owned group lifecycle: operators compose ordinary Session stops over known addresses or stop the entire Host, unrelated work included.
Iterating Session stops is not an atomic group fence, and a stopped Session's address stays reusable.
Host shutdown preserves saved Sessions, history and pending input without inventing Session stops.
No fleet registry, paused-Session phase, mandatory Host per collaboration or cross-Host containment is added.

## Required evidence

### Interface and owner checks

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Store ownership](#exclusive-store-ownership) through listener failure | `admission_integration.sh` (`InjectedListenerFailure`) | A fixed sleep is not ownership evidence |
| [Frozen detached launch](#detached-launch-admission) | Native `host_launch_integration.py frozen-settings`, `upgrade-integration`/`frozen-settings`, `pre-freeze-target` with an actual earlier target, and the `src/host_settings_handoff.zig`, `src/HostLifecycle.zig` and `src/host_start.zig` frozen-settings owner tests | Initial launch consumes admitted A; a later activation (`host restart --all`, the path Upgrade takes after publication) admits new B. References do not freeze credential contents. An invalid saved locator may still prevent later DIR lookup; explicit-source edits do not alter placement. Linux process receipts do not establish Darwin runtime inheritance. |
| Settings admission | `src/host_start.zig` `Host detached check shares source admission then resolves and seals without opening a Store`; SH-47, CLI-26, CLI-18 | Check does not prove Store availability or lock acquisition. The catalog rows own saved-path and refusal cases. |
| Credential locations and fixtures | `src/credential_location.zig`, `src/host_start.zig` and `src/host_settings.zig` credential tests; `tests/integration/settings_integration.py` `credential_location_matrix`, `signin_dispatch_matrix`, `token_endpoint_refusals` | Sign-in admission resolves a path but does not read the file until dispatch. Integration matrices distinguish client/check/start and dispatch; these tests are evidence to run, not a claim of execution here. |
