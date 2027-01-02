# What can a Vitess reader or retry observe during a distributed commit?

A reader can see an approval before its Action, even on primaries. `TWOPC` gives the two writes one commit decision, not one instant of visibility. A retry cannot tell a completed commit from a completed rollback by querying a [deleted status record][empty]. This note compares [Vitess 24.0 guarantees][distributed] with the [v24.0.6 implementation][phases].

## One decision on A and one Action on B

Suppose an explicit transaction changes a pending decision to approved on shard A, then inserts an Action on shard B. A and B are the first and second normal shard sessions. For the scatter example, put both records in one sharded table. Assume InnoDB, no auxiliary writes, and no later changes. A [parallel scatter][scatter] can register sessions in completion order, not logical owner order.

| Mode | Documented promise | v24.0.6 timeline and consequence if VTGate disappears |
| --- | --- | --- |
| `SINGLE` | [Single-shard transaction][distributed] | A accepts the update. The second write shard triggers an [abort and rollback request][guard]. No distributed decision exists. If both rows instead share one shard, a lost reply can hide either local outcome. |
| `MULTI` | [Best effort, the default][distributed] | VTGate [commits A then B][normal]. If neither commit starts, neither write survives rollback. If VTGate dies after A commits but before it asks B to commit, approval alone can persist. If only the success reply is lost, both persist. A live session can warn about earlier commits on a later error. No distributed record drives B to completion. |
| `TWOPC` | [Atomic commit without cross-shard isolation][distributed] | VTGate [records participants on A, prepares B, commits A, then commits B][phases]. Another VTGate can [resolve the decision][resolve]. With just one normal session, VTGate uses the ordinary commit path and creates no distributed ID. |

**Documentation conflict.** The [shard guide][shards] also predicts an error for transactional reads across shards in `SINGLE`. The release [checks the statement type][reads]. It [classifies SELECT and SHOW as reads][classify] and [excludes read-only sessions from the write count][guard]. Its [two-shard test][singletest] accepts reads on both shards with one write shard and rejects the second write shard. `SINGLE` is not evidence that every read stayed local.

## Where a two-phase commit can stop

The [documented prerequisites][distributed] include semi-synchronous replication and a suitable connection timeout. The release [disables two-phase commit without a positive abandon age][age]. For a participant with recorded writes, [prepare][prepare] checks permission, a Unix socket, and an untainted connection. The following are implementation observations for eligible transactions.

1. **Before the decision.** VTGate picks the first normal shard as metadata manager. A stores [PREPARE and B's identity][create] before B [persists redo][redo]. `PREPARE` does not prove B finished preparing. VTGate [attempts ordinary rollback on creation failure][failure]. It attempts distributed rollback on prepare failure or definite `StartCommit` failure. An abandoned `PREPARE` that the resolver successfully changes to `ROLLBACK` follows the same [rollback path][resolve]. Neither application change should survive.
2. **At the decision.** A [commits its update and the COMMIT decision together][decision]. A commit error can return `Unknown`. VTGate [does not infer rollback][failure] in that case. If A committed, B must follow. If A stayed in `PREPARE`, recovery can still select rollback. The [conditional transition][transition] requires the record to remain in `PREPARE`.
3. **After A commits.** A reader can see approval while B is still prepared. A failure here can return an error despite `COMMIT`. B [uses a separate context to delete redo and commit][finish]. Expiry of the client request does not cancel that step. If needed, the [resolver retries participant commit][resume]. `COMMIT` describes the decision, not proof B is already visible.
4. **After B commits.** Both rows can be visible before the reply. VTGate [ignores an error deleting metadata][phases], so `COMMIT` can linger after success. Successful cleanup after [commit or rollback][resume] removes the record. A dropped success reply and a concluded rollback can therefore produce the same [empty status][status].

The [tablet watcher][watch] signals old transactions. A [listening VTGate][listener] can resolve them without the original connection. On restart a tablet can [rebuild prepared work][restart] by [replaying recorded SQL][replay]. The replay loop checks execution errors, not the original affected-row count. The abandon age triggers investigation, not a deadline for recovery.

For nonretryable failures the [operator guide][repair] calls for identifying the transaction with `unresolved-list` or VTAdmin, inspecting each shard with `get-info`, and repairing missing writes before `conclude`. Unlike automatic commit recovery, [manual conclusion][manual] asks participants to [roll back remaining prepared work][manualrm] before deleting the manager record. It does not apply missing writes.

## What a reader can infer

These schedules are deductions, not runtime observations. The [compatibility guide][isolation] describes single-shard `REPEATABLE READ` and multi-shard `READ COMMITTED` semantics. That does not establish one shared snapshot or the lock policy of each connection. The tablet maps [DEFAULT to an empty setting][default] and then [leaves local isolation unchanged][local].

| Schedule | Possible observation |
| --- | --- |
| Take both nonlocking primary reads before A commits. Repeat between A and B, then in a fresh read after success. | Pending and absent, approved and absent, then approved and present. The middle result can persist under `MULTI`. Under `TWOPC` it can last through recovery. [Primary visibility][shards] and [nonlocking reads][consistent] explain why a prepared write need not block the reader. |
| Read A before its commit. Delay the B part of the same [scatter][scatter] until after B commits. | Pending and present. No instant had that pair with A committing first. Independently timed reads can return it under [the documented isolation limit][distributed]. |
| After success, read `@replica` or `@rdonly` while one or both shards lag. | Either mixed pair or both old values can appear before both catch up. [Replica transactions][replicas] pin a tablet per shard. [Semi-sync acknowledgment][semi] confirms receipt in a relay log, not application on every replica. [Lag][shards] also affects a single shard. |

**Conditional write.** Suppose two requests run `UPDATE decision SET state='approved' WHERE id=7 AND state='pending'` on A. The first locks and changes the row. A competing update can wait, then match zero after commit or succeed after rollback. [InnoDB locks][locks] and the [update predicate][update] protect that transition. A zero match is not a transaction error. If the caller still writes B, even `TWOPC` can commit that write without a new approval. If it skips B on a retry, zero cannot distinguish its own lost success, another winner, or a missing row. In `MULTI` it can also leave the partial result unrepaired.

**Negative read.** A transaction finds no blocking row on B with a [plain SELECT][consistent]. Another inserts it and commits. The first transaction writes approval on A and can commit without rechecking B. A local `FOR UPDATE` range scan can block the insert under `REPEATABLE READ`. Ordinary searches at `READ COMMITTED` generally do not lock gaps. The [index and isolation level][gaps] matter. Even a local lock need not last through the distributed decision. Consider the reverse access order. Touch A first so it manages the transaction, then check B with a locking read. If B has only an [unrecorded SELECT][select], [prepare releases the empty participant][prepare] before A commits.

## What survives a lost reply

- **MySQL client.** The [documented SQL path][distributed] provides no receipt before commit. On a two-phase commit error, `SHOW WARNINGS` can reveal the distributed transaction ID (DTID). The [warning includes the phase][warning]. Read it on the [same connection][mysql] before a [non-SHOW statement clears it][clear]. If VTGate vanishes first, a new connection does not inherit it. The [ordinary commit path][normal] supplies no DTID for `SINGLE` or `MULTI`.
- **Client with a DTID.** Another VTGate can [route the ID to A's primary][route] for `SHOW TRANSACTION STATUS FOR '<dtid>'`. The [upstream test][teststatus] checks the warning and empty result after conclusion. No row can mean never recorded, already committed, or already rolled back. `SHOW UNRESOLVED TRANSACTIONS` [lists by keyspace][status] with an [age cutoff][cutoff]. The fields contain no application request key.
- **Native Vitess client.** Before an explicit `COMMIT`, a Go client can inspect [SessionPb][client] from the last [Execute response][response]. The [session][session] includes ordered shard targets and transaction IDs. Given the unchanged first normal session in a two-shard `TWOPC`, the [manager selection][phases] and [DTID format][format] let it derive a candidate `keyspace:shard:transaction_id`. This implementation detail cannot prove creation or the final outcome. A one-call write offers no intervening session to save.

**Retry consequence.** A timeout is not evidence that nothing happened. A fresh `COMMIT` [does nothing outside a transaction][order]. Reissuing the writes starts a different attempt. Without durable application evidence tying the request to its effects, an empty status and a missing Action do not establish that replay is safe.

## Auxiliary lookup work

A [consistent lookup vindex][vindexes] uses separate sessions. A new mapping [uses PRE][pre]. A changed value [creates the new mapping and schedules deletion of the old one in POST][post]. VTGate [commits PRE, then the normal sessions, then POST][order]. Only the middle group enters two-phase commit. PRE failure stops the normal commit. A later abort can leave a mapping without an owner. POST failure can return success with a warning. The documented limitation also excludes inserting then updating or deleting the same lookup value in one transaction. Neither `SINGLE` nor a normal-group DTID describes all these physical writes.

## Open checks for a candidate Store

These are proposed schedules, not promises about a particular schema, driver, or deployment.

1. With two shards and one writer, pause after A's decision. Run one primary scatter, then delay its B read past B's commit in a second run that samples A before commit. Compare a fresh primary read with a replica read while only B lags. Record pairs and waits.
2. With two clients, race the conditional update and repeat with the first transaction rolled back. Then race an insert against a missing indexed range on B. Compare plain and locking reads at both local isolation levels. Pause after B prepares to check whether the insert still waits.
3. Drop VTGate before A's decision, after it, and after cleanup but before reply in separate runs. Save the native session before commit. Compare the candidate ID, SQL warnings on a surviving error path, status through a second gateway, both primary rows, and a same-request retry. Repeat with `MULTI` between commits and `SINGLE` after a local commit.
4. Put the conditional write on B and restart prepared B after A commits. Check whether the recovered row reflects the original update and inspect any unresolved redo. Separately fail the owner commit after PRE, then fail POST after owner success. Compare the mapping, owner, warning, and normal-group status.

[distributed]: https://vitess.io/docs/24.0/reference/features/distributed-transaction/
[shards]: https://vitess.io/docs/24.0/user-guides/configuration-advanced/shard-isolation-atomicity/
[repair]: https://vitess.io/docs/24.0/user-guides/configuration-advanced/troubleshooting-atomic-transactions/
[isolation]: https://vitess.io/docs/24.0/reference/compatibility/mysql-compatibility/
[replicas]: https://vitess.io/docs/24.0/reference/query-serving/replicatx/
[vindexes]: https://vitess.io/docs/24.0/reference/features/vindexes/
[consistent]: https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html
[semi]: https://dev.mysql.com/doc/refman/8.4/en/replication-semisync.html
[locks]: https://dev.mysql.com/doc/refman/8.4/en/innodb-locks-set.html
[update]: https://dev.mysql.com/doc/refman/8.4/en/update.html
[gaps]: https://dev.mysql.com/doc/refman/8.4/en/innodb-transaction-isolation-levels.html
[empty]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/twopc.go#L362-L394
[phases]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L263-L354
[scatter]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/scatter_conn.go#L701-L753
[guard]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/executorcontext/safe_session.go#L545-L601
[normal]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L209-L261
[resolve]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L519-L569
[reads]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/plan_execute.go#L164-L175
[singletest]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/test/endtoend/transaction/single/main_test.go#L236-L272
[age]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/tx_engine.go#L120-L135
[prepare]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/dt_executor.go#L60-L94
[create]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/twopc.go#L312-L342
[redo]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/dt_executor.go#L103-L140
[failure]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L356-L390
[decision]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/dt_executor.go#L237-L269
[transition]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/twopc.go#L344-L360
[finish]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/dt_executor.go#L142-L188
[resume]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L597-L615
[status]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/engine/transaction_status.go#L67-L101
[watch]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/tx_engine.go#L593-L620
[listener]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/txresolver/tx_resolver.go#L52-L95
[restart]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/tx_engine.go#L178-L193
[replay]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/tx_engine.go#L478-L517
[manual]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtctl/grpcvtctldserver/server.go#L2640-L2689
[manualrm]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletmanager/rpc_transaction.go#L60-L71
[default]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/tx_pool.go#L48-L55
[local]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/tx_pool.go#L329-L355
[select]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/query_executor.go#L294-L328
[warning]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L388-L409
[mysql]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/plugin_mysql_server.go#L798-L820
[clear]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/plan_execute.go#L134-L145
[route]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L660-L666
[cutoff]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vttablet/tabletserver/dt_executor.go#L358-L369
[client]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vtgateconn/vtgateconn.go#L66-L89
[response]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/proto/vtgate.proto#L232-L244
[session]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/proto/vtgate.proto#L58-L111
[format]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/dtids/dtids.go#L33-L56
[order]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/tx_conn.go#L128-L176
[pre]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L339-L353
[post]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/vtgate/vindexes/consistent_lookup.go#L435-L458
[classify]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/vt/sqlparser/analyzer.go#L440-L447
[teststatus]: https://github.com/vitessio/vitess/blob/6e338ad392c49f468931e81d5db78831965b27ac/go/test/endtoend/transaction/twopc/twopc_test.go#L999-L1053
