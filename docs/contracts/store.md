# Store transactions and representation

Code and tests own the Store; this file keeps only decisions, platform facts and rules no check enforces yet.

## Canonical state and transactions

Canonical relations are the source of truth: no ledger/reducer image, permanent Completion, separate Resolution ID, cached lifecycle phase or shadow frontier duplicates authority.
One meaningful mutation owns one cohesive function.
It validates, reserves custody if admitting execution, then enters `BEGIN IMMEDIATE`, keeping state-dependent checks inside.
Rollback releases unused reservation and grants no dispatch.
Argument checks before the lock return without fencing.
A caller may escalate an ordinary outcome, such as a stale settlement, to a dispatch fence.

## Store format and upgrades

Format 51 is the migration baseline (Divyansh, D204).
A release-shipped step is immutable; a step on main that no release carries may be repaired in place, without asking, when its text cannot run (owner, 2026-11-25).
There is no backward compatibility by default: beyond D204's forward steps, old-Store readers, dual formats and compatibility aliases need Divyansh's explicit authorization.
Backup sidecars block migration because an interrupted older backup can leave a rollback journal that SQLite would replay against a replacement at the same path.
To retry, stop every process using the Store or backup, move the backup and all its sidecars together into a separate directory keeping their filenames, then start the Host again.
On MySQL, backup and schema application are the DB team's job (D203).

MySQL generated-leading and functional partial indexes stay unhinted, since forcing their lowered keys can turn a lookup into a full index scan.
The MySQL admission digest is computed, not stored, so tightening its comparison changes no format.
Unit tests create strict Stores so CI still runs the Host against every constraint.
Multi-primary MySQL is a non-goal; under it a reconnect may rerun a batch an old session still commits, and the fence stops the duplicate while the Host fences.
A ProxySQL front must offer `caching_sha2_password`, which is not its default, and ProxySQL 3.0.5 and older lack a handshake capability the driver requires.
A database team may delete any row of the v1 Store directly, since the plain form has no FOREIGN KEY and Rui ships no deletion command.
Wiring the remaining gone-reference outcomes follows in #2371.

Migration choices a reader of the step text cannot recover:

- Step 63 frees pages that the file keeps until vacuumed.
- Step 69 pins legacy escalation policy; the old rows did not retain their admission-time window, and migration does not claim to recover it.
- `store_meta`'s key CHECK still names `wire_version` after step 74, because narrowing it would rebuild the table on SQLite.
- Steps 75 and 101 match constraints by live catalog name because generated names differ between Stores.
- Content that step 89's deleted rejections referenced stays unreferenced: no step or transition deletes content, and a migration that tried would have to prove no other row shares it.
- Under step 94 an existing detached child starts its own lane, because the Store recorded no fact separating a creation parent from a provenance-only sender ([app lane rule](sessions.md#app-lane)).
- Step 95's Session is not a foreign key: a send to an unknown Session never resolves with an outcome line.
- Step 96 does not carry a hosted web search's saved sentence; old items read "Search the web".
- Step 99 moves a saved failure line into `outcome_report_message`, because a saved line cannot be split back into its parts (Divyansh, 2026-11-28).
- `provider_text` stays, written empty by new refusals, until a later format drops it (#2282 W7).
- Step 105 leaves existing Sessions without a compaction choice record, because earlier formats did not retain whether a value was chosen or defaulted.
- For this release Message inserts also fill the old required key and time columns; the old binding and queue indexes can be removed after a release carries the replacement.
- [Session provenance](sessions.md#session-provenance) owns the creator rules of steps 80 and 88.

The schema writes each closed value set as fixed literals, so the Store format never silently follows a code enum, and changing a set is a format change.
Provider labels and codec names are open by design (Divyansh, 2026-10-31 provider-plugin design).

Some facts are stored although derivable, because they key an index or because the rationale is not recoverable from code:

- `turn.continuation_operation_id` keys the `turn_tool_continuation` partial index, so continuation selection walks only ready Turns; a missed write would leave the Turn waiting forever, hence the full check that fences.
- An Action's `authorized` keys the admission index, which cannot see revisions or decisions; a denial is the `denied` Resolution, kept apart from `authorized` by a CHECK.
- `model_operation.auth_refresh_claimed` exists because without it no rule could allow exactly one refresh per Operation after a refreshed 401 and an intervening transient failure.
- Three partial indexes that are empty in a valid Store let activity revalidation prove that no row lacks its position without reading history.

A retry allowance derives from `attempt_ordinal`, and an Operation's uncertainty from an absent Resolution with a zero `retry_due_at_ms`; neither has a column.
Four lifecycle CHECKs are null-total, because SQLite accepts a CHECK that evaluates to NULL.

Model Operation outcomes record output facts (`answer`, `tool_proposals`, `compacted`) independently of whether the Turn completes or continues.
The Store owns identity, provenance, proposal authentication and atomic publication of immutable neutral items and provider bags with certified public text; tool classification is a pure decision invoked inside that transaction.
Usage counts are the only usage kept; the raw usage report is not retained.
`model_evidence` is one opaque bounded BLOB, and requested identity is never substituted for an absent one.

Recovery is an explicit choice: a compatible build at the original Store path, or back up the stopped Store and select a separate fresh Store ([recovery instructions](../store-reset.md)).
Restoring a backup requires exclusive access to the original path and preserving any replacement Store first.

#### Upgrade

A conversation never projects upgrade progress into its footer.
A background release-watch failure never becomes a requested run's outcome.
Divyansh chose in-place TUI restart on 2026-11-12, superseding manual restart after inline installation.
A client the new Host's protocol excludes writes its remaining guidance to the terminal scrollback before it relaunches.
Shell `rui upgrade` never replaces another terminal's client.
The relaunch handoff is a cross-version contract: the departing binary writes it and the selected binary reads it.
A valid handoff reenters through the startup owner `rui session resume` uses, and can trigger neither fresh-Session admission nor login.
The handoff's `overview` field stays for compatibility and is emitted empty; `line` is kept so an incompatible old-client ending reads `Upgraded to <version>` rather than asking for another restart.
Each eligible Host follows the [detached launch admission contract](host.md#detached-launch-admission), and the coordinator waits for process and runtime/Store lease retirement before starting the target.
Only `host_start.spawn` constructs Host-child argv.
Once accepted, a restart-all batch finishes even if the caller departs, and completes every target after the originating Host stops.
The coordinator pins `self_executable` because Darwin's `std.process.executablePath` follows the launch path again on each call, usually the `~/.local/bin/rui` symlink that publication repoints.
`runtime_directory` alone owns per-user runtime naming.
Legacy flat `<hash>.sock` sockets are never removed.
External historical installers have no serialization or no-downgrade guarantee.
Retained executables keep running processes alive but do not guarantee rollback after Store migration.
The `stable` branch is a compatibility pointer to the last successfully published release, not an integration branch.
Publication signs each release's SHA256SUMS with ML-DSA-87 ([release_signature.zig](../../src/release_signature.zig)) and publishes the signature as `SHA256SUMS.sig`, so an update's authenticity need not rest on the download site's RSA or elliptic-curve certificate.
The seed is held only by the `release` environment, which only `main` may deploy.
Upgrade fetches `SHA256SUMS.sig` beside SHA256SUMS and refuses the candidate as an invalid release, before reading any digest or downloading the archive, unless it verifies against the public key built into Rui (`src/release_signature.key`); a loopback test endpoint verifies against the fixture key instead.
The first install (`curl | sh` or npm) still rests on HTTPS: nothing installed can check a signature yet.
[Issue #523](https://github.com/DivyanshGolyan/rui/issues/523) records the approved decision and unresolved conversion and relocation work; it does not authorize a new migration or reset policy.
Development test Stores and configure captures are recreated for changed formats, not migrated; this does not authorize recreating user Stores.
Pre-provider captures are not accepted or defaulted to Codex.

#### Schema-change rules

Four rules govern each Store format step, so a database team applies few statements and no table copies (issue #2367; owner: Divyansh, 2026-11-26).

1. A new fact goes in a new side table.
2. Once the Host owns closed sets ([column rules](#store-format-and-upgrades)), a new enum value or command kind is a code change, not a format step.
3. A drop or rename ships at least one release after the step that added its replacement (expand, then contract): 9 of the 46 steps before schema 97 reversed an earlier design in one breath.
   No check can judge this; a reader of the step history does.
4. On MySQL a column added to a large table is nullable with no CHECK and no foreign key.
   Measured on MySQL 8.4.13 against a 2,000,000-row table, a nullable `ADD COLUMN` runs `ALGORITHM=INSTANT`, while an inline CHECK, a separate `ADD CHECK` or a foreign key refuses INSTANT (errors 1845 and 1846) and `ADD INDEX` is never instant.

The target after v1 is zero rebuilds.

The Store statement table (`store/rsql_table.zig`) is regenerated with `python3 tests/ci/rsql_table.py generate`; CI's `check` and `fingerprint` gates enforce it.
A stale table only makes statements compile at comptime speed rather than failing, and no release waits on it.

## Store durability

An OS crash or power loss can lose only commits no client, provider or Action has seen, which is the same as crashing before them; every acknowledged commit survives on storage that honors sync.
The database file alone is not a Store: copy or restore the whole Store directory, including any `-wal` file.
No other process, including `sqlite3` or another Host, can read the Store while a Host owns it.

## SQLite and representation

No separate caller SQLite tuning, no artificial database or page-count quota and no emergency reserve.
Large incremental imports must not retain payload-sized dirty-page memory.
Plans never depend on bound values, so a cached statement is never re-prepared; the planner stability guarantee is what the statement cache relies on.
Required features need concrete consumers.

#### Compound Content values

The manifest alone owns part ordering, kind, metadata and count.
A new kind extends the manifest codec, not the schema.
A parts value at an owner that cannot hold parts, such as an assistant entry, an outcome, a rejection or a background notice, fences the Store.
Activity search matches each Text part on its own, charging manifest bytes to the scan budget first; Image bytes are never searched.

#### Canonical content reads and retention

The Store reuses one read-only blob handle only within a locked entry point and closes it before releasing access.
Reader window allocation happens outside Store access, and its failure keeps the original bounded reads rather than fencing the Host.
One hundred such readers own at most 12.5 MiB of additional payload.
Private continuation access remains exclusive to the Operation-bound provider view.
Committed content remains available for saved requests, historical Operation views and recovery; temporary cleanup cannot invalidate it, and V1 selects no canonical-content garbage collection or lease.

#### Connection recovery and representation bounds

Bound query work through indexes and service between transactions, not window-size assumptions.
`SQLITE_LIMIT_VDBE_OP` limits compiled size, not runtime, so its `SQLITE_NOMEM` is not necessarily physical exhaustion.
Derive SQL, row and parameter bounds from actual statements and pinned representation, not workload percentiles or durable-history quotas.
Keep guards until replacement storage or traversal is safe.
Distinguish invariants, fixed consumer boundaries, adjustable resource budgets and verification targets; only the first three reject work.

Host availability takes priority over concurrent intake throughput.
Excess classified requests receive their class-specific public busy response before content acquisition, so control and discovery progress without an unbudgeted socket or eviction of classified work.
No descriptor-credit pool or future-owner reservation is introduced.

Names, references and idempotency keys preserve exact text as specified in [admission terminology](admission.md#names-references-ids-and-idempotency-keys): no trimming, case folding, Unicode normalization or arbitrary whitelist.
The representation layer keeps those distinct scopes rather than treating all keys as one 128-byte class.
Binding and content SHA-256 digests are domain-separated 32-byte values, not authentication.
No generic identifier validator and no silent truncation.
