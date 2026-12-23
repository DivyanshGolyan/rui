---
name: verify-mysql-ownership
description: Model-check who may write a MySQL Store and what a Host concludes after losing its connection around a COMMIT (fence, reconnect, lock reclaim, rerun, rewind and redo). Use when a change touches mysql_open.zig open/reclaim, Mysql.zig's fence, lost/settleLostCommit/recover/rewind/reconnect, mysql_commit.zig, Store.zig's recoverRerun/fence/rewindLost/closeGroup, write_batch.zig's commitsWithWrites/holds, the Store queue's drain, or the store row's epoch and store_lane's commit_seq rules in docs/contracts/host.md.
---

# Verify MySQL Store ownership

A TLA+ model in `tests/formal/mysql_ownership/` checks every interleaving, within small bounds, of two Hosts opening one MySQL database, a transaction's messages running on the server after its client lost the connection, the server ending sessions, and the Host's reconnect deciding whether the transaction landed. One transaction covers one Access or a group of them across loop passes. Each model response counts toward `Group.limit` in `src/execution_turn.zig`, and a pass without responses counts once. Tests cannot reach these orders; the model can.

## The rules

Each is an invariant in `MysqlOwnership.tla`. The harm is what a user would see if it broke.

| Invariant | Rule | Harm if broken |
| --- | --- | --- |
| `SavedOnce` | A batch is saved at most once, however often it runs. | Duplicated Turns, messages or Actions. |
| `SavedMeansSaved` | A Host that reports a batch saved is right. | Lost work reported as done. |
| `NotSavedMeansNotSaved` | A Host that reports nothing saved stays right. | A caller retries and duplicates work. |
| `RerunOnlyUnsaved` | A transaction's Accesses run again only while nothing of them is saved. | Spurious fence, or a duplicate if the fence were weaker. |
| `NoGapInSavedWork` | A Host's saved Accesses are a prefix of its work. | A pass's later facts land while earlier ones it already answered are lost. |
| `RefusedMeansNotSaved` | An Access whose row guard refused, answered as refused, is never saved later. | A caller told "refused" finds the work done, or acts twice. |
| `OnlyLatestOwnerWrites` | Once another Host opens the Store, nothing the earlier one sent commits. | Two Hosts writing one Store. |

## Run it

```sh
python3 tests/formal/check.py --trace
```

It needs Java 11 or later and fetches TLC 1.7.4 once (SHA-256 pinned, cached in `~/.cache/rui`; set `TLA2TOOLS` to a local jar offline). CI runs it on changes under `tests/formal/` (see `tests/ci/test_formal_models.py`).

Two configs check this model. `ExactLock.cfg` assumes `GET_LOCK` excludes every other live session, as on one MySQL server; all seven rules must hold. `AdvisoryLock.cfg` lets the lock stop excluding a live session (a proxy or cluster route), because the contract says `GET_LOCK` "only refuses early" and the epoch fence owns the Store; there `SavedOnce`, `SavedMeansSaved`, `NoGapInSavedWork` and `OnlyLatestOwnerWrites` must still hold, and `RerunOnlyUnsaved` and `RefusedMeansNotSaved` are known findings (below). The mutation switches `BreakFenceEpoch`, `BreakLockWait`, `BreakSettleEpoch`, `BreakGroupArm`, `BreakRedoCheck` and `BreakGuardRollback` each remove one guard; `MUTATIONS` in `tests/formal/check.py` lists which rule each must break.

Read every result, passing or failing, with the pstack `/statechart` skill: give it the spec, one of the configs and `tests/formal/mysql_ownership/view.mjs` as the view.

## Does my change touch it?

The model describes these, at the sync commit below:

| Model action | Code |
| --- | --- |
| `HostOpens`, `HostRefused` | `src/store/engine/mysql_open.zig` `open`: `GET_LOCK` under the database's name (`lockName`; lanes after the first use a name of their own), then one transaction raising `store.epoch` and reading `commit_seq` |
| `HostSendsBatch`, `ServerRuns` | `src/store/engine/Mysql.zig` `writeSave` (`UPDATE store_lane SET commit_seq=IF(commit_seq=? AND (SELECT epoch FROM store WHERE slot=1 FOR SHARE)=?,commit_seq+1,NULL) ... WHERE lane=?` and `fence_guard`, right before COMMIT; the model has one lane, `mysql_lanes` has several) from `appendCommit` and `queueCommit`; whether an Access rides its own COMMIT is `write_batch.commitsWithWrites`, and its COMMIT shares the writes' message only when every write took a row guard (`access.zig` `guardRows`, `bindCommit`) |
| `ServerRefuses`, `HostGuardRefused`, `HostRolledBack` | A write's row guard (`Mysql.zig` `guardRows`, the same `DO JSON_EXTRACT(IF(ROW_COUNT()...))` as `fence_guard`) refuses with error 3141, so the server runs nothing after it, COMMIT included, and leaves the transaction open; `access.zig` `runWrite` reads it with `stepRowGuard` and answers the write's refusal, and the Access's `abandon` sends `ROLLBACK` before anything else (`Mysql.zig` control `.rollback`), since a later `START TRANSACTION` would commit the open writes |
| `HostWritesAccess`, `HostWrote` | An Access whose COMMIT does not ride its writes (a held group, or a write that could not take a row guard, `keepCommitOut`): `access.zig` `sendCommit` and `receiveCommit` sending the writes without a COMMIT (`sendWrites`, `sendNext`, `receiveWrites`). No savepoint is sent: an Access that fails after sending writes rolls the whole group back (`Mysql.zig` `rolledBackGroup`) and the group is given up as in `Redo` |
| `HostHolds` | `write_batch.finish` given `Store.groupFacts` (`holds`), whose hold leaves `Store.batch` open and `write_batch.outlived` until the group's COMMIT |
| `HostCommitsGroup` | `Store.closeGroup`, reached from `requestDurable` (an outside thread's settle, or a handoff without a ticket), `Store.close`, and the loop's pass end (`closePass`) once `groupEnd` in `src/execution_turn.zig` closes (a pass that made no progress, an ending Host, a redo, or a full group). A loop durability ticket waits for it (`durableTicketHeld`, `Syncer.askHeld`), and `landGroupTickets` lands it after the COMMIT; `rewindLost` drops the tickets of a group it gives up (`giveUpAsked`) |
| `HostResends` | `Store.recoverRerun` and the replay in `queue.zig` `drain`, whose second `finish` is offered no group facts, so it never holds |
| `HostCommitted`, `HostFenceFailed` | `Mysql.zig` `committed`; `stepFence` (error 1048 on the fence, or 3141 from the guard after it when the fence matched no row), read by `readPrefix` when the COMMIT rode the writes and by `stepCommit` otherwise |
| `HostLosesConnection` | `Mysql.zig` `lost`, which takes its failure and rerunnable from `mysql_commit.lost` (`committing` picks CommitOutcomeUnknown, `armed` picks rerunnable). `Store.zig` `classify` picks what follows: rerun when `defersFence` (`mysql_commit.defers`), rewind and redo when `rewinds` (`mysql_commit.rewinds`), otherwise `fence`. `armRerun` disarms rerun once the group `outlived` its drain. With more than one lane, a loss after the COMMIT answer sets `mysql_commit.Tail` to `lost` and `settleLostTail` proves the save by reconnecting. A lane that runs on its own (`State.independent`) closes the `RecoveryGate` and recovers by itself (see Several lanes) |
| `Redo` (in `Decide`) | `Store.rewindLost` with `Mysql.zig` `rewind` (reconnect unless `replaced` or the server rolled the group back, then check the owner row is unchanged, `reconnectUnsaved`), and the loop's `redoLostPass` in `src/server_execution.zig`, which takes `Store.redoLost`'s lane mask and releases only those lanes' slots (`releaseLost`): the group's Accesses are written again from the Store. An independent lane redoes its own work in `lane_unit.zig` `resumeRecovery` |
| `HostReclaimReads`, `HostReclaimsLock`, `HostLockTimesOut`, `HostLosesReclaim` | `Mysql.zig` `reconnect`; `settleLostCommit`, which decides saved, not saved or ownership lost with `mysql_commit.settle`; `recover`, which decides with `mysql_commit.recover` and `reconnectUnsaved`; `mysql_open.zig` `reclaim` (IS_USED_LOCK and epoch, KILL, `GET_LOCK(db,10)`, epoch and commit_seq). An independent lane sends the same `Reclaim` request without waiting, from `Mysql.zig` `Recovery`, and decides with `mysql_commit.prove` |
| `ServerEndsSession`, `ServerForgetsLock` | The MySQL server: a session outlives its client until KILL or a timeout; user locks free when the session ends |
| `HostCloses` | `Mysql.zig` close via `mysql_open.releaseLock` |

Sync commit: `09b831b` (main, 2026-12-23).

Run `git diff 09b831b -- src/store/engine/Mysql.zig src/store/engine/mysql_commit.zig src/store/engine/mysql_open.zig src/store/Store.zig src/store/write_batch.zig src/store/queue.zig src/store/access.zig` and look for changes to the functions above. A change that leaves what each action does and what it treats as one step unchanged needs no model edit. Otherwise change the model first, run the check, then the code.

Modelling choices: an armed lone Access is one message (writes with their row guards, fence, COMMIT), and a group is several (writes, more writes, then the fence and COMMIT alone), so a loss before the COMMIT message has no server effect; a message the server holds runs whole, stops at a failed fence, or stops at a refused row guard with its transaction open; writes take no lock on the `store` row, but a failed fence keeps it locked, so another session's fence and another Host's epoch raise wait for that session to end; reconnect retries are folded into `MaxLosses`; the byte cap, the announcement cap, reads after COMMIT, ids and the dispatch survey are left out. Bounds: two Hosts, three Accesses, groups of at most as many Accesses as a Host has work, at most two connection losses and six server sessions.

## A violation: bug or modelling error?

Turn the path into the code's steps, one action per step, and replay it against the real code: a `src/store/mysql_testing.zig` test with `testing_drop` and a second connection on the MySQL fixture, or by reading the functions in the table. If the code cannot take a step the model took, the model is wrong: fix the model. If it can, it is a bug: report the path and the harm; do not weaken a rule or a bound to make it pass, and do not change product code unless asked.

## Changing the model on purpose

Keep each action pointing at code a reviewer can open, and one indivisible step per action. A new guard gets a `Break...` switch and a row in `MUTATIONS`. When a known finding is fixed, the check fails asking you to move that rule into the config's holding list. Move the sync commit forward only after confirming the table above describes the code at the new commit.

## Known finding

Under `AdvisoryLock.cfg`, `RerunOnlyUnsaved` breaks: a Host loses its connection while COMMIT is in flight; on reconnect `IS_USED_LOCK` shows no holder, so it skips KILL, takes `GET_LOCK` at once and reads `commit_seq` unchanged; it reruns the batch; then the old session's message commits. The rerun's fence then matches no row, so the Host fences and exits instead of duplicating, and the batch is in fact saved. `reclaim` reads `commit_seq` as final once it holds the lock, so its "nothing landed" leans on the lock, which the contract calls advisory. No data is lost or duplicated; the cost is a fenced Host and an unknown outcome. It matters only where `GET_LOCK` is not one server's lock (for example Group Replication multi-primary), which Rui does not support: one MySQL server is the one writer (docs/contracts/host.md, Exclusive Store ownership). The config stays to show the epoch fence alone keeps the safety rules.

The same race breaks `RefusedMeansNotSaved` there: the rerun's row guard refuses because the old session's message, which commits after it, saved the batch, so the Host answers "refused" for saved work. The cause and the scope are the ones above.

## Several lanes

`tests/formal/mysql_lanes/MysqlLanes.tla` adds the lane dimension Store lanes need: each lane is its own MySQL connection with its own `GET_LOCK` and its own `store_lane.commit_seq`, the epoch stays on `store`, and ids come from one Host counter. A unit leaves as two messages, its writes in an open transaction and then the fence with COMMIT; a lane whose COMMIT did not land settles, rewinds and redoes alone. It leaves out groups, row guards and rerun, which this model covers for one lane. `Lanes.cfg` checks two Hosts with two lanes each, one loss or crash, and five sessions. `LanesTwoLosses.cfg` checks two losses, so a lane can lose its COMMIT answer, settle it saved and then lose again, or two lanes can be lost at once (the lost-lane mask `Store.redoLost` returns); it keeps one unit on Host A to fit one worker (2.9 million states, about 5 minutes). `LaneRecovery.tla` in the same directory models lanes recovering independently, with `Recovery.cfg` and `FullGroup.cfg`; `LaneReplay.tla` refines its settle step for one group of two members through repeated losses, with `Replay.cfg`; `RECOVERY_RULES` in `tests/formal/check.py` lists its rules.

| Invariant | Rule | Guard that keeps it (mutation switch) |
| --- | --- | --- |
| `SavedOnce`, `SavedMeansSaved`, `NoGapInSavedWork` | As above, per lane. | |
| `OnlyLatestOwnerWrites` | A stale lane's COMMIT never lands after another Host opens. | The lane fence also compares the epoch (`BreakLaneEpoch`). |
| `RedoOnlyUnsaved` | A lost lane redoes a unit only while it is unsaved. | The lane's reconnect waits for its own `GET_LOCK` (`BreakLaneLock`). |
| `NoIdTwice` | Two saved rows never share an id. | A lost lane rewinds alone while other lanes keep committing, so its reload never lowers the shared counter: `max(counter, max(mark, ceiling) + 1)` (`BreakMonotone`). |

| Action | Code |
| --- | --- |
| `LaneLoses` | `Mysql.zig` `lost`; after the COMMIT answer on a multi-lane Store, `mysql_commit.Tail.on(.lost_after_answer)` |
| `LaneReclaimReads`, `LaneReclaimsLock` | `Mysql.zig` `settleLostTail` and `reconnectUnsaved` (the lane's own `GET_LOCK` and `commit_seq`) |
| `LoseCommit`, `LostSocket` | `Mysql.zig` `lost` calls `beginRecovery` with what the lost COMMIT may have done (`Recovery.Target`) |
| `Reconnect`, `WindowPasses` | `Recovery.advance` in `backoff` and `login`; `nextAttempt` allows a few reconnects a minute, then the Host is fenced |
| `Inspect` | `Recovery.advance` in `send`, `answer` and `release`: a known predecessor is awaited, a foreign owner or epoch fences |
| `Prove`, `Publish` | `mysql_commit.prove`: saved, or discarded and reloaded (`discard`, `reload`); `lane_unit.zig` `resumeRecovery` finishes the group or repeats its unsaved members |
| A lane's redo | `Store.redoLost` returns the lost lanes; `server_execution.zig` `releaseLost` drops only slots whose Session is homed there |

Each PR that builds lanes maps its functions onto these actions here.
