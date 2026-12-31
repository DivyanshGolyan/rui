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

MySQL indexes `created_at` and `updated_at` alone on every table that carries them, a database team's rule; SQLite indexes neither, because no SQLite statement filters or orders by them and each index costs a write per row.
MySQL generated-leading and functional partial indexes stay unhinted, since forcing their lowered keys can turn a lookup into a full index scan.
The MySQL admission digest is computed, not stored, so tightening its comparison changes no format.
Unit tests create strict Stores so CI still runs the Host against every constraint.
Multi-primary MySQL is a non-goal; under it a reconnect may rerun a batch an old session still commits, and the fence stops the duplicate while the Host fences.
A ProxySQL front must offer `caching_sha2_password`, which is not its default, and ProxySQL 3.0.5 and older lack a handshake capability the driver requires.
A database team may delete any row of the v1 Store directly, since the plain form has no FOREIGN KEY and Rui ships no deletion command.
Wiring the remaining gone-reference outcomes follows in #2371.

Migration choices a reader of the step text cannot recover:

- The old directory, digest and key stay together in a historical origin tied to the Session's birth.
  A saved creation receipt can still report the original path.
  New Sessions have no such origin, and current settings and listings never consult it.
  Stored missing-setting masks retain their original bit assignments, including bit 1 for `workspace`.
  A new Turn in an older Session can proceed after the directory disappears.
- Step 63 frees pages that the file keeps until vacuumed.
- Step 69 pins legacy escalation policy; the old rows did not retain their admission-time window, and migration does not claim to recover it.
- Steps 75 and 101 match constraints by live catalog name because generated names differ between Stores.
- Content that step 89's deleted rejections referenced stays unreferenced: no step or transition deletes content, and a migration that tried would have to prove no other row shares it.
- Under step 94 an existing detached child starts its own lane, because the Store recorded no fact separating a creation parent from a provenance-only sender ([app lane rule](sessions.md#app-lane)).
- Step 95's Session is not a foreign key: a send to an unknown Session never resolves with an outcome line.
- Step 96 does not carry a hosted web search's saved sentence; old items read "Search the web".
- Step 99 moves a saved failure line into `outcome_report_message`, because a saved line cannot be split back into its parts (Divyansh, 2026-11-28).
- `provider_text` stayed, written empty by new refusals, until the Session settings fold dropped it with `session_change` (#2282 W7).
- Step 105 leaves existing Sessions without a compaction choice record, because earlier formats did not retain whether a value was chosen or defaulted.
- For this release Message inserts also fill the old required key and time columns; the old binding and queue indexes can be removed after a release carries the replacement.
- Step 107 assigns historical SQLite search entries a Store-wide order from saved publication times, breaking ties by Session reference and Activity position. Format 106 did not record a Store-wide publication order.
- [Session provenance](sessions.md#session-provenance) owns the creator rules of steps 80 and 88.
- The step that creates `identity_mark` leaves it empty, and each engine's open writes its row from each table's highest row, because a MySQL Store a database team creates from the DDL has no bootstrap of its own (Divyansh chose the persisted high-water mark, 2026-12-07).
- The step that creates the single-row `store` table folds `store_meta`, `store_owner`, `identity_mark`, `host_tool_set`, `model_catalog_source` and `corpus_checkpoint` into it and drops them in the same step (#2369). Each mark starts at the larger of the old mark and its table's highest row. A MySQL Store whose `store_meta` lacked an id or selector gets a fresh id and its database's name, as an open of a row-less Store would.
- The step that creates `store_lane` moves `commit_seq` and the identity marks from `store` into lane 0's row, so each MySQL lane counts its commits on a row no other lane writes.
- The step that creates `command` folds `core_command`, `session_stop` and the six per-kind command tables into one row per idempotent request, moves command-sourced Action stops out of `action_stop`, and drops the old tables in the same step (#2369). A per-kind or stop row whose `core_command` row was already deleted is dropped with its table, because a reader of it answered gone before. A Turn, Operation or Action id is stored as the two's-complement signed integer of its unsigned wire value. `command_key` stays the unique request key, because the wire names a command by it; the tables that refer to a command by key keep doing so until their own fold.
- The step that creates `admission` folds `session_admission` and `message_admission` into one row per input demand, and the step's `context_capture` folds `message_skill` and `agents_md_capture` into one row per captured file; both drop the old tables in the same step (#2369). Admission ids are unchanged, since stop and Turn cutoffs compare them, and captures take no admission id. A migrated skill takes a capture sequence after its Session's AGENTS.md captures, and its Message's admission time as its own. An admission left with neither a Message nor a retry, or a skill whose Message is gone, is dropped, because a database team's deletion already left it without meaning.
- The step that folds Session settings makes `session_revision` the only owner of each revision's settings and drops `session_change`, `session_metadata`, `session_compaction_instructions`, `session_pin`, `session_compaction_choice`, `history_import` and `history_import_turn` in the same step (#2369). Each revision takes the compaction instructions and metadata in effect at it, the settings it changed as one bit per revision tag beside the change's Activity position and time, and its effort refusal's Operation, position and time. A revision's change rows shared one position and time and were numbered lowest tag first, so the bits give back each row's ordinal. `session` takes its pin, compaction choice and history import, and `turn` marks an imported Turn. A row whose Session or revision was already deleted is dropped with its table. The head settings stay on `session`, because the Overview, the archived window and the chat-name search read them in one row.
- A MySQL Store whose `store` row a database team deletes gets a new row at the next open: a fresh Store id, the connected database as selector, epoch restarting at 1, each mark at the larger of the lane's old mark and its table's highest row, and provider model facts set to generation 0, which no refresh uses, since generations restart (#2371). A SQLite Store without its row refuses to open, as it refused missing format metadata before.
- Step 179 copies only active `model_fact` rows with `openai_listed` into `provider_model_fact`. The old format did not identify the other providers. A nonempty legacy generation covers OpenAI only, so other providers use the bundle until a full refresh. A saved empty generation still covers every provider. A missing generation covers none. The old rows remain, and the first refresh requests the full catalog rather than reusing a validator for the old projection.
- Step 180 drops the single-column `created_at` and `updated_at` indexes on SQLite and leaves MySQL's.
- Step 186 drops `model_fact`, `model_output_part`, `session_state.state_version`, `session_revision.codec_options` and the Session's import lost-call, dropped-reasoning and begin-time columns. Only a damage check read any of them: a revision with saved codec options, which no release wrote, gets the codec `unsupported` and stays refused.
- Step 187 copies each failure report's four columns on `turn` and `model_call` into one versioned JSON column, `outcome_report` or `refusal_report`. The four stay, unread and unwritten, until a later release drops them.
- Step 188 drops `session_state.open_action_count`, `model_call.response_id`, `context_capture.recorded_at`, `model_output_item.replay_omits_reasoning_text`, `model_output_item.part_count` and the `turn_outcome_unpositioned` index. Nothing shipped read them; `session_state.detail` holds the open-action count and `conversation_entry` keeps its own copies of the two item facts.
- Step 189 copies the server task handle on `action_operation` into one versioned JSON column, `task`, and the replay facts `missing_settings`, `decision`, `pinned`, `selection` and `selection_position` on `command` into `reply`. Divyansh allowed that one new column on `command` on 2026-12-26. The old columns stay, unread and unwritten, until a later release drops them; the CHECKs that required them go.
- Step 190 drops the columns steps 187 and 189 copied into `turn.outcome_report`, `model_call.refusal_report`, `command.reply` and `action_operation.task`, and the Session settings that the head `session_revision` row holds.
- Step 202 drops `session_workspace_list`, `context_capture_directory` and the second copy of `created_seq` in `session_origin`.
  Only the retired scoped list and live capture lookup needed those indexes. MySQL keeps both digests as `VARBINARY(32)` even without the indexes.
  Creation replay checks the saved path against its digest and bounds its original key by the Session's publication sequence.
  History reads check the same directory and skill fields that a strict Store requires of each capture.

The schema writes each closed value set as fixed literals, so the Store format never silently follows a code enum, and changing a set is a format change.
Provider labels and codec names are open by design (Divyansh, 2026-10-31 provider-plugin design).
NULL means absent or not yet: 0 or an empty string is stored only where it is an ordinary value, such as a count, an ordinal or a flag, or where a unique key needs a non-null value, never as a stand-in for a missing id or time.

Some facts are stored although derivable, because they key an index or because the rationale is not recoverable from code:

- An Action's `authorized` keys the admission index, which cannot see revisions or decisions; a denial is the `denied` Resolution, kept apart from `authorized` by a CHECK.
- `model_call.auth_refresh_claimed` exists because without it no rule could allow exactly one refresh per Operation after a refreshed 401 and an intervening transient failure.

`session` holds a Session's identity and the facts written by settings, organization, import and obligation changes and is the row other tables point at, `session_state` is rewritten as history is published, and `session_revision` gets one row for each settings revision, which a saved Operation names to read the settings it was admitted under.
`session.parent_ref` and `parent_birth` repeat the edge in `session_child`, whose keys lead with the parent, so a child reads its parent from its own row.
They also remain after the parent retires that edge.

A retry allowance derives from `attempt_ordinal`, and an Operation's uncertainty from an absent Resolution with no retry scheduled (a null `retry_due_at_ms`); neither has a column.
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
Once accepted, a restart-all batch finishes even if the caller departs, and completes every target after the originating Host stops.
The coordinator pins `self_executable` because Darwin's `std.process.executablePath` follows the launch path again on each call, usually the `~/.local/bin/rui` symlink that publication repoints.
`runtime_directory` alone owns per-user runtime naming.
External historical installers have no serialization or no-downgrade guarantee.
Retained executables keep running processes alive but do not guarantee rollback after Store migration.
The `stable` branch is a compatibility pointer to the last successfully published release, not an integration branch.
[Issue #523](https://github.com/DivyanshGolyan/rui/issues/523) records the approved decision and unresolved conversion and relocation work; it does not authorize a new migration or reset policy.
Development test Stores and configure captures are recreated for changed formats, not migrated; this does not authorize recreating user Stores.

#### Schema-change rules

Four rules govern each Store format step, so a database team applies few statements and no table copies (issue #2367; owner: Divyansh, 2026-11-26, rule 1 revised 2026-12-25).

1. Where a new fact lives follows from who reads it (Divyansh, 2026-12-25, replacing "a nullable column on the row that owns it"):
   - a column when SQL filters, joins, orders, counts or decides on it;
   - otherwise a member of a versioned JSON value on the row that owns it, as `session_state.detail` is, so the next such fact needs no format step;
   - a table only when it repeats, has its own identity or outlives its owner. Never a general name and value table.
2. Once the Host owns closed sets ([column rules](#store-format-and-upgrades)), a new enum value or command kind is a code change, not a format step.
3. A drop ships at least one release after the step that added its replacement (expand, then contract): 9 of the 46 steps before schema 97 reversed an earlier design in one breath.
   `RENAME COLUMN` adds no replacement and copies no rows, so it ships in one step (Divyansh, 2026-12-26).
   No check can judge this; a reader of the step history does.
   Exception: the #2369 table folds before v1 drop their old tables in the step that fills the replacement (Divyansh, 2026-12-08).
4. On MySQL a column added to a large table is nullable with no CHECK and no foreign key.
   Measured on MySQL 8.4.13 against a 2,000,000-row table, a nullable `ADD COLUMN` runs `ALGORITHM=INSTANT`, while an inline CHECK, a separate `ADD CHECK` or a foreign key refuses INSTANT (errors 1845 and 1846) and `ADD INDEX` is never instant.
5. A SQLite step that drops several columns of one table rebuilds the table once, because each `DROP COLUMN` rewrites every row.

The target after v1 is zero rebuilds.

No PR regenerates the Store statement table (`store/rsql_table.zig`): each entry carries its own key, and `.github/workflows/statement-table.yml` regenerates the table after a merge to main that changes its checker or schema key, and daily for the rest.
A stale entry only makes its statement compile at comptime speed rather than failing, and no release waits on it.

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

Names, references and idempotency keys preserve exact text as specified in [admission terminology](admission.md#names-references-ids-and-idempotency-keys): no trimming, case folding, Unicode normalization or filtering beyond each kind's documented grammar.
The representation layer keeps those distinct scopes rather than treating all keys as one 128-byte class.
Binding and content SHA-256 digests are domain-separated 32-byte values, not authentication.
No generic identifier validator and no silent truncation.
