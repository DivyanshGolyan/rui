# Which Vitess routing and integrity guarantees survive a shard split?

A split changes which shard serves a keyspace ID. With an unchanged [primary Vindex][vindexes], the routing function still maps a Session to the same ID. A MySQL unique key applies separately in each of the [new databases][sharding]. Two Sessions on different shards can now insert the same Turn ID unless another check prevents it.

This is a source study for one Rui Host and one logical Store. It uses Vitess 24.0 documentation, [v24.0.6 code][release], and the [Rui Turn catalog][turn]. The examples infer consequences from those sources. The checks are open, not runtime results. Neither the database nor the physical layout is settled.

## One Turn, two ways to find it

Suppose Sessions A and B map to keyspace IDs starting with `40` and `c0` in hexadecimal. Both start on one shard. After a [split at `80`][sharding], A belongs on `-80` and B on `80-`. Session A owns Turn 7. Vitess calls `turn` the lookup owner if writes to `turn` maintain the lookup.

| Question | Documented behavior | Consequence for Turn 7 |
| --- | --- | --- |
| Which rows travel together? | A [unique Vindex][vindexes] maps an input to at most one keyspace ID. Many rows can share it. A [range split][ksid] partitions those IDs. | With `session_ref` as the primary Vindex input, all of A's Turns move together. Rows sharing only the old shard can separate. Vitess does not support changing this routing column in place. |
| Which key rejects a duplicate? | [MySQL uniqueness][unique] applies in each shard's table. The [catalog][turn] names `turn_id` alone as the primary key. | Without another check, inserting B's Turn 7 conflicts before the split but can succeed afterward. Replacing that key with `(session_ref, turn_id)` would permit both even before the split. Local enforcement suffices only if conflicting values must meet on the same shard. |
| Can a caller omit the Session? | Without a usable route, an ID query can scatter. An [owned unique lookup][unique-lookup] maps `turn_id` to the owner's keyspace ID, not a shard name. It is secondary, not the primary Vindex. | A valid mapping for 7 still points to A's ID after the split. VTGate resolves the new range and queries `turn`. An external lookup need not change just because a boundary moved. A [nonunique lookup][vindexes] can return several destinations. |

## What a consistent lookup adds

Assume ordinary inserts through VTGate, a complete `consistent_lookup_unique` owned by `turn`, and a backing primary key on `turn_id`. Equal IDs must reach the same backing key even if the [lookup table is sharded][unique-lookup]. The following observations concern this protocol, not every `lookup_unique` or a direct MySQL write.

| Event | v24.0.6 behavior | Consequence or open check |
| --- | --- | --- |
| Insert A's Turn 7 | VTGate [reserves 7][create] in a PRE transaction. It [commits PRE, normal, then POST][commit]. The normal transaction writes the Turn. [Deletion][remove] uses POST. A POST commit error produces a warning. | If the owner insert fails before commit, [rollback][rollback] covers [all three session groups][cleanup]. If PRE commits but the owner never commits, a reservation can survive without a Turn. A mapping is not proof of admission. |
| Insert B's Turn 7 while A's exists | On a duplicate reservation, Vitess [locks the lookup for update][locks] and [probes the recorded owner][duplicate] with a shared lock. If the Turn exists, Vitess returns the duplicate error. | This rejects B across ranges because of the shared reservation and owner check. A missing mapping bypasses that probe. Check for owners without mappings as well as mappings without owners. |
| Retry after the owner failed to commit | If the [probe][duplicate] finds no Turn, Vitess accepts the same keyspace ID or updates the lookup to the new ID. If the locked lookup vanished, it tries to insert it again. | A can reuse an orphan. B can reclaim it if A is absent. If A committed but lost the reply, a duplicate is not a replay of A's result. Verify identity and outcome before repeating effects. |
| Run that retry in `SINGLE` | [`SINGLE` rejects ordinary cross-shard transactions][single]. The [session check][single-code] skips PRE and POST and excludes read-only sessions from its count. [The old-owner probe][probe] marks that locking read specially. | One normal write to B can still involve the lookup shard and a lock on A's shard. Trace all participants and lock waits. This exception does not authorize ordinary writes to both shards. [Inserting then updating or deleting the same lookup value][vindexes] in one transaction is unsupported. |
| Add the lookup to existing Turns | [Backfill][backfill] uses VReplication. The [workflow builder][builder] sets `write_only` and requires one `from` column for a unique lookup. Its [generated table][backing] keys the input. [Externalization][externalize] clears `write_only`. | Before enabling reads, compare each ID and expected keyspace ID in both directions. [The unique mapper][map] can scatter during backfill but returns no destination for a missing entry afterward. A composite catalog constraint needs its own proof. |

## What the operator must verify during movement

| Stage | Documented behavior and pinned implementation | Separate check |
| --- | --- | --- |
| Prepare the targets | Vitess [checks shard roles][roles] and [normally copies schema][schema] before creating streams. [Other streams on source shards][other] can block migration if stopped or still copying. | Check every range and schema, including any lookup table moving under its own routing key. A lookup outside the workflow needs its own verification. |
| Copy and catch up | [Reshard][reshard] creates streams for [overlapping ranges][ranges]. VReplication [copies snapshots][life] and replays changes to the copied portion up to the next snapshot position. The [copier][copy] resumes by table and [commits each packet with its last key][checkpoint]. Once copy ends, replication continues unless configured to stop. | If Turn 7 finishes during copy, check its outcome after catch-up on `-80` and its absence on `80-`. On interruption, inspect stream errors, saved positions, and available binlogs before resuming. Copy percentage estimates do not prove equality. |
| Compare data | [VDiff][vdiff] synchronizes [per-table streams][sync] and compares the [selected workflow rows][filter] for each target range. It reports missing, extra, and mismatched rows. `resume` can start past the previous last key. | Require a fresh full comparison on each target with no mismatches or errors. An update to 7 behind the cursor can escape a resumed comparison. Even a match does not prove a global snapshot, a correct Vindex, cross-table rules, or an external lookup. |
| Switch traffic | [SwitchTraffic][reshard] can switch tablet types separately. [Readiness checks][ready] include lag and stream state. Vitess [stops source writes][stop], [waits for catch-up][catchup], then [journals, enables target writes, and changes routing][journal]. | Confirm both routes for 7 in each serving cell and tablet type. A lag check is not VDiff. [Replica reads][single] can be stale. Writes can pause or fail. [VTGate buffering][buffer] is optional and bounded. Test timeouts and recovery after a lost reply. |
| Interrupt the switch | On [catch-up failure][catchup], Vitess attempts to undo the switch. With a [journal present][journal], the switch rejects cancellation and resumes remaining steps on retry. [Workflow cancellation][reshard] is for unswitched traffic and normally removes target data. | Inspect journals, serving routes, and write permissions before retrying. A client timeout does not identify the writer. Do not treat a partial switch as permission to write both sides. |
| Reverse or complete | By default [reverse replication][reverse] starts after the write switch. [ReverseTraffic][reshard] switches previously moved traffic back. Disabling reverse replication removes that write rollback path. `complete` cleans up the workflow and original shards by default. | Before cleanup, verify reverse catch-up including a new write to 7. Recheck both routes and the old schema. Without global enforcement, two locally valid Turns numbered 7 can now collide on the old primary key. Reversal is not a backup. |

## Constraints that a matching copy cannot prove

| Boundary | Supported configuration or limit | Rui check |
| --- | --- | --- |
| Row identity | [VReplication's key rules][keys] call for a primary or nonnullable unique key on each side whose columns exist on the other. The [row streamer][streamer] can fall back to all columns. [VDiff][vdiff] can scan and sort without either key. Neither fallback creates uniqueness. | Check actual DDL on both sides. `turn_id` identifies a local row. The [mail table][mail] has a composite primary key and a separate unique `outbox_id`. Prove each conflict domain independently. |
| Nulls | [MySQL unique indexes][unique] permit multiple nulls. A nullable unique key is not a copy key even when populated. [Primary Vindex null support][vindexes] depends on type. [Lookup creation][nulls] rejects null input by default or skips the whole entry with `ignore_nulls`. | [Admission][admission] has nullable unique `retry_turn_id` and a separate `admission_id` primary key. Test absent values and competing non-null retries separately. Do not invent a [sentinel ID][absence] to force routing. |
| Foreign keys | The [default `unmanaged` mode][fk] leaves enforcement to MySQL on colocated rows. InnoDB cascades can escape binlog capture. Experimental `managed` logs explicit child changes but still requires shard-local relations and restricts cycles and DML. `disallow` rejects foreign key DDL. The [copy loop][fk-copy] [disables foreign key checks][clear] and restores the setting. [MySQL does not rescan rows][mysql-fk]. | The [plain Store][store] has no foreign keys. Strict tests do not change that. Check Turn links to Session, admission, and content, plus [one open Turn per Session][turn]. A shared route alone cannot enforce them. |
| Reference data | [Reference tables][refs] replicate an unsharded authority for local reads. Direct shard writes can bypass it. Reshard [rejects mixed reference and sharded streams][mixed], [excludes reference tables][ranges] from range copy, and recreates separate reference streams. | Check the source, stream coverage, lag, and contents on each new shard separately. A local copy is not a synchronous authority for a new Turn. |
| Schema changes | The [Reshard guide][reshard] lists `--defer-secondary-keys` as off. The pinned [Reshard command][cli] uses [common flags][flags] that default it on. [Eligible nonprimary indexes][secondary] can include unique keys. `--on-ddl` defaults to `IGNORE`. | Set both flags explicitly. The [database team][store] owns MySQL backup and schema application. Compare keys, collations, and VSchema in both directions. Verify index restoration and coordinate [nullable large-table additions][changes] separately from the split. |

[release]: https://github.com/vitessio/vitess/releases/tag/v24.0.6
[unique]: https://dev.mysql.com/doc/refman/8.4/en/create-index.html
[mysql-fk]: https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html
[vindexes]: https://vitess.io/docs/24.0/reference/features/vindexes/
[sharding]: https://vitess.io/docs/24.0/reference/features/sharding/
[ksid]: https://vitess.io/docs/24.0/concepts/keyspace-id/
[single]: https://vitess.io/docs/24.0/user-guides/configuration-advanced/shard-isolation-atomicity/
[backfill]: https://vitess.io/docs/24.0/reference/vreplication/lookupvindex/
[externalize]: https://vitess.io/docs/24.0/user-guides/configuration-advanced/createlookupvindex/
[reshard]: https://vitess.io/docs/24.0/reference/vreplication/reshard/
[life]: https://vitess.io/docs/24.0/reference/vreplication/internal/life-of-a-stream/
[vdiff]: https://vitess.io/docs/24.0/reference/vreplication/vdiff/
[buffer]: https://vitess.io/docs/24.0/reference/features/vtgate-buffering/
[keys]: https://vitess.io/docs/24.0/reference/vreplication/internal/keys/
[fk]: https://vitess.io/docs/24.0/user-guides/vschema-guide/foreign-keys/
[refs]: https://vitess.io/docs/24.0/reference/vreplication/reference_tables/
[unique-lookup]: https://vitess.io/docs/24.0/user-guides/vschema-guide/unique-lookup/
[turn]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/src/store/catalog.zig#L669-L695
[admission]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/src/store/catalog.zig#L616-L639
[mail]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/src/store/catalog.zig#L713-L728
[store]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/store.md#L14-L29
[absence]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/store.md#L62-L64
[changes]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/store.md#L106-L120
[create]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L344-L380
[commit]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L128-L176
[cleanup]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/executorcontext/safe_session.go#L423-L430
[roles]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/resharder.go#L91-L135
[schema]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/server.go#L1552-L1574
[other]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/stream_migrator.go#L543-L590
[clear]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vreplication/vreplicator.go#L750-L753
[remove]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L435-L458
[rollback]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L412-L440
[duplicate]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L393-L433
[locks]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L465-L481
[single-code]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/executorcontext/safe_session.go#L534-L605
[probe]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/executorcontext/vcursor_impl.go#L958-L982
[builder]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/lookup_vindex.go#L316-L349
[backing]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/lookup_vindex.go#L446-L495
[map]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L218-L258
[ranges]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/resharder.go#L274-L339
[copy]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vreplication/vcopier.go#L279-L325
[checkpoint]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vreplication/vcopier.go#L378-L403
[sync]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vdiff/table_differ.go#L169-L202
[filter]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vdiff/workflow_differ.go#L468-L509
[ready]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/server.go#L3451-L3474
[stop]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/server.go#L3264-L3282
[catchup]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/server.go#L3320-L3340
[journal]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/server.go#L3382-L3422
[reverse]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/server.go#L3430-L3445
[streamer]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/vstreamer/rowstreamer.go#L205-L237
[nulls]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/lookup_internal.go#L282-L302
[fk-copy]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vreplication/vreplicator.go#L300-L352
[mixed]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/workflow/resharder.go#L235-L258
[cli]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/cmd/vtctldclient/command/vreplication/reshard/create.go#L69-L100
[flags]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/cmd/vtctldclient/command/vreplication/common/utils.go#L322-L332
[secondary]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/vreplication/vreplicator.go#L898-L922
