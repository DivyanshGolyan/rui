# Store transactions and representation

## Accepted contract

### Canonical state and transactions

Canonical relations are the source of truth, not a second lifecycle image: no ledger/reducer image, permanent Completion, separate Resolution ID, cached lifecycle phase or shadow frontier duplicates authority.
Owner of the constraints: `src/store/schema.zig`.

One meaningful mutation owns one cohesive function.
It validates, reserves custody if admitting execution, then enters `BEGIN IMMEDIATE`; state-dependent checks stay inside, and only after commit may it release the consequence.
Rollback releases unused reservation and grants no dispatch.

Every Store entry point runs its locked body through one canonical access that declares the body's ordinary outcomes; a declared outcome the body cannot return fails to compile.
The Store returns ordinary outcomes unchanged and fences itself on every other error from the body, including a failed SQLite step.
Argument checks before the lock return without fencing.
A caller may escalate an ordinary outcome, such as a stale settlement, to a dispatch fence; a public read never does: it answers its ordinary refusal (such as `ContentIsParts`), and dispatch fences only when the Store has fenced itself.

### Store format and upgrades

Format 51 is the migration baseline (Divyansh, D204): an earlier Store is rejected as unsupported and needs a compatible build or a separate fresh Store.
Every later format change ships one forward step in `schema.migrations` for SQLite and MySQL; the build and `tests/ci/test_store_schema_version.py` enforce the step's shape and immutability.
Nothing checks a migration step against a Store a released build wrote.
Each format PR appends its own version and step; digests already on main are immutable (D226).
A step a release shipped is immutable; a step on main that no release carries may be repaired in place, without asking, when its text cannot run (owner, 2026-11-25).
There is no backward compatibility by default: beyond D204's forward steps, old-Store readers, dual formats and compatibility aliases need Divyansh's explicit authorization.
An unsupported Store fails promptly in foreground and detached startup, naming the Store, found and supported versions and recovery options, without modifying saved work.

A SQLite Store takes each pending step at open in one transaction that also sets its format.
It commits only when every foreign key holds and every object's text equals a fresh bootstrap's; otherwise nothing changes and the Store is refused.
Before the migration starts, the Host backs the Store up without an approval prompt.
The backup is published as `<name>.backup` only after the Host syncs the copy, and migration starts only after the backup's parent directory is synced.
An existing `<name>.backup-journal`, `<name>.backup-wal` or `<name>.backup-shm` makes the Host refuse migration and leave the backup and its sidecars untouched: an interrupted older backup can leave a rollback journal that SQLite would replay against a replacement at the same path.
To retry, stop every process using the Store or backup, move the backup and all its sidecars together into a separate directory keeping their filenames, then start the Host again.
The backup stays until a later migration replaces it or the user deletes it.
On MySQL, backup and schema application are the DB team's job, and Rui runs no DDL there (D203).

The typed statement marker `@index(name)` renders as `INDEXED BY name` on SQLite.
On MySQL it renders as `FORCE INDEX (name)` only for an index on real columns; generated-leading and functional partial indexes stay unhinted, since forcing their lowered keys can turn a lookup into a full index scan.
The MySQL admission digest is computed, not stored, so tightening its comparison changes no format.

A new Store is created in the plain form: no CHECK and no FOREIGN KEY.
Unit tests create strict Stores, so CI still runs the Host against every constraint.
Format 100 migrates a SQLite Store and format 102 a MySQL Store to the plain form; open admits either form on both engines and refuses a Store with only some constraints dropped.
On MySQL the plain form keeps an index for each strict foreign key, so both forms have the same catalog and query plans.
`rui store check` runs one read-only count per rule or reference; with `--engine mysql` it only prints the statements, and the Host never connects to a MySQL Store for the check.
Composed forward MySQL migrations from a format are printed for the DB team and never applied (D223).
Multi-primary MySQL is a non-goal; under it a reconnect may rerun a batch an old session still commits, and the fence stops the duplicate while the Host fences.
A ProxySQL front must offer `caching_sha2_password`, which is not its default, and ProxySQL 3.0.5 and older lack a handshake capability the driver requires.

A database team may delete any row of the v1 Store directly, since the plain form has no FOREIGN KEY and Rui ships no deletion command.
A gone reference target has a typed outcome and is never `CorruptStore`; references without one (`gone.undecided`) still read as corruption.
A forward or owed-stop link whose endpoint Session is gone is absent: it is never picked or delivered and owes its target no work.
A forward already delivered stays in the target's feed, and the Host queues no forward to a gone parent.
An owed stop whose cause alone is gone still stops its child.
Wiring the remaining outcomes follows in #2371.

Migration choices a reader of the step text cannot recover:

- Step 63 deletes saved raw usage reports; the file keeps the freed pages until vacuumed.
- Step 69 freezes each Operation's context window, backfilled from the settings revision's model and the pre-change shipped snapshot (128,000 when absent).
  This pins legacy escalation policy; the old rows did not retain their admission-time window, and migration does not claim to recover it.
- Step 74 deletes the saved wire label (Divyansh, 2026-11-13); `store_meta`'s key CHECK still names `wire_version`, because narrowing it would rebuild the table on SQLite.
- Steps 75 and 101 drop or resolve CHECKs and foreign keys by the name the live MySQL catalog gives them, because generated names differ between Stores; an absent or ambiguous match refuses before DDL.
- Step 89 deletes saved `incomplete_initial_configuration` rejections.
  The content they referenced stays unreferenced: no step or transition deletes content, and a migration that tried would have to prove no other row shares it.
- Step 94 gives each existing Session its root's lane.
  An existing detached child starts its own lane, because the Store recorded no fact separating a creation parent from a provenance-only sender ([app lane rule](sessions.md#app-lane)).
- Step 95 backfills outcome lines of succeeded `message_agent` and `start_agent` calls.
  Its Session is not a foreign key: a send to an unknown Session never resolves with an outcome line.
- Step 96 does not carry a hosted web search's saved sentence; old items read "Search the web".
- Step 99 moves a saved failure line into `outcome_report_message`, because a saved line cannot be split back into its parts (Divyansh, 2026-11-28).
- Step 101 does the same for a refused effort change in `session_change_report`.
  `provider_text` stays, written empty by new refusals, until a later format drops it (#2282 W7).
- Step 105 leaves existing Sessions without a compaction choice record, because earlier formats did not retain whether a value was chosen or defaulted.
- Step 106 splits Message admission into `session_admission` and `message_admission`.
  For this release Message inserts also fill the old required key and time columns; the old binding and queue indexes can be removed after a release carries the replacement.
- [Session provenance](sessions.md#session-provenance) owns the creator rules of steps 80 and 88.

A column's own value rules (an integer range, an octet length, a closed tag set, a charset or an initial) are values of its `schema.Column`, so one rule renders the CHECK and is evaluated by `column_rules.accepts` before any statement is sent.
The check covers an argument that is by itself an INSERT value, an INSERT ...
SELECT list item or an UPDATE assignment; a value written inside an expression keeps only its CHECK.
The schema writes each closed value set as fixed literals, so the Store format never silently follows a code enum, and changing a set is a format change.
Provider labels and codec names are open by design (Divyansh, 2026-10-31 provider-plugin design): the schema checks their syntax, and a Host refuses a label or codec it does not serve.
A revision pins its codec and options as part of its immutable binding; a read for a revision whose codec or options this Host cannot build fences rather than re-encoding under another grammar.

Some facts are stored although derivable, because they key an index or because the rationale is not recoverable from code:

- `turn.continuation_operation_id` keys the `turn_tool_continuation` partial index, so continuation selection walks only ready Turns.
  When neither selection finds work, the Store checks every active Turn against the predicate and fences on disagreement, because a missed write would leave the Turn waiting forever.
- An Action's `authorized` keys the admission index, which cannot see revisions or decisions.
  A denial is the `denied` Resolution, which a CHECK keeps apart from `authorized`.
- `model_operation.auth_refresh_claimed` exists because without it no rule could allow exactly one refresh per Operation after a refreshed 401 and an intervening transient failure.
- Three partial indexes that are empty in a valid Store let activity revalidation prove that no row lacks its position without reading history.

A retry allowance derives from `attempt_ordinal`, and an Operation's uncertainty from an absent Resolution with a zero `retry_due_at_ms`; neither has a column.
Four lifecycle CHECKs are null-total, because SQLite accepts a CHECK that evaluates to NULL.

Model Operation outcomes record output facts (`answer`, `tool_proposals`, `compacted`) independently of whether the Turn completes or continues.
Provider adapters own grammar and interpretation.
The Store owns identity, provenance, proposal authentication and atomic publication of immutable neutral items and provider bags with certified public text; tool classification is a pure decision invoked inside that transaction.
Usage counts are the only usage kept; the raw usage report is not retained.
Served-model observations are one opaque bounded `model_evidence` BLOB the Store persists without interpreting provider grammar; requested identity is never substituted for an absent one.

Recovery is an explicit choice: a compatible build at the original Store path, or back up the stopped Store and select a separate fresh Store.
Rui never automatically recreates an incompatible Store; the [recovery instructions](../store-reset.md) leave the original untouched.
Store identity binds the canonical original path; moving or copying its directory does not relocate that identity, and a SQLite selector mismatch refuses startup with `store_identity_mismatch` (exit 6) without changing it.
Restoring a backup requires exclusive access to the original path and preserving any replacement Store first.
Installation alone does not open the Store for writes, migrate it, reset it or change credentials.
Unequal formats are not necessarily incompatible: the schema owns `migration_baseline` and the current format, and version punctuation does not establish the supported range.
With candidate facts absent, the installer's compatibility report says unknown and never starts a candidate Host to probe.

#### Upgrade

`rui upgrade` replaces an eligible managed released selection with the latest published stable release, then restarts every running same-user Host through the restart-all core that `rui host restart --all` uses.
`--check` is read-only and starts no Host.
The sidebar version button and the Settings Version row start the same run, which the overview owns (`session_upgrade.Upgrade`).
A conversation never projects upgrade progress into its footer, and after a run that does not relaunch it holds its Host requests until it has re-read its Session.

`ReleaseWatch` checks at TUI start and every 50 to 70 minutes, and offers only a release strictly newer than the running build.
A requested upgrade never takes the watch's answer, because that may be hours old: it reads the release itself.
A background failure never becomes the request's outcome.
Esc cancels while the run checks or prepares, and not once publishing starts, which is not rolled back.

Divyansh chose in-place TUI restart on 2026-11-12, superseding manual restart after inline installation.
A run that installs a different Rui leaves the terminal through its ordinary restoration path, and the CLI replaces its process image with the published selection's `bin/rui`, never via PATH or the old executable.
It reopens the overview or the same conversation on the old client's canonical Store, keeping `--connection`, `--model` and every per-Session draft.
A run relaunches into the selected build whenever this window does not already run from it.
Unresolved capture or recovery handles, a failed save, a retained cleanup path, a run failure or activation guidance that applies to this window prevent relaunching a compatible client.
A client the new Host's protocol excludes relaunches anyway, after writing its remaining guidance to the terminal scrollback; its recovery hold applies only when handoff or replacement failed.
Shell `rui upgrade` never replaces another terminal's client.

The relaunch handoff is a cross-version contract: the departing binary writes it and the selected binary reads it.
`RUI_RELAUNCH` must name an absolute `HOME/.rui-relaunch/<32 hex digits>.json` file in a current-user 0700 directory, with a current-user 0600 regular file of one link and no symlink followed.
The startup owner unlinks the file before accepting its contents, and ignores missing, unreadable, malformed, unsupported-version or other-Store handoffs.
A valid handoff reenters through the startup owner `rui session resume` uses, and can trigger neither fresh-Session admission nor login.
Version 1 JSON is pinned in `relaunch_handoff.zig`.
Its `overview` field stays for compatibility and is emitted empty; `line` is kept so an incompatible old-client ending reads `Upgraded to <version>` rather than asking for another restart.

Publication and restart are separate steps composed by a thin coordinator.
Under its publication lock, `Installation` records the receipt's `selected_after` and `selected_version` from the same chosen build; every versioned result uses that receipt version, even if restarting Hosts fails.
Upgrade revalidates the pinned build against the receipt, never selects through PATH, and calls the restart-all owner once.
Publication is never rolled back for a restart failure: failed or unconfirmed Hosts yield `host_restart_failed` (operate, exit 6) after reporting the publication, unsupported Hosts are explained successful skips, and unknown future refusal codes never become success.
Each eligible Host follows the [detached launch admission contract](host.md#detached-launch-admission), and the coordinator waits for process and runtime/Store lease retirement before starting the target.
Only `host_start.spawn` constructs Host-child argv.
A replacement race, failed stop or start, or unsupported launch configuration must never blindly stop another process; it is reported as installed but not activated or unconfirmed.
Source and release installers invoke the newly published `rui host restart --all`; its failure prints a receipt and note without failing or undoing installation.
`--all` is required; per-Store restart selection is not exposed.
The TUI derives compatibility from the selected Store's Host outcome.
Guidance attributed solely to other Stores neither holds the window nor prints during an otherwise quiet relaunch; guidance from the selected Store, an unverified Store or a failed restart batch still applies.

`host_coordinator` owns restart-all in fresh processes that leave the inherited session before accepting a task.
Once accepted, the batch finishes even if the caller departs, and completes every target after the originating Host stops.
The coordinator runs the executable `self_executable` pinned at process start, because Darwin's `std.process.executablePath` follows the launch path again on each call and that path is usually the `~/.local/bin/rui` symlink publication repoints.
`tests/ci/platform_boundary.py` refuses any other reader.

Host discovery: `runtime_directory` alone owns per-user runtime naming, and `host_endpoint` owns the interface directories and their census.
Only a free, verified interface directory lock proves a Host dead.
The Store lease is never endpoint liveness and never authorizes removing a socket; legacy flat `<hash>.sock` sockets are never removed.
Failed transport alone never establishes absence: the Host unions socket discovery with same-user process hints and retries transient refusal briefly before concluding anything.
Unreadable identities are reported rather than guessed; relative or unavailable Store hints grant no activation authority.

`host_restart_all` observes and activates one Host at a time through `HostLifecycle`, requiring the same discovered instance, and keeps no Host registry or mirrored launch policy.
A new ready instance on the socket whose executable has the target version counts as restarted even if a concurrent starter won.
Already-target and newer Hosts stay untouched.
Unknown managed, ineligible and foreign builds stay application-owned; unsupported launches keep running with their reason.
Installation eligibility requires a selected managed release regardless of the running Host's build kind; a source Host newer than that release is superseded without interruption.

Lifecycle control observation is separate from ordinary client readiness.
A Host on another wire is observed through its own executable (`<exe> host status --store DIR`) whatever wire its envelope carries; the envelope's version is never checked against ours, and control facts from another wire never grant Session access.
For a different wire, only complete proof (target public status with instance, Store and capacity facts, bracketed by matching authenticated peer generations) permits `client_incompatible` success; negative observations, unknown envelopes and version or instance mismatches never do.
Malformed or unknown envelopes, an unreadable executable and a failing `host status` grant no authority and leave the Host running.
Targets with no check are refused before stop.
MySQL follows ordered stop then start: the replacement's own Store lock acquisition proves database ownership, not runtime retirement, and a typed start failure does not abandon later batch entries.
When a handoff or replacement failure prevents relaunch, a client that cannot speak the new Host's protocol keeps its draft and unresolved handles in a local recovery hold rather than reattaching or resending work.

`src/Installation.zig` is the sole final publication owner; source and release shell installers invoke the same staged native helper.
Release discovery follows the redirects from `https://ruicode.com/releases/latest` one hop at a time, without loading the GitHub tag page or its rate-limited JSON API; the archive must appear exactly once in the SHA256SUMS that pins the candidate before download.
Publication signs each release's SHA256SUMS with ML-DSA-87 ([release_signature.zig](../../src/release_signature.zig)) and publishes the signature as `SHA256SUMS.sig`, so an update's authenticity need not rest on the download site's RSA or elliptic-curve certificate.
The seed is held only by the `release` environment, which only `main` may deploy.
Upgrade fetches `SHA256SUMS.sig` beside SHA256SUMS and refuses the candidate as an invalid release, before reading any digest or downloading the archive, unless it verifies against the public key built into Rui (`src/release_signature.key`); a loopback test endpoint verifies against the fixture key instead.
The first install (`curl | sh` or npm) still rests on HTTPS: nothing installed can check a signature yet.
`upgrade_process.Download` owns the curl options for CLI and terminal upgrades: one 300-second deadline across at most two attempts.
Only curl exit 6 or 28 permits one IPv4 retry, and only with at least 10 seconds left on the deadline; cancellation, signals, HTTP and certificate errors and exhausted deadlines never retry, and recovery changes neither system DNS nor certificate verification.
The released shell installer applies the same rule.
A final nonzero curl exit is a download failure distinct from validation or preparation failure; nothing has been published.
A permanent prefix-scoped lock serializes participating writers, with managed-eligibility and numeric release-order checks under it.
External historical installers have no serialization or no-downgrade guarantee.
Automatic upgrade refuses selected source and unknown-identity builds; the standalone release installer can intentionally convert them without overwriting application-owned commands.
Retained executables keep running processes alive but do not guarantee rollback after Store migration.

A release version has the form `0.S.N`: `S` is the released commit's `schema_version` and `N` counts earlier releases with that schema.
The release workflow publishes qualified `main` commits, and versions never decrease.
The `stable` branch is a compatibility pointer to the last successfully published release, not an integration branch.
A build reports `unreleased` unless its commit has a matching release tag.
[Issue #523](https://github.com/DivyanshGolyan/rui/issues/523) records the approved decision and unresolved conversion and relocation work; it does not authorize a new migration or reset policy.

Development test Stores and configure captures are recreated for changed formats, not migrated; this does not authorize recreating user Stores.
The Store keeps no wire label (format 74): client and Host compare the wire the running Host reports in `host_info` and refuse each other as incompatible, so a wire change needs no format step.
Pre-provider captures are not accepted or defaulted to Codex.

#### Schema-change rules

Four rules govern each Store format step, so a database team applies few statements and no table copies (issue #2367; owner: Divyansh, 2026-11-26).

1. A new fact goes in a new side table.
   A step adds no column to `core_command`, `model_operation`, `tool_record` or `message_admission`, the four tables rebuilt most often.
   `tests/ci/schema_rules.py check` fails a step this branch adds or edits that does.
2. Once the Host owns closed sets ([column rules](#store-format-and-upgrades)), a new enum value or command kind is a code change, not a format step.
3. A drop or rename ships at least one release after the step that added its replacement (expand, then contract): 9 of the 46 steps before schema 97 reversed an earlier design in one breath.
   No check can judge this; a reader of the step history does.
4. On MySQL a column added to a large table is nullable with no CHECK and no foreign key.
   Measured on MySQL 8.4.13 against a 2,000,000-row table, a nullable `ADD COLUMN` runs `ALGORITHM=INSTANT`, while an inline CHECK, a separate `ADD CHECK` or a foreign key refuses INSTANT (errors 1845 and 1846) and `ADD INDEX` is never instant.
   The schema still renders every column's rules as CHECKs, so until the v1 rebaseline that removes them (epic #2364) a format step cannot follow this rule, and the scoreboard counts the copy-forcing column adds.

`python3 tests/ci/schema_rules.py scoreboard` counts, per release and for unreleased main, the SQLite table rebuilds and the MySQL statements and copy-forcing column adds a step costs.
The target after v1 is zero rebuilds.

The Store statement table (`store/rsql_table.zig`) is regenerated with `python3 tests/ci/rsql_table.py generate`; CI's `check` and `fingerprint` gates enforce it.
A stale table only makes statements compile at comptime speed rather than failing, and no release waits on it.

### Store durability

One thread at a time holds the Store: its connection, its scratch and its id allocator.
A caller that finds it busy queues and sleeps.
The holder runs queued requests in arrival order, at most 64 for others before handing the Store to the next waiter, so each waiter wakes once, with its answer.
Writes the holder runs back to back share one transaction: each later write runs in a savepoint so a failing write rolls back alone, and no caller hears its answer until the batch's COMMIT.
A failed COMMIT fences the Store, and every write in the batch hears it fenced.
A Message's commit callback runs once the batch's COMMIT succeeds, before any of its writers hears an answer.
A dispatch check is never run for its caller: the holder hands that caller the Store and keeps it until the Attempt or Action has launched, so no stop commits between the check and the launch.

The WAL is synced before anything outside the execution loop can observe a commit: before another thread hears any answer, and before the loop hands the Store to a launch of a model call or Action.
One sync covers every earlier commit because the WAL is append-only, so settlements and admissions in one stretch share a sync ([#2086](https://github.com/DivyanshGolyan/rui/issues/2086)).
An OS crash or power loss can therefore lose only commits no client, provider or Action has seen, which is the same as crashing before them; every acknowledged commit survives on storage that honors sync.
A failed sync fences the Store, like a failed COMMIT.
A crash leaves committed frames only in the WAL until the next open replays them, so the database file alone is not a Store: copy or restore the whole Store directory, including any `-wal` file.

Exclusive locking means the Host holds the database file lock from its first read until close, so no `-shm` file exists.
No other process, including `sqlite3` or another Host, can read the Store while a Host owns it.

### SQLite and representation

Enforce a finite internal SQLite heap, deriving cache, window and statement capacities against whole-Host targets.
No separate caller SQLite tuning, no artificial database or page-count quota and no emergency reserve.
Large incremental imports must not retain payload-sized dirty-page memory.
Verify effective spill, cache and heap enforcement, not merely setter success.
Plans never depend on bound values, so a cached statement is never re-prepared; the planner stability guarantee is what the statement cache relies on.
Required features need concrete consumers.

#### Compound Content values

A value-holding owner names one Content row, whose form is bytes or parts.
Existing rows and every value containing exactly one Text part use bytes, keeping their identity and semantic digest.
A parts value is public and holds 1 to 1,500 ordered Text or Image parts, each naming ordinary public bytes Content.
A saved refusal retains its original input as primary content and any diagnostic as secondary; legacy refusals whose input was not retained leave it unavailable.

The parts payload is a canonical manifest (each entry's kind, byte length, digest and kind metadata, then the entry count), identified in the `rui/input-parts/v1` domain.
The id-only `content_part` index only keeps each part alive with foreign keys; the manifest alone owns ordering, kind, metadata and count.
A Cursor certifies the manifest and each part before yielding any part, and inconsistency fences the Store.
A new kind extends the manifest codec, not the schema.

Every public reader projects a stored value through one rule, without reading the manifest: a bytes row is its text identity, and a parts row is its identity with the Session-scoped owner of its parts (the Message admission, or the Action when its own tool result carries the parts).
A parts value at an owner that cannot hold parts, such as an assistant entry, an outcome, a rejection or a background notice, fences the Store.
Public byte identity and metadata routes return `ContentIsParts` for a parts value.
Activity search matches each Text part on its own, charging manifest bytes to the scan budget first; Image bytes are never searched.

#### Canonical content reads and retention

A canonical Content Reference is a durable identity, not an open file or transferable SQLite handle, and adapters receive no SQLite connection.
The Store reuses one read-only blob handle only within a locked entry point and closes it before releasing access.
Logical readers retain identities, copied windows and decoding cursors, never SQLite handles or read transactions across socket delivery, callbacks or preparation yields.
For streaming content longer than 1 MiB, each reader optionally owns one 128 KiB heap window of copied source bytes, never shared.
Allocation happens outside Store access, and its failure keeps the original bounded reads rather than fencing the Host.
One hundred such readers own at most 12.5 MiB of additional payload.
Explicit range reads fetch only the requested bounded window.
Private continuation access remains exclusive to the Operation-bound provider view.

Committed content remains available for saved requests, historical Operation views and recovery; temporary cleanup cannot invalidate it, and V1 selects no canonical-content garbage collection or lease.
Read failures cannot masquerade as EOF or a successful prefix; missing or corrupt required content follows the Host-wide storage-fault boundary.
A traversal from the start hashes what it reads and checks the digest at the end under the same Store access as the final read.

#### Connection recovery and representation bounds

After a transaction error, resolve rollback and confirm autocommit before reuse; uncertain connections cannot continue.
Bound query work through indexes and service between transactions, not window-size assumptions.
`SQLITE_LIMIT_VDBE_OP` limits compiled size, not runtime, so its `SQLITE_NOMEM` is not necessarily physical exhaustion.

Derive SQL, row and parameter bounds from actual statements and pinned representation, not workload percentiles or durable-history quotas.
Keep guards until replacement storage or traversal is safe.
Distinguish invariants, fixed consumer boundaries, adjustable resource budgets and verification targets; only the first three reject work.

Before Store ownership or readiness, the Host observes inherited descriptors and `RLIMIT_NOFILE` and computes its simultaneous requirement with checked arithmetic (owner: `src/descriptor_capacity.zig`).
Host availability takes priority over concurrent intake throughput.
Startup raises a low soft limit toward the requirement without raising the hard limit.
If the OS still cannot supply the default burst of 100 ordinary clients, the Host selects the largest fitting ordinary intake capacity, with a minimum of 10, leaving execution capacity unchanged: a lower ceiling reduces intake, never Active Capacity.
Excess classified requests then receive their class-specific public busy response before content acquisition, so control and discovery progress without an unbudgeted socket or eviction of classified work.
Below the minimum, startup fails promptly with `RLIMIT_NOFILE`, capacity and remediation guidance, which detached startup must surface rather than hide behind readiness uncertainty.
No descriptor-credit pool or future-owner reservation is introduced.

Names, references and idempotency keys preserve exact text as specified in [admission terminology](admission.md#names-references-ids-and-idempotency-keys): no trimming, case folding, Unicode normalization or arbitrary whitelist.
The representation layer keeps those distinct scopes rather than treating all keys as one 128-byte class.
Binding and content SHA-256 digests are domain-separated 32-byte values, not authentication.
No generic identifier validator and no silent truncation.
