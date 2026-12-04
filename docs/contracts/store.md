# Store transactions and representation

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Canonical state and transactions

Canonical relations are the source of truth, not a second lifecycle image.
No ledger/reducer image, permanent Completion, separate Resolution ID, cached lifecycle phase or shadow frontier duplicates authority.
Owner of the constraints: `src/store/schema.zig`.

One meaningful mutation owns one cohesive function.
It validates, reserves custody if admitting execution, then enters `BEGIN IMMEDIATE`; state-dependent checks stay inside; only after commit may it release the consequence.
Rollback releases unused reservation and grants no dispatch.
Private helpers may simplify calculation/query mechanics without a mandatory classifier framework.

Every Store entry point runs its locked body through one canonical access that declares the body's ordinary outcomes; a declared outcome the body cannot return fails to compile.
The Store returns ordinary outcomes unchanged and fences itself on every other error from the body, including a failed SQLite step.
Argument checks before the lock return without fencing.
A caller may escalate an ordinary outcome, such as a stale settlement, to a dispatch fence; a public read never does: it answers its ordinary refusal (such as `ContentIsParts`), and dispatch fences only when the Store has fenced itself.

### Store format and upgrades

The format version is the `format` row of `store_meta`; `PRAGMA user_version` repeats it so an older binary refuses the file cheaply.
Before any write, open compares each table's and index's stored CREATE text with the DDL this binary renders and refuses a mismatch as the wrong schema.
Format 51 is the migration baseline (Divyansh, D204): an earlier Store is rejected as unsupported and needs a compatible build or a separate fresh Store.
Every later format change ships one forward step in `schema.migrations` for SQLite and MySQL (history in that table); the build fails when `schema_version` and the steps disagree, and `tests/ci/test_store_schema_version.py` fails when a step below the released `schema_version` differs from its text at the release tag.
Each format PR appends its own version and step; digests already on main are immutable (D226).
A step a release shipped is immutable; a step on main that no release carries may be repaired in place, without asking, when its text cannot run (owner, 2026-11-25).
There is no backward compatibility by default: beyond D204's forward steps, old-Store readers, dual formats and compatibility aliases need Divyansh's explicit authorization.
An unsupported Store fails promptly in foreground and detached startup, naming the Store, found and supported versions and recovery options, without modifying saved work.

A SQLite Store takes each pending step at open in one transaction that also sets its format, and commits only when every foreign key holds and every object's text equals a fresh bootstrap's; otherwise nothing changes and the Store is refused.
The Host first backs the Store up without an approval prompt. SQLite's online backup produces a standalone copy of `<name>.sqlite3`.
The Host syncs the copy before atomically publishing it as `<name>.backup`, a name one byte shorter than the Store's.
Other existing files stay untouched during backup publication.
If any `<name>.backup-journal`, `<name>.backup-wal` or `<name>.backup-shm` entry exists, the Host refuses migration and leaves the backup and its sidecars untouched. An interrupted older backup can leave a rollback journal that SQLite would replay against a replacement at the same path.
To retry, stop every process using the Store or backup. Move the backup, if present, and all its sidecars together into a separate directory, keeping their filenames, then start the Host again.
A failure before publication preserves the previous backup. A directory sync failure leaves the complete replacement visible and refuses migration.
If staging cleanup fails, the Host logs the retained staging directory and the cleanup error alongside any backup failure.
Migration starts only after the Host syncs the backup's parent directory.
The backup stays until a later migration replaces it or the user deletes it.
On MySQL, backup and schema application are the DB team's job, and Rui runs no DDL there (D203).

The typed statement marker `@index(name)` renders as `INDEXED BY name` on SQLite.
On MySQL it renders as `FORCE INDEX (name)` only when `schema.mysqlCanForceIndex` confirms the index uses real columns; generated-leading and functional partial indexes stay unhinted, since forcing their lowered keys can turn a lookup into a full index scan.
MySQL open compares every forceable index's name and refuses a renamed one as `store_schema_behind` before any write.
This admission digest is computed, not stored, so tightening its comparison changes no format.

`rui store schema --engine mysql` prints the canonical DDL for the DB team to apply to an empty database.
The schema renders in two forms from one value: `strict` (every CHECK and FOREIGN KEY) and `plain` (same tables, keys and indexes, no CHECK or FOREIGN KEY), with the Host and `rui store check` holding the rules.
A new Store is created plain, and `rui store schema --engine mysql` prints the plain form; unit tests create strict Stores, so CI still runs the Host against every constraint.
Format 100 migrates a SQLite Store and format 102 a MySQL Store to the plain form; open admits either form on both engines and refuses a Store with only some constraints dropped.
On MySQL the plain form keeps an index for each strict foreign key (the one MySQL made, on a migrated Store; a `KEY` line, on a new one), so both have the same catalog and query plans.
`rui store check` runs one read-only count per rule or reference; with `--engine mysql` it only prints the statements, and the Host never connects to a MySQL Store for the check.
`rui store schema --from N` prints the composed forward MySQL migrations from N (D223); the command never applies SQL.

A database team may delete any row of the v1 Store directly, since the plain form has no FOREIGN KEY and Rui ships no deletion command.
A gone reference target has a typed outcome and is never `CorruptStore`; `src/store/gone.zig` owns the outcome per reference, and references without one (`gone.undecided`) still read as corruption.
A gone Session already reads as not found where the Host follows it: a gone lane root offers no app tools, a gone ancestor ends the MCP root walk at the last reference followed, and an Attempt whose Session is gone is stale.
A forward or owed-stop link whose endpoint Session is gone is absent (`src/store/domain/session_link.zig`): it is never picked or delivered and owes its target no work, a forward already delivered stays in the target's feed, and the Host queues no forward to a gone parent; an owed stop whose cause alone is gone still stops its child, which already reads as stopped through the owed row.
Wiring the remaining outcomes follows in #2371.

Migration choices a reader of the step text cannot recover:

- Step 63 deletes saved raw usage reports; the file keeps the freed pages until vacuumed.
- Step 69 freezes each Operation's context window, backfilled from the settings revision's model and a literal mapping of the pre-change shipped snapshot (128,000 when absent). This pins legacy escalation policy; the old rows did not retain their admission-time window, and migration does not claim to recover it.
- Step 74 deletes the saved wire label (Divyansh, 2026-11-13); `store_meta`'s key CHECK still names `wire_version`, because narrowing it would rebuild the table on SQLite.
- Step 101's MySQL step drops each CHECK and FOREIGN KEY by the name it finds in the live catalog, because those names are generated and differ between Stores.
- Step 75's MySQL step resolves the old kind CHECK in the live catalog, because its generated name differs between fresh and previously migrated Stores; an absent or ambiguous match refuses before DDL.
- Step 89 deletes saved `incomplete_initial_configuration` rejections, which recorded no settings set. The content they referenced stays unreferenced: no step or transition deletes content, and a migration that tried would have to prove no other row shares it.
- Step 94 gives each existing Session the lane of its root. An existing detached child starts its own lane, because before the step the Store recorded no fact separating a creation parent from a provenance-only sender, and the step does not guess one from command keys ([app lane rule](sessions.md#app-lane)).
- Step 95 backfills outcome lines of succeeded `message_agent` and `start_agent` calls so Sessions that already sent keep their link. Its Session is not a foreign key: a send to an unknown Session never resolves with an outcome line.
- Step 96 does not carry a hosted web search's saved sentence; old items read "Search the web".
- Step 97 removes the sender-side record of a peer send, which the call's tool row replaces; a saved refusal's command row is unchanged, so replays answer as before.
- Step 99 moves a saved failure line into `outcome_report_message` with no code, strips a trailing cut mark into the cut flag, and clears `outcome_content_id` on every Turn that did not complete, because a saved line cannot be split back into its parts (Divyansh, 2026-11-28).
- Step 101 does the same for a refused effort change in the side table `session_change_report`: the saved `provider_text` line becomes `report_message` with no code and a trailing cut mark becomes `report_message_cut`. `provider_text` stays, written empty by new refusals, until a later format drops it (#2282 W7).
- Step 105 leaves existing Sessions without a compaction choice record. Their saved triggers are preserved across connection switches until an explicit reset, because earlier formats did not retain whether a value was chosen or defaulted.
- Step 106 copies each Message admission ID, Session, command key, Turn binding and admission time into `session_admission`. A retry uses the same queue and names its failed Turn in `retry_turn_id`. A Message retains its payload and Activity position in `message_admission`. For this release Message inserts also fill the old required key and time columns. The old binding and queue indexes can be removed after a release carries the replacement.
- [Session provenance](sessions.md#session-provenance) owns the creator rules of steps 80 and 88.

A column's own value rules (an integer range, an octet length, a closed tag set, a charset or an initial) are values of its `schema.Column`, which owns each rule once: the same value renders the CHECK and is evaluated by `column_rules.accepts` through `engine.admit` before any statement is sent, so no round trip is added.
The check covers an argument that is by itself an INSERT value, an INSERT ... SELECT list item or an UPDATE assignment; a value written inside an expression keeps only its CHECK, and rules over several columns stay CHECK text until they too are values.
A parity test proves, for every column on SQLite and MySQL, that the Host accepts and refuses what the engine's CHECK does.
The schema writes each closed value set as fixed literals, so the Store format never silently follows a code enum, and changing a set is a format change.
Provider labels and codec names are open by design (Divyansh, 2026-10-31 provider-plugin design): the schema checks their syntax, and a Host refuses a label or codec it does not serve.
A revision pins its codec and options as part of its immutable binding; a read for a revision whose codec or options this Host cannot build fences rather than re-encoding under another grammar.

The Store records the Host Unix second at which each state-bearing fact committed, and CHECKs tie each time's nullness to its row's state.
A Turn's time is tied to `outcome_code`, not `outcome_position`: the position is a separate claim that activity revalidation requires exactly when the code is set.
Four lifecycle CHECKs are null-total, because SQLite accepts a CHECK that evaluates to NULL.

Some facts are stored although derivable, because they key an index:

- `turn.continuation_operation_id` keys the `turn_tool_continuation` partial index, so continuation selection walks only ready Turns. One Store helper sets it inside every transaction that can make its predicate true; admitting the next Operation retires the entry without a clearing write. When neither selection finds work, the Store checks every active Turn against the predicate and fences on disagreement, because a missed write would leave the Turn waiting forever.
- An Action's `authorized` keys the admission index, which cannot see revisions or decisions. A denial is the `denied` Resolution, which a CHECK keeps apart from `authorized`.
- `model_operation.auth_refresh_claimed` exists because without it a 401 after a refreshed 401 and an intervening transient failure would leave the same row as a first 401 after two transient failures, so no rule could allow exactly one refresh per Operation.
- Three partial indexes that are empty in a valid Store let activity revalidation prove that no row lacks its position without reading history.

A retry allowance derives from `attempt_ordinal`, and an Operation's uncertainty from an absent Resolution with a zero `retry_due_at_ms`; neither has a column.

Model Operation outcomes record output facts (`answer`, `tool_proposals`, `compacted`) independently of whether the Turn completes or continues.
Provider adapters own grammar and interpretation.
The Store owns identity, provenance, proposal authentication and atomic publication of immutable neutral items and provider bags with certified public text; tool classification is a pure decision invoked inside that transaction.
Usage counts are the only usage kept; the raw usage report is not retained.
The provider parser admits only counts within SQLite's signed integer range, and their sum saturates, preserving every compaction-threshold decision.
Served-model observations are one opaque bounded `model_evidence` BLOB the Store persists without interpreting provider grammar; the adapter certifies each valid source independently even when values differ, and requested identity is never substituted for an absent one.

Recovery is an explicit choice: a compatible build at the original Store path, or back up the stopped Store and select a separate fresh Store.
Rui never automatically recreates an incompatible Store; the [recovery instructions](../store-reset.md) leave the original untouched.
Store identity binds the canonical original path; moving or copying its directory does not relocate that identity, and a SQLite selector mismatch refuses startup with `store_identity_mismatch` (exit 6) without changing it.
Restoring a backup requires exclusive access to the original path and preserving any replacement Store first.
Installation alone does not open the Store for writes, migrate it, reset it or change credentials.
Unequal formats are not necessarily incompatible: the schema owns `migration_baseline` and the current format, and version punctuation does not establish the supported range.
The installer's compatibility report distinguishes unchanged, supported through startup migration, unsupported and unknown; with candidate facts absent it reports unknown and never starts a candidate Host to probe.

#### Upgrade

`rui upgrade` replaces an eligible managed released selection with the latest published stable release, then calls the same restart-all core as `rui host restart --all` for every running same-user Host.
`--check` is read-only and starts no Host.
The sidebar version button and the Settings Version row start the same run, with no model command and no updater service.
The overview owns the one run, whose state is `session_upgrade.Upgrade`; both screens read it, and `upgrade_status` is the one pure core projecting it to the Settings field, sidebar button and overview line.
A conversation never projects upgrade progress into its footer.
After a run that does not relaunch, a conversation holds its Host requests until it has re-read its Session.

`ReleaseWatch` checks at TUI start and every 50 to 70 minutes (a random gap) and offers only a release strictly newer than the running build.
A requested upgrade never takes the watch's answer, because it may be hours old (a TUI open across a release reported `up to date` and installed only on the second request): it reads the release itself after its own installation inspection and before its Host census.
A background failure never becomes the request's outcome.
Esc cancels while the run checks or prepares and not once publishing starts, which is not rolled back.

Divyansh chose in-place TUI restart on 2026-11-12, superseding manual restart after inline installation.
When a run installs a different Rui, the terminal leaves through its ordinary restoration path and the CLI replaces its process image with the published selection's `bin/rui`, never via PATH or the old executable.
It reopens the overview or the same conversation on the old client's canonical Store, keeping `--connection` and `--model` and every per-Session draft.
A run relaunches into the selected build whenever this window does not run from it, and not when it already does.
Unresolved capture or recovery handles, a failed save, retained cleanup path, run failure, activation guidance that applies to this window or PATH warning prevent relaunching a compatible client.
A client the new Host's protocol excludes cannot continue, so it relaunches whatever guidance remains, after writing that guidance to the terminal where it stays in scrollback; its recovery hold applies only when handoff or replacement failed.
Old-client-only protocol holds do not prevent relaunch once target-public readiness is verified.
Resolving guidance later never turns an ordinary quit into a delayed relaunch, and a later run cannot swallow an earlier report that still requires guidance.
Shell `rui upgrade` never replaces another terminal's client.
Restart can interrupt work in every Session across all affected Stores; with no running Hosts it installs only, and the pre-install census is warning-only since discovery after publication includes Hosts started meanwhile.

The relaunch handoff is a cross-version contract: the departing binary writes it and the selected binary reads it.
`RUI_RELAUNCH` names an absolute `HOME/.rui-relaunch/<32 hex digits>.json`: a current-user 0700 directory, a current-user 0600 regular file with one link, no symlink followed.
The CLI's one relaunch-startup owner consumes the variable once, authenticates location and file, unlinks the file before accepting its contents, and ignores missing, unreadable, malformed, unsupported-version or other-Store handoffs.
A valid handoff reenters through the startup owner `rui session resume` uses, and can trigger neither fresh-Session admission nor login.
Version 1 JSON is pinned in `relaunch_handoff.zig`; its `overview` field stays in the shared schema for compatibility but `Overview.zig` emits it empty and ignores legacy bytes, and `line` is kept so an incompatible old-client ending becomes `Upgraded to <version>` rather than asking for another restart.
Draft bounds follow their existing owners, not a smaller handoff-only limit.

Publication and restart are separate steps composed by a thin coordinator.
Under its publication lock, `Installation` records the receipt's `selected_after` and `selected_version` from the same chosen build; every versioned result uses that receipt version, even if another publisher won or restarting Hosts fails, and the available-release offer never substitutes for it.
Upgrade revalidates the pinned build against the receipt, never selects through PATH or substitutes the discovered candidate, and calls the restart-all owner once.
Publication is never rolled back for a restart failure; failed or unconfirmed Hosts yield `host_restart_failed` (operate, exit 6) after reporting the publication, unsupported Hosts are explained successful skips, and unknown future refusal codes or incomplete output never become success.
For each eligible Host the coordinator follows the [detached launch admission contract](host.md#detached-launch-admission), reobserves the exact old instance and process generation, stops it, and waits for process and runtime/Store lease retirement before starting the target.
Only `host_start.spawn` constructs Host-child argv.
Upgrade keeps no single-Store activation path.
The TUI derives compatibility from the selected Store's Host outcome.
Once that outcome verifies readiness on the selected build, including when the old client is protocol-incompatible, guidance attributed solely to other Stores neither holds the window nor prints during an otherwise quiet relaunch.
Guidance still applies when it comes from the selected Store, an entry whose Store is unverified, or a failure of the restart batch.
Shell `rui upgrade` and `rui host restart --all` report the full batch and retain their aggregate exit behavior.
A replacement race, failed stop or start, or unsupported or application-owned launch configuration must not blindly stop another process, and is reported as installed but not activated or unconfirmed.
Source and release installers invoke the newly published `rui host restart --all`; its failure prints a receipt and note without failing or undoing installation.
`--all` is required; per-Store restart selection is not exposed.

`host_coordinator` owns restart-all in fresh processes that leave the inherited session before accepting a task, independent of the Bash tool and Host that launched the caller.
Cancellation is checked before handoff; once accepted, the whole batch finishes retirement and pinned startup even if the caller departs or its report pipe closes, and restart-all completes every target after the originating Host stops without reordering it last.
The coordinator process, like every launch of "this same build", runs the executable `self_executable` pinned at process start: Darwin's `std.process.executablePath` follows the launch path again on each call, and that path is usually the `~/.local/bin/rui` symlink publication repoints, so a later read names the newly published build. `tests/ci/platform_boundary.py` refuses any other reader.

Host discovery: `runtime_directory` alone owns per-user runtime naming and `host_endpoint` owns the interface directories and their census.
Discovery unions those sockets with same-user process hints, authenticates the peer and hinted generation, and keeps no registry or start record.
Failed transport alone never establishes absence: socket discovery retries transient refusal for at most 200 ms inside the shared deadline, and a census shares one 200 ms window across all sockets.
Only a free, verified interface directory lock proves a Host dead; the Store lease is never endpoint liveness and never authorizes removing a socket.
A census removes each derived interface directory whose lock it can hold and verify, on every path including when the same-user process list cannot be read; a busy lock, a socket node Rui did not make or an unreadable live peer stays unconfirmed as a per-Host failure with recovery advice.
Legacy flat `<hash>.sock` sockets are never removed, and grant activation authority only after the same peer, Store, PID and instance checks.
Unreadable identities are reported rather than guessed; relative or unavailable Store hints grant no activation authority.

`host_restart_all` observes and activates one Host at a time through `HostLifecycle`, requiring the same discovered instance, and keeps no Host registry or mirrored launch policy.
A new ready instance on DIR's socket whose answering managed executable has the target version counts as restarted even if a concurrent starter won; neither an exact launched child nor the pinned executable path is required.
Already-target and newer Hosts stay untouched; managed released and source builds are eligible (a source build's version comes from its retained executable's `--version`), while unknown managed, ineligible and foreign builds stay application-owned and unsupported launches keep running with their reason.
The target is the pinned installed selection with a verified numeric version; an unversioned source target is reported without stopping Hosts.
Installation eligibility requires a selected managed release regardless of the running Host's build kind; a source Host newer than that release is superseded without interruption.

Lifecycle control observation is separate from ordinary client readiness.
Upgrade reads the complete bounded Host-info envelope on the current wire, with matching HTTP and body versions and peer PID from one connection.
A Host on another wire is observed through its own executable (`<exe> host status --store DIR`) whatever wire its envelope carries; the envelope's version is never checked against ours and no per-wire decoder exists.
It is paused with `host pause --store DIR --instance HEX` for the captured instance, and its process generation and lease must retire; control facts from another wire never grant Session access.
Malformed or unknown envelopes, an unreadable executable and a failing `host status` grant no authority and leave the Host running.
For a different wire, only complete proof (target public status with instance, Store and capacity facts, bracketed by matching authenticated peer generations) permits `client_incompatible` success; negative observations, unknown envelopes and version or instance mismatches never do.
Target source admission precedes interruption, and targets with no check are refused before stop.
MySQL follows ordered stop then start: the replacement's own Store lock acquisition proves database ownership, not runtime retirement or coordinator SQL polling, and a typed start failure does not abandon later batch entries.
When a handoff or replacement failure prevents relaunch, a client that cannot speak the new Host's protocol keeps its draft and unresolved handles in a local recovery hold rather than reattaching or resending work.

`src/Installation.zig` is the sole final publication owner; source and release shell installers invoke the same staged native helper.
Release discovery follows the redirects from `https://ruicode.com/releases/latest` one hop at a time without loading the tag page, to avoid GitHub's rate-limited JSON API; it derives pinned SHA256SUMS and archive URLs on `ruicode.com`, and the archive must appear exactly once in SHA256SUMS, which pins the candidate before download.
`upgrade_process.Download` owns curl options for CLI and terminal upgrades: one 300-second deadline across at most two attempts, a 10-second connection timeout each.
Only curl exit 6 or 28 permits one IPv4 retry, and only with at least 10 seconds left on the deadline (configuration files disabled, so an early 28 is a connection-phase timeout, including DNS stalls after redirects); later downloads in that upgrade then use IPv4.
Cancellation, signals, HTTP and certificate errors and exhausted deadlines never retry, the retry replaces a partial archive, and recovery changes neither system DNS nor certificate verification.
The released shell installer applies the same rule, with literals read from `src/download_policy.zig` at release generation.
A final nonzero curl exit is a download failure distinct from validation or preparation failure; nothing has been published.
The native bootstrap can download historical v0.56.4 assets through the current publication owner without running its old installer.
A permanent prefix-scoped lock serializes participating writers, with managed-eligibility and numeric release-order checks under it; external historical installers have no serialization or no-downgrade guarantee.
Automatic upgrade refuses selected source and unknown-identity builds; the standalone release installer can intentionally convert them without overwriting application-owned commands.
`installation_path` owns read-only PATH observations and advice for native clients and shell installers.
Retained executables keep running processes alive but do not guarantee rollback after Store migration.

A release version has the form `0.S.N`: `S` is the released commit's `schema_version` and `N` counts earlier releases with that schema.
The release workflow publishes qualified `main` commits, and versions never decrease.
The `stable` branch is a compatibility pointer to the last successfully published release, not an integration branch.
A build reports `unreleased` unless its commit has a matching release tag.
[Issue #523](https://github.com/DivyanshGolyan/rui/issues/523) records the approved decision and unresolved conversion and relocation work; it does not authorize a new migration or reset policy.

Development test Stores and configure captures are recreated for changed formats, not migrated; this does not authorize recreating user Stores.
The Store keeps no wire label (format 74): client and Host compare the wire the running Host reports in `host_info` and refuse each other as incompatible, so a wire change needs no format step, and an added request needs no new label (an older Host answers it as unknown).
There is one canonical configure shape and one canonical Message shape; pre-provider captures are not accepted or defaulted to Codex.

#### Schema-change rules

Four rules govern each Store format step, so a database team applies few statements and no table copies (issue #2367; owner: Divyansh, 2026-11-26).

1. A new fact goes in a new side table (`CREATE TABLE`). A step adds no column to `core_command`, `model_operation`, `tool_record` or `message_admission`, the four tables rebuilt most often. `tests/ci/schema_rules.py check` fails a step this branch adds or edits that does: on MySQL an `ALTER TABLE ... ADD COLUMN` or a new table renamed over one of them, on SQLite a rebuild whose `CREATE TABLE` defines a column the `INSERT ... SELECT` does not list.
2. Once the Host owns closed sets ([column rules](#store-format-and-upgrades)), a new enum value or command kind is a code change, not a format step.
3. A drop or rename ships at least one release after the step that added its replacement (expand, then contract): 9 of the 46 steps before schema 97 reversed an earlier design in one breath. A reader of the step history judges this; no check can.
4. On MySQL a column added to a large table is nullable with no CHECK and no foreign key. Measured on live MySQL 8.4.13 against a 2,000,000-row table: a nullable `ADD COLUMN` takes `ALGORITHM=INSTANT` in 0.10 s and a `NOT NULL DEFAULT 0` one in 0.16 s; the same column with an inline `CHECK` refuses INSTANT (error 1845) and runs as a 7.67 s copy, a separate `ADD CHECK` refuses it the same way, a foreign key refuses it (error 1846), and `ADD INDEX` is never instant (2.39 s). While the schema still renders every column's rules as CHECKs, a format step cannot follow the fourth rule; the v1 rebaseline that removes CHECKs (epic #2364) makes it enforceable, and until then the scoreboard counts the copy-forcing column adds.

`python3 tests/ci/schema_rules.py scoreboard` counts, per release and for unreleased main, the SQLite table rebuilds and the MySQL statements and copy-forcing column adds a step costs the database team. The target after v1 is zero rebuilds.

### Store durability

One thread at a time holds the Store: its connection, its scratch and its id allocator.
A caller that finds it busy queues and sleeps, and the holder runs queued requests in arrival order, at most 64 for others before handing the Store to the next waiter, so each waiter wakes once, with its answer.
Writes the holder runs back to back share one transaction: each later write runs in a savepoint so a failing write rolls back alone, and no caller hears its answer until the batch's COMMIT; a failed COMMIT fences the Store and every write in the batch hears it fenced.
A Message's commit callback runs once the batch's COMMIT succeeds, before any of its writers hears an answer.
A dispatch check is never run for its caller: the holder hands that caller the Store, which keeps it until it has launched the Attempt or Action, so no stop commits between the check and the launch.

The Host opens the database with `locking_mode=EXCLUSIVE`, `journal_mode=WAL`, `synchronous=NORMAL` (with `fullfsync` on macOS) and a 4-MiB `journal_size_limit`.
The WAL is synced before anything outside the execution loop can observe a commit: before another thread hears any answer, and before the loop hands the Store to a launch of a model call or Action.
One sync covers every earlier commit because the WAL is append-only, so settlements and admissions in one stretch share a sync ([#2086](https://github.com/DivyanshGolyan/rui/issues/2086)).
An OS crash or power loss can therefore lose only commits no client, provider or Action has seen, which is the same as crashing before them; every acknowledged commit survives on storage that honors sync.
`NORMAL` also syncs the WAL before each checkpoint, so the database file never holds a page the WAL could lose.
A failed sync fences the Store, like a failed COMMIT.
A crash leaves committed frames only in the WAL until the next open replays them, so the database file alone is not a Store: copy or restore the whole Store directory, including any `-wal` file.

Exclusive locking means the Host holds the database file lock from its first read until close and keeps the WAL index in its own memory, so no `-shm` file exists.
No other process, including `sqlite3` or another Host, can read the Store while a Host owns it.

### SQLite and representation

Enforce a finite internal SQLite heap, deriving cache/window/statement capacities against whole-Host targets; no separate caller SQLite tuning or artificial database/page-count quota/emergency reserve.
Large incremental imports must not retain payload-sized dirty-page memory.
Verify effective spill/cache/heap enforcement, not merely setter success.
Use the exclusive WAL and observed-commit sync of [Store durability](#store-durability), mmap off, file-backed temporary work, immediate `busy_timeout=0`, foreign keys, defensive/untrusted-schema configuration, the query planner stability guarantee (plans never depend on bound values, so a cached statement is never re-prepared) and disabled unused attachment/extension/trigger/worker features.
Required features need concrete consumers.

#### Compound Content values

A value-holding owner names one Content row, whose form is bytes or parts.
Existing rows and every value containing exactly one Text part use bytes, keeping their identity and semantic digest; a parts value is public and holds 1 to 1,500 ordered Text or Image parts, each naming ordinary public bytes Content.
A saved refusal retains its original input as primary content and any diagnostic as secondary; legacy refusals whose input was not retained leave it unavailable.

The parts payload is the canonical manifest (each entry's kind, byte length, digest and kind metadata, then the entry count), identified in the `rui/input-parts/v1` domain.
The id-only `content_part` index only keeps each part alive with foreign keys; the manifest alone owns ordering, kind, metadata and count.
A Cursor certifies the manifest and each part before yielding any part, and inconsistency fences the Store.
This keeps existing owner references and byte accounting, avoids per-Message association reads on text, and keeps kind metadata out of SQL; a new kind extends the manifest codec, not the schema.

Every public reader projects a stored value through one rule, without reading the manifest: a bytes row is its text identity, and a parts row is its identity with the Session-scoped owner of its parts (the Message admission, or the Action when its own tool result carries the parts).
A parts value at an owner that cannot hold parts, such as an assistant entry, an outcome, a rejection or a background notice, fences the Store.
Public byte identity and metadata routes return `ContentIsParts` for a parts value.
Activity search matches each Text part on its own, charging manifest bytes to the scan budget first; Image bytes are never searched.

#### Canonical content reads and retention

A canonical Content Reference is a durable identity, not an open file or transferable SQLite handle, and adapters receive no SQLite connection.
The Store reuses one read-only blob handle only within a locked entry point and closes it before releasing access.
Logical readers retain identities, copied windows and decoding cursors, never SQLite handles or read transactions across socket delivery, callbacks or preparation yields.
For streaming content whose length or known encoded extent exceeds 1 MiB, each reader optionally owns one 128 KiB heap window of copied source bytes, never shared; allocation happens outside Store access, and its failure keeps the original bounded reads rather than fencing the Host.
One hundred such readers own at most 12.5 MiB of additional payload. Explicit range reads fetch only the requested bounded window.
Private continuation access remains exclusive to the Operation-bound provider view.

Committed content remains available for saved requests, historical Operation views and recovery; temporary cleanup cannot invalidate it, and V1 selects no canonical-content garbage collection or lease.
Read failures cannot masquerade as EOF or a successful prefix; missing or corrupt required content follows the Host-wide storage-fault boundary.
Content readers hold no decode window. A traversal from the start hashes what it reads and checks the digest at the end under the same Store access as the final read.

#### Connection recovery and representation bounds

After a transaction error, resolve rollback and confirm autocommit before reuse; uncertain connections cannot continue.
Bound query work through indexes and service between transactions, not window-size assumptions.
`SQLITE_LIMIT_VDBE_OP` limits compiled size, not runtime; its `SQLITE_NOMEM` is not necessarily physical exhaustion.

Derive SQL/row/parameter bounds from actual statements and pinned representation, not workload percentiles or durable-history quotas.
Keep guards until replacement storage/traversal is safe.
Distinguish invariants, fixed consumer boundaries, adjustable resource budgets and verification targets; only the first three reject work.

Before Store ownership or readiness, the Host observes inherited descriptors and `RLIMIT_NOFILE` and computes its simultaneous requirement with checked arithmetic (owner: `src/descriptor_capacity.zig`).
An unlimited Linux limit requires procfs; macOS enumerates `/dev/fd`.
Host availability takes priority over concurrent intake throughput.
Startup raises a low soft limit toward the requirement without raising the hard limit; macOS also caps the request by `kern.maxfilesperproc` and `OPEN_MAX`, never `RLIM_INFINITY`.
If the OS still cannot supply the default burst of 100 ordinary clients, the Host selects the largest fitting ordinary intake capacity, with a minimum of 10, leaving execution capacity unchanged; a lower ceiling reduces intake, never Active Capacity.
Excess classified requests then receive their class-specific public busy response before content acquisition, and unclassified peers relinquish a place before its successor is accepted, so control and discovery progress without an unbudgeted socket or eviction of classified work.
`host status` and startup diagnostics report effective and default intake and the effective limit.
Below the minimum, startup fails promptly with `RLIMIT_NOFILE`, capacity and remediation guidance, which detached startup must surface rather than hide behind readiness uncertainty.
No descriptor-credit pool or future-owner reservation is introduced; later acquisition failures follow the acquiring owner's cleanup rules.

Names, references and idempotency keys preserve exact text as specified in [admission terminology](admission.md#names-references-ids-and-idempotency-keys): no trimming, case folding, Unicode normalization or arbitrary whitelist.
The representation layer preserves those distinct scopes rather than treating all keys as one 128-byte class.
Derive wire/request/acknowledgment/error bounds from each complete public value and worst-case escaping; other keys gain no length quota without an actual consumer requirement.
Validate positivity/nonreuse and arithmetic for actual identity/ordinal consumers; SQLite INTEGER requires signed-64 representability where used.
Binding/content SHA-256 digests are domain-separated 32-byte values, not authentication.
Validate OS/API paths including NUL, complete derived suffixes and socket terminators.
Finite selectors preserve supported model/tool names; media/schema/diagnostic types follow their actual consumer.
No generic identifier validator or silent truncation.

## Required evidence

### Interface and owner checks

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [TUI upgrade relaunch](#upgrade) | `SH-69` checks how Host outcomes contribute guidance while preserving the first selected outcome. `SH-75` checks window guidance and aggregate exit behavior across selected Host readiness, unrelated skips and failures, batch failures, PATH warnings and retained cleanup. | Unit checks exercise the owners without replacing the running TUI process. |
| [Legacy Host activation](#store-format-and-upgrades) | `tests/integration/previous_release_upgrade.py` and `.github/workflows/previous-release-upgrade.yml` run the pinned v0.88.0 Host, require its restart on the candidate, and read the Store with the candidate client. `SH-99`, `SH-132` through `SH-135` and `CLI-31` cover routing, eligibility and refusal. | The release gate uses the historical binary; focused owner tests do not replace it. |
| [Compound Content values](#compound-content-values) in Action Resolutions | `store/tests/action_parts.zig`, `store/tests/action.zig` | Engine coverage follows the common Store tests. |
| Times pinned to state | `store/sqlite_tests/` (a direct UPDATE that changes state without its time is rejected) | Wall-clock order is not asserted |
| [Store format](#store-format-and-upgrades) closed value sets | `store/sqlite_tests/` `'closed value columns accept exactly their values'` | A Conversation entry kind outside 1 to 3 is rejected by both its column CHECK and the kind-specific CHECK, so the probe cannot tell which one rejected it |
| Session position claims | `store/sqlite_tests/` `'claiming Session positions stops at the largest position, and fails when its write does not land'` | The guard on the read value cannot be observed alone: within one write transaction no other writer moves the counter between the read and the write |
| Store tests per engine | `tests/ci/store_conformance.py` moved the engine-neutral tests into `store/tests/`, which run once per `store_testing.Engine` through `forEachEngine` (SQLite only until the MySQL engine lands); SQLite-mechanism tests stay in `store/sqlite_tests/`. `test_store_conformance.py` fails when `store/tests/` names SQLite, the connection, the statement cache or a path-opened Store. Fixture SQL goes through `rsql.fixtureRendering`, which owns the fixture rules and fails the build on SQLite-only words. `RUI_TEST_REQUIRE_ENGINES` has one parser, `wire/required_engines.zig`, and a listed engine no test build provides fails every conformance test. Every function that enters the Store has a round budget, pinned on one driven path each, and each population-size work test has a twin in `tests/` holding its rounds at the same two sizes. | Only SQLite runs. A round budget holds only for the driven path. Five work tests have no rounds twin: each times a statement, or one `ReadAccess` run, that it drives itself outside any entry point |
| Store statement table | `rsql.Read` and `rsql.Write` look each statement up in `store/rsql_table.zig` by text and checked signature; an entry serves its SQLite text, MySQL template and facts only while the table's `inputs` equals the build's fingerprint of the files the comptime path reads (`rsql_table_inputs` in `build/product.zig`), otherwise the statement is checked and rendered at comptime as before (SH-92). The same fingerprint gates the schema's generated objects, DDL, MySQL migrations and bootstrap digest, and fixture text (`rsql.fixtureTemplate`). `python3 tests/ci/rsql_table.py generate` rebuilds the table from a `-Drsql-collect=true` build; `check` requires exact statements, schema values and inputs (CI-84) and runs in the Linux `check` gate, never in the PR tier or in promotion. `statement-table.yml`, started by Promote's daily run, opens a draft PR with the regenerated table when it fails. Policy runs `rsql_table.py fingerprint`, which fails when the table records other inputs than the listed files hash to (CI-85). | A missing statement or stale fingerprint compiles at comptime speed rather than failing. Only statements the product and unit roots declare are collected. The generator reads ELF symbols, so it runs on Linux |
| Store SQL on MySQL 8.4 | `store/mysql_dialect_check.zig`, in the unit binary, with `RUI_TEST_MYSQL_SOCKET` and `RUI_TEST_MYSQL_ROOT_PASSWORD` set: it runs every `schema.objects(.mysql)` statement and the touch oracle's MySQL triggers on a scratch database, and PREPAREs each statement text the unit run first reaches. `rsql.portabilityError` refuses every word of `rsql.mysql_reserved` as a name at compile time. On Linux CI, shards that run `test`, `check` or `check-full` start the MySQL image and add `mysql` to `RUI_TEST_REQUIRE_ENGINES`, so a missing variable or failed login fails the run; `test_live_engines.py` keeps the launcher's inherited variables in step. A change to `src/store.zig`, `src/store/` outside the Postgres client, or `mysql_server.py` selects `test` or `check`, and `test_selection.py` pins `LIVE_MYSQL_TARGETS` and `LIVE_POSTGRES_TARGETS` to `check.yml`. Without the variables, both tests skip. | Only texts the unit run reaches are prepared. PREPARE binds no value and runs nothing, so literal typing, guards and row counts, batches, transactions, CHECK and foreign-key behaviour, collation and query plans wait for the conformance run. Nothing here fires the MySQL oracle triggers, which note a sender's Session only when a column both Sessions read changes, narrower than SQLite's `UPDATE OF` |
| MySQL round trips, direct and behind ProxySQL | `store_rounds_cases.py`, run by `settings-integration` wherever CI starts MySQL: a relay counts every query a settings-document Host sends for four one-Turn operations and an idle window against `BUDGET` (commits and write round trips exact, total an upper bound, idle zero), once against MySQL 8.4 and once behind ProxySQL 3.0.11 with multiplexing on. | Linux only; skipped without `RUI_TEST_MYSQL_*`. ProxySQL must offer `caching_sha2_password`, which is not its default, and 3.0.5 and older lack a handshake capability the driver requires. A session that holds the Store's `GET_LOCK` stays on one server connection, so the run does not show a Store's statements moving between server connections |
| [MySQL Store ownership](host.md#exclusive-store-ownership) across a lost connection and a second Host | `python3 tests/formal/check.py`, run in policy by `tests/ci/test_formal_models.py` when `tests/formal/` changes: TLC checks `tests/formal/mysql_ownership/MysqlOwnership.tla`, and each guard's mutation must break a named rule. The `verify-mysql-ownership` skill maps each model step to code. | Bounded: two Hosts, three batches, two losses, six sessions. Multi-primary MySQL is a non-goal; under it a reconnect may rerun a batch an old session still commits, the fence stops the duplicate and the Host fences (kept as an expected violation) |
| [Store migrations](#store-format-and-upgrades) | `schema.zig`'s comptime gate fails the build when `schema.migrations` lacks the step to `schema_version`, holds one past it, or holds steps out of order. `tests/ci/test_store_schema_version.py` compares each step below the released `schema_version` with its text at the release tag and fails on a dropped, added or changed one, and on any step whose statements are not all string literals. `store/sqlite_tests/` opens a Store built from `migration_baseline.sqlite.sql` and `migration_baseline_rows.sql` through `Store.open` and compares every table's rows with a fresh Store given the same rows; further tests there cover a failed step leaving its backup and the original readable, the maximum-path backup, backup failures before and after publication followed by a successful retry, and refusal and retry when a final-name SQLite sidecar exists. `store/mysql_dialect_check.zig` runs `migration_baseline.mysql.sql` with the combined `schema.mysqlMigrationFrom(migration_baseline)` text and compares its information_schema shape and every table's rows with `schema.ddl(.mysql)`, then admits it through `mysql_open.open`; each pass adds to the record's `migrations` count, which `live_engines.py` requires to be nonzero on every shard that starts MySQL. | The rows come from a Store at 51 that the Store fixtures wrote. MySQL constraint names are not compared, since MySQL generates them. Nothing checks a step against a Store a released build wrote. |
