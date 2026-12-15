---------------------------- MODULE MysqlOwnership ----------------------------
(***************************************************************************)
(* Who may write a MySQL Store, and what a Host may conclude after it      *)
(* loses its connection around a COMMIT.                                   *)
(*                                                                         *)
(* Code it describes (map and sync commit in the verify-mysql-ownership    *)
(* skill under .claude/skills):                                            *)
(*   src/store/engine/mysql_open.zig  open, reclaim                        *)
(*   src/store/engine/Mysql.zig       writeFence, lost,                    *)
(*                                    settleLostCommit, recover, reconnect *)
(*   src/store/Store.zig              recoverRerun, armRerun, fence,       *)
(*                                    groupHolds, closeGroup               *)
(*   src/store/write_batch.zig        commitsWithWrites, holds             *)
(*                                                                         *)
(* One transaction covers one Access or a group of them. Its one          *)
(* ownership check is the fence, sent right before COMMIT:                 *)
(*   UPDATE store SET commit_seq=IF(epoch=<seen> AND commit_seq=<seen>,    *)
(*     commit_seq+1,NULL) WHERE slot=1                                     *)
(* which fails (commit_seq is NOT NULL) when another Host opened the Store *)
(* or committed since, so the COMMIT after it never runs. A lone armed     *)
(* Access is one message: START TRANSACTION, its writes, the fence and     *)
(* COMMIT (`appendCommit`). A group spreads one transaction over several   *)
(* messages: each carries one Access's writes, with no savepoint (an      *)
(* Access that fails after sending writes rolls the whole group back and  *)
(* gives it up, as `rewind` below), and the last carries the fence and     *)
(* COMMIT alone (`closeGroup`), or with the last Access's writes when the  *)
(* group's end is known first. Writes take no lock on the `store` row,    *)
(* so another Host may open the Store while a group is open; the group's   *)
(* fence then fails. A failed fence keeps the row locked until its        *)
(* session ends.                                                           *)
(*                                                                         *)
(* A group that outlives the drain that opened it holds Accesses whose     *)
(* callers have returned, so the queue can no longer replay them: the      *)
(* Store disarms rerun (`armRerun` with `outlived`). A group lost          *)
(* with nothing saved is given up instead (`rewind`): the Host reconnects, *)
(* checks the owner row still reads what it last saw, and redoes the       *)
(* group's work from the Store, so its Accesses are written again. A       *)
(* server session outlives its client's connection until the server ends   *)
(* it (KILL, wait_timeout, a reset), and it may still run a message it     *)
(* received; that is the race this model exists for.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    WorkA,        \* Accesses Host "A" writes; it may open first
    WorkB,        \* Accesses Host "B" writes: a restart's new Host,
                  \* or a second Host pointed at the same database
    MaxSessions,  \* bound on server sessions ever opened
    MaxLosses,    \* bound on lost connections in one behaviour
    LockMayVanish,\* GET_LOCK can stop excluding a live session: a proxy or
                  \* cluster route reaches a server that does not hold it.
                  \* Multi-primary is unsupported, but the contract says
                  \* GET_LOCK "only refuses early", so the safety rules must
                  \* hold with this TRUE.
    \* Switches that break one guard each, so the checks can be seen failing.
    \* All FALSE describes the code.
    BreakFenceEpoch,    \* the fence compares commit_seq only
    BreakLockWait,      \* reclaim reads commit_seq without waiting for GET_LOCK
    BreakSettleEpoch,   \* settleLostCommit ignores a changed epoch
    BreakGroupArm,      \* a group stays armed after it outlives its drain
    BreakRedoCheck,     \* a lost group COMMIT is redone without settling it
    GuardsInSql,        \* a lone Access's row-count guards run inside its whole
                        \* message, before the fence, so its COMMIT can ride it
    BreakGuardRollback  \* a refused whole message is answered without ROLLBACK

None == 0
Hosts == {"A", "B"}
Work == [h \in Hosts |-> IF h = "A" THEN WorkA ELSE WorkB]

VARIABLES
    dbEpoch,    \* store.epoch
    dbSeq,      \* store.commit_seq
    log,        \* committed Accesses: <<host, access, fence epoch, epoch at commit>>
    lock,       \* session holding GET_LOCK(database), or None
    sess,       \* [1..MaxSessions -> session]
    nextSid,    \* next unused session id
    owner,      \* [epoch -> Host that opened it]
    pc,         \* each Host's phase
    mode,       \* "settle" (lost COMMIT), "recover" (lost before COMMIT, armed)
                \* or "rewind" (lost before COMMIT, not armed)
    epoch,      \* State.epoch
    seq,        \* State.commit_seq
    conn,       \* the session this Host's connection reaches, or None
    held,       \* State.connection_id: the session the Host took GET_LOCK on
    batch,      \* the next Access this Host writes
    gfrom,      \* first Access in the Host's open transaction, None when none is
    gto,        \* last Access whose writes the Host put in it, None when none is
    outlived,   \* write_batch.outlived(Store.batch): it outlived the drain that opened it
    rerun,      \* its writes are on their second run, so no longer armed
    outcome,    \* [Hosts -> [access -> what the Host told its caller]]
    losses

vars == <<dbEpoch, dbSeq, log, lock, sess, nextSid, owner, pc, mode, epoch,
          seq, conn, held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

Sids == 1..MaxSessions
NoTxn == [open |-> FALSE, row |-> FALSE, h |-> "none", e |-> 0, from |-> 0, to |-> 0]
NoMsg == [k |-> "none", f |-> 0, t |-> 0, e |-> 0, c |-> 0, h |-> "none"]
Outcomes == {"none", "saved", "notSaved", "refused", "unknown"}
MaxWork == CHOOSE n \in {Work[h] : h \in Hosts} : \A h \in Hosts : Work[h] <= n

Init ==
    /\ dbEpoch = 0 /\ dbSeq = 0 /\ log = <<>> /\ lock = None
    /\ sess = [s \in Sids |-> [alive |-> FALSE, msg |-> NoMsg, reply |-> "none", txn |-> NoTxn]]
    /\ nextSid = 1
    /\ owner = <<>>
    /\ pc = [h \in Hosts |-> "down"]
    /\ mode = [h \in Hosts |-> "none"]
    /\ epoch = [h \in Hosts |-> 0]
    /\ seq = [h \in Hosts |-> 0]
    /\ conn = [h \in Hosts |-> None]
    /\ held = [h \in Hosts |-> None]
    /\ batch = [h \in Hosts |-> 1]
    /\ gfrom = [h \in Hosts |-> None]
    /\ gto = [h \in Hosts |-> None]
    /\ outlived = [h \in Hosts |-> FALSE]
    /\ rerun = [h \in Hosts |-> FALSE]
    /\ outcome = [h \in Hosts |-> [b \in 1..MaxWork |-> "none"]]
    /\ losses = 0

Attached(s) == \E h \in Hosts : conn[h] = s
NewSession ==
    [sess EXCEPT ![nextSid] = [alive |-> TRUE, msg |-> NoMsg, reply |-> "none", txn |-> NoTxn]]
\* A transaction whose fence failed still holds the `store` row it locked, so
\* another session's fence and another Host's epoch raise wait for it to end.
RowHeld(s) == \E t \in Sids : t # s /\ sess[t].alive /\ sess[t].txn.row
AnyRowHeld == \E t \in Sids : sess[t].alive /\ sess[t].txn.row
\* The transaction's Accesses commit together, so they hear one answer.
TellGroup(h, what) ==
    outcome' = [outcome EXCEPT ![h] =
        [b \in 1..MaxWork |-> IF gfrom[h] <= b /\ b <= gto[h] THEN what ELSE outcome[h][b]]]
\* `armRerun`: the queue may replay the drain it is finishing, but never a
\* transaction that outlived one, whose earlier Accesses answered their callers
\* and are gone, nor one already on its second run.
Armed(h) == ~rerun[h] /\ (BreakGroupArm \/ ~outlived[h])
\* `recoverRerun` replays the drain being finished: the whole transaction while
\* it has not outlived its drain, and its last Access alone once it has.
Drain(h) == IF outlived[h] THEN gto[h] ELSE gfrom[h]
\* The Store fences: the Host drains and exits; its connection closes.
FenceWith(h, what) ==
    /\ TellGroup(h, what)
    /\ pc' = [pc EXCEPT ![h] = "fenced"]
    /\ conn' = [conn EXCEPT ![h] = None]
\* COMMIT publishes every Access the transaction holds.
LogGroup(l, h, from, to, e, ep) ==
    l \o [i \in 1..(to - from + 1) |-> <<h, from + i - 1, e, ep>>]

(* mysql_open.open: GET_LOCK(db, 0), then one transaction raises epoch. It  *)
(* updates the `store` row, so it waits for a failed fence's session to end.*)
HostOpens(h) ==
    /\ pc[h] = "down" /\ lock = None /\ nextSid \in Sids /\ ~AnyRowHeld
    /\ sess' = NewSession
    /\ nextSid' = nextSid + 1
    /\ lock' = nextSid
    /\ dbEpoch' = dbEpoch + 1
    /\ owner' = Append(owner, h)
    /\ epoch' = [epoch EXCEPT ![h] = dbEpoch + 1]
    /\ seq' = [seq EXCEPT ![h] = dbSeq]
    /\ conn' = [conn EXCEPT ![h] = nextSid]
    /\ held' = [held EXCEPT ![h] = nextSid]
    /\ pc' = [pc EXCEPT ![h] = "ready"]
    /\ UNCHANGED <<dbSeq, log, mode, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* GET_LOCK(db, 0) answers 0: `store_locked`.                               *)
HostRefused(h) ==
    /\ pc[h] = "down" /\ lock # None
    /\ pc' = [pc EXCEPT ![h] = "refused"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, sess, nextSid, owner, mode, epoch,
                   seq, conn, held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* An armed lone Access rides its own COMMIT (`commitsWithWrites`,          *)
(* `appendCommit`): writes, fence and COMMIT leave as one message.          *)
HostSendsBatch(h) ==
    /\ pc[h] = "ready" /\ batch[h] <= Work[h] /\ conn[h] # None
    /\ gfrom[h] = None /\ Armed(h)
    /\ sess' = [sess EXCEPT ![conn[h]].msg =
                  [k |-> "whole", f |-> batch[h], t |-> batch[h],
                   e |-> epoch[h], c |-> seq[h], h |-> h]]
    /\ gfrom' = [gfrom EXCEPT ![h] = batch[h]]
    /\ gto' = [gto EXCEPT ![h] = batch[h]]
    /\ batch' = [batch EXCEPT ![h] = batch[h] + 1]
    /\ pc' = [pc EXCEPT ![h] = "committing"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   conn, held, outlived, rerun, outcome, losses>>

(* An Access that does not commit with its writes sends them alone: they    *)
(* open the transaction when it is new, else join it, which only a group   *)
(* that outlived its drain does.                                            *)
HostWritesAccess(h) ==
    /\ pc[h] = "ready" /\ batch[h] <= Work[h] /\ conn[h] # None
    /\ \/ gfrom[h] = None
       \/ outlived[h] /\ ~rerun[h]
    /\ sess' = [sess EXCEPT ![conn[h]].msg =
                  [k |-> "writes", f |-> batch[h], t |-> batch[h],
                   e |-> epoch[h], c |-> seq[h], h |-> h]]
    /\ gfrom' = [gfrom EXCEPT ![h] = IF gfrom[h] = None THEN batch[h] ELSE gfrom[h]]
    /\ gto' = [gto EXCEPT ![h] = batch[h]]
    /\ batch' = [batch EXCEPT ![h] = batch[h] + 1]
    /\ pc' = [pc EXCEPT ![h] = "writing"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   conn, held, outlived, rerun, outcome, losses>>

(* recoverRerun: the queue replays the drain it is finishing on a fresh      *)
(* transaction, and the COMMIT follows the writes, never riding them,       *)
(* because a replay is not armed. A replayed batch never holds.             *)
HostResends(h) ==
    /\ pc[h] = "ready" /\ rerun[h] /\ gfrom[h] # None /\ conn[h] # None
    /\ sess' = [sess EXCEPT ![conn[h]].msg =
                  [k |-> "writes", f |-> gfrom[h], t |-> gto[h],
                   e |-> epoch[h], c |-> seq[h], h |-> h]]
    /\ pc' = [pc EXCEPT ![h] = "writing"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   conn, held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* The writes' own OK arrives. The Access answers its caller provisionally: *)
(* true in Host memory, durable only once the transaction commits.          *)
HostWrote(h) ==
    /\ pc[h] = "writing" /\ conn[h] # None /\ sess[conn[h]].reply = "ok"
    /\ sess' = [sess EXCEPT ![conn[h]].reply = "none"]
    /\ pc' = [pc EXCEPT ![h] = "ready"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   conn, held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* `write_batch.finish` holding the group: the drain that wrote the          *)
(* transaction's last Access ended with it still open, so that Access has    *)
(* answered its caller and the queue can no longer replay the transaction.  *)
HostHolds(h) ==
    /\ pc[h] = "ready" /\ gfrom[h] # None /\ ~outlived[h] /\ ~rerun[h]
    /\ outlived' = [outlived EXCEPT ![h] = TRUE]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, sess, nextSid, owner, pc, mode,
                   epoch, seq, conn, held, batch, gfrom, gto, rerun, outcome, losses>>

(* `closeGroup`: a durability ticket, an outside thread's settle, the byte   *)
(* cap or the loop's pass end sends the group's fence and COMMIT alone.    *)
HostCommitsGroup(h) ==
    /\ pc[h] = "ready" /\ gfrom[h] # None /\ conn[h] # None
    /\ sess' = [sess EXCEPT ![conn[h]].msg =
                  [k |-> "commit", f |-> None, t |-> None,
                   e |-> epoch[h], c |-> seq[h], h |-> h]]
    /\ pc' = [pc EXCEPT ![h] = "committing"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   conn, held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* With GuardsInSql, a group whose end is known before its last Access     *)
(* writes (the loop's capped pass, `closeAtWrite`) sends that Access's    *)
(* writes with the group's fence and COMMIT as one message.                *)
HostCommitsGroupWithWrites(h) ==
    /\ GuardsInSql
    /\ pc[h] = "ready" /\ batch[h] <= Work[h] /\ conn[h] # None
    /\ gfrom[h] # None /\ outlived[h] /\ ~rerun[h]
    /\ sess' = [sess EXCEPT ![conn[h]].msg =
                  [k |-> "last", f |-> batch[h], t |-> batch[h],
                   e |-> epoch[h], c |-> seq[h], h |-> h]]
    /\ gto' = [gto EXCEPT ![h] = batch[h]]
    /\ batch' = [batch EXCEPT ![h] = batch[h] + 1]
    /\ pc' = [pc EXCEPT ![h] = "committing"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   conn, held, gfrom, outlived, rerun, outcome, losses>>

(* The server runs a message it holds, whether or not anyone still reads     *)
(* the answer. Writes open the transaction or add to it. The fence waits for *)
(* another session's failed fence to end, and when it fails it stops the    *)
(* message before COMMIT and keeps the `store` row locked. Only COMMIT       *)
(* publishes, and it publishes the whole transaction.                       *)
ServerRuns(s) ==
    LET m == sess[s].msg
        t == sess[s].txn
        fenceHolds == /\ BreakFenceEpoch \/ m.e = dbEpoch
                      /\ m.c = dbSeq
        from == IF m.k = "whole" THEN m.f ELSE t.from
        to == IF m.k \in {"whole", "last"} THEN m.t ELSE t.to
        h == IF m.k = "whole" THEN m.h ELSE t.h
    IN /\ sess[s].alive /\ m.k # "none"
       /\ CASE m.k = "writes" /\ ~t.open ->
                 /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok",
                                 ![s].txn = [open |-> TRUE, row |-> FALSE, h |-> m.h, e |-> m.e,
                                             from |-> m.f, to |-> m.t]]
                 /\ UNCHANGED <<dbSeq, log>>
            [] m.k = "writes" /\ t.open ->
                 /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok", ![s].txn.to = m.t]
                 /\ UNCHANGED <<dbSeq, log>>
            [] m.k = "rollback" ->
                 /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok", ![s].txn = NoTxn]
                 /\ UNCHANGED <<dbSeq, log>>
            [] m.k = "whole" /\ t.open ->
                 \* START TRANSACTION commits an open transaction implicitly,
                 \* with no fence: what a missing ROLLBACK leaves behind.
                 /\ sess' = [sess EXCEPT ![s].txn = NoTxn]
                 /\ log' = LogGroup(log, t.h, t.from, t.to, t.e, dbEpoch)
                 /\ UNCHANGED dbSeq
            [] m.k = "whole" \/ (m.k \in {"commit", "last"} /\ t.open) ->
                 /\ ~RowHeld(s)
                 /\ IF fenceHolds
                    THEN /\ dbSeq' = dbSeq + 1
                         /\ log' = LogGroup(log, h, from, to, m.e, dbEpoch)
                         /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok", ![s].txn = NoTxn]
                    ELSE /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "fenced",
                                        ![s].txn = [open |-> TRUE, row |-> TRUE, h |-> h, e |-> m.e,
                                                    from |-> from, to |-> to]]
                         /\ UNCHANGED <<dbSeq, log>>
            [] OTHER ->
                 /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "fenced"]
                 /\ UNCHANGED <<dbSeq, log>>
       /\ UNCHANGED <<dbEpoch, lock, nextSid, owner, pc, mode, epoch, seq, conn,
                      held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* With GuardsInSql, a whole message's row-count guard may fail inside it,  *)
(* before the fence: its writes stay open and uncommitted, and the fence   *)
(* and COMMIT after it never run. The Host must ROLLBACK before it sends   *)
(* anything else on that session.                                          *)
ServerRefuses(s) ==
    LET m == sess[s].msg
        t == sess[s].txn
    IN /\ GuardsInSql /\ sess[s].alive
       /\ \/ m.k = "whole" /\ ~t.open
          \/ m.k = "last" /\ t.open
       /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "refused",
                       ![s].txn = [open |-> TRUE, row |-> FALSE, h |-> m.h, e |-> m.e,
                                   from |-> IF t.open THEN t.from ELSE m.f, to |-> m.t]]
       /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, pc, mode, epoch, seq, conn,
                      held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* The guard's refusal arrives. The Host sends ROLLBACK alone and answers   *)
(* only once it is done; BreakGuardRollback answers at once.               *)
HostGuardRefused(h) ==
    /\ pc[h] = "committing" /\ conn[h] # None /\ sess[conn[h]].reply = "refused"
    /\ IF BreakGuardRollback
       THEN /\ sess' = [sess EXCEPT ![conn[h]].reply = "none"]
            /\ TellGroup(h, "refused")
            /\ gfrom' = [gfrom EXCEPT ![h] = None]
            /\ gto' = [gto EXCEPT ![h] = None]
            /\ pc' = [pc EXCEPT ![h] = "ready"]
       ELSE /\ sess' = [sess EXCEPT ![conn[h]].reply = "none",
                           ![conn[h]].msg = [k |-> "rollback", f |-> None, t |-> None,
                                             e |-> epoch[h], c |-> seq[h], h |-> h]]
            /\ pc' = [pc EXCEPT ![h] = "rollingBack"]
            /\ UNCHANGED <<outcome, gfrom, gto>>
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq, conn,
                   held, batch, outlived, rerun, losses>>

(* `rewindLost` and the loop's redo: nothing of the group landed, so the    *)
(* Host gives it up and writes its Accesses again, from the first one the   *)
(* lost transaction held. Their callers were never told they were saved.    *)
Redo(h) ==
    /\ batch' = [batch EXCEPT ![h] = IF gfrom[h] = None THEN batch[h] ELSE gfrom[h]]
    /\ gfrom' = [gfrom EXCEPT ![h] = None]
    /\ gto' = [gto EXCEPT ![h] = None]
    /\ outlived' = [outlived EXCEPT ![h] = FALSE]
    /\ rerun' = [rerun EXCEPT ![h] = FALSE]
    /\ pc' = [pc EXCEPT ![h] = "ready"]
    /\ UNCHANGED <<outcome, seq, conn>>

(* ROLLBACK's OK: nothing of the refused message is saved, and the session *)
(* holds no transaction. A lone Access answers refused; a held group's     *)
(* Accesses, which answered their callers already, are redone from the     *)
(* Store (`rollBackGroup`, the loop's redo pass).                          *)
HostRolledBack(h) ==
    /\ pc[h] = "rollingBack" /\ conn[h] # None /\ sess[conn[h]].reply = "ok"
    /\ sess' = [sess EXCEPT ![conn[h]].reply = "none"]
    /\ IF outlived[h]
       THEN Redo(h)
       ELSE /\ TellGroup(h, "refused")
            /\ gfrom' = [gfrom EXCEPT ![h] = None]
            /\ gto' = [gto EXCEPT ![h] = None]
            /\ pc' = [pc EXCEPT ![h] = "ready"]
            /\ UNCHANGED <<seq, conn, batch, outlived, rerun>>
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch,
                   held, losses>>

(* The server ends a session no Host reads: its open transaction rolls      *)
(* back, an unrun message is dropped and GET_LOCK frees.                    *)
ServerEndsSession(s) ==
    /\ sess[s].alive /\ ~Attached(s)
    /\ sess' = [sess EXCEPT ![s] = [alive |-> FALSE, msg |-> NoMsg, reply |-> "none", txn |-> NoTxn]]
    /\ lock' = IF lock = s THEN None ELSE lock
    /\ UNCHANGED <<dbEpoch, dbSeq, log, nextSid, owner, pc, mode, epoch, seq,
                   conn, held, batch, gfrom, gto, outlived, rerun, outcome, losses>>

(* The lock no longer excludes the session that took it (see               *)
(* LockMayVanish). Counted as a loss to keep behaviours finite.             *)
ServerForgetsLock ==
    /\ LockMayVanish /\ lock # None /\ losses < MaxLosses
    /\ lock' = None
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, dbSeq, log, sess, nextSid, owner, pc, mode, epoch,
                   seq, conn, held, batch, gfrom, gto, outlived, rerun, outcome>>

(* COMMIT's own OK arrives (`committed`): every Access the transaction      *)
(* holds is saved together.                                                 *)
HostCommitted(h) ==
    /\ pc[h] = "committing" /\ conn[h] # None /\ sess[conn[h]].reply = "ok"
    /\ sess' = [sess EXCEPT ![conn[h]].reply = "none"]
    /\ seq' = [seq EXCEPT ![h] = seq[h] + 1]
    /\ TellGroup(h, "saved")
    /\ gfrom' = [gfrom EXCEPT ![h] = None]
    /\ gto' = [gto EXCEPT ![h] = None]
    /\ outlived' = [outlived EXCEPT ![h] = FALSE]
    /\ rerun' = [rerun EXCEPT ![h] = FALSE]
    /\ pc' = [pc EXCEPT ![h] = "ready"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, conn,
                   held, batch, losses>>

(* The fence failed: OwnershipLost. Nothing of this run saved,           *)
(* but an earlier run may have, so the Host claims nothing.                 *)
HostFenceFailed(h) ==
    /\ pc[h] = "committing" /\ conn[h] # None /\ sess[conn[h]].reply = "fenced"
    /\ sess' = [sess EXCEPT ![conn[h]].reply = "none"]
    /\ FenceWith(h, "unknown")
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, nextSid, owner, mode, epoch, seq,
                   held, batch, gfrom, gto, outlived, rerun, losses>>

(* `lost`: the connection drops. The session lives on until the server      *)
(* ends it. Lost while committing is CommitOutcomeUnknown and settles;      *)
(* lost before COMMIT is StoreConnectionLost, rerun while armed and         *)
(* otherwise given up and redone (`Store.fence` with `rewinds`).            *)
HostLosesConnection(h) ==
    /\ losses < MaxLosses
    /\ \/ /\ pc[h] = "committing"
          /\ pc' = [pc EXCEPT ![h] = "reconnect"]
          /\ mode' = [mode EXCEPT ![h] = "settle"]
          /\ UNCHANGED outcome
       \/ /\ pc[h] \in {"ready", "writing", "rollingBack"}
          /\ \/ gfrom[h] # None
             \/ batch[h] <= Work[h]
          /\ pc' = [pc EXCEPT ![h] = "reconnect"]
          /\ mode' = [mode EXCEPT ![h] = IF Armed(h) THEN "recover" ELSE "rewind"]
          /\ UNCHANGED outcome
    /\ conn' = [conn EXCEPT ![h] = None]
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, sess, nextSid, owner, epoch, seq,
                   held, batch, gfrom, gto, outlived, rerun>>

(* reclaim, first message: IS_USED_LOCK and the epoch on a new session.     *)
HostReclaimReads(h) ==
    /\ pc[h] = "reconnect" /\ nextSid \in Sids
    /\ sess' = NewSession
    /\ nextSid' = nextSid + 1
    /\ IF dbEpoch # epoch[h] \/ (lock # None /\ lock # held[h])
       THEN \* OwnershipLost or StoreLocked: no retry helps, the Store fences.
            FenceWith(h, "unknown")
       ELSE /\ conn' = [conn EXCEPT ![h] = nextSid]
            /\ pc' = [pc EXCEPT ![h] = "lockWait"]
            /\ UNCHANGED outcome
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, owner, mode, epoch, seq, held,
                   batch, gfrom, gto, outlived, rerun, losses>>

Decide(h, readEpoch, readSeq) ==
    IF mode[h] = "settle"
    THEN IF BreakRedoCheck /\ ~Armed(h) /\ readEpoch = epoch[h]
         THEN Redo(h)
         ELSE IF readEpoch # epoch[h] /\ ~BreakSettleEpoch
         THEN /\ FenceWith(h, "unknown")
              /\ UNCHANGED <<seq, batch, gfrom, gto, outlived, rerun>>
         ELSE IF readSeq = seq[h] + 1
         THEN \* Landed: success, the reads after COMMIT are sent again.
              /\ TellGroup(h, "saved")
              /\ seq' = [seq EXCEPT ![h] = seq[h] + 1]
              /\ gfrom' = [gfrom EXCEPT ![h] = None]
              /\ gto' = [gto EXCEPT ![h] = None]
              /\ outlived' = [outlived EXCEPT ![h] = FALSE]
              /\ rerun' = [rerun EXCEPT ![h] = FALSE]
              /\ pc' = [pc EXCEPT ![h] = "ready"]
              /\ UNCHANGED <<batch, conn>>
         ELSE IF readSeq = seq[h]
         THEN \* Not landed: `replaced`; recoverRerun replays the drain if armed.
              IF ~Armed(h)
              THEN Redo(h)
              ELSE /\ rerun' = [rerun EXCEPT ![h] = TRUE]
                   /\ gfrom' = [gfrom EXCEPT ![h] = Drain(h)]
                   /\ outlived' = [outlived EXCEPT ![h] = FALSE]
                   /\ pc' = [pc EXCEPT ![h] = "ready"]
                   /\ UNCHANGED <<outcome, seq, batch, gto, conn>>
         ELSE /\ FenceWith(h, "unknown")
              /\ UNCHANGED <<seq, batch, gfrom, gto, outlived, rerun>>
    ELSE IF mode[h] = "rewind"
    THEN IF readEpoch = epoch[h] /\ readSeq = seq[h]
         THEN Redo(h)
         ELSE /\ FenceWith(h, "unknown")
              /\ UNCHANGED <<seq, batch, gfrom, gto, outlived, rerun>>
    ELSE IF readEpoch = epoch[h] /\ readSeq = seq[h]
         THEN /\ rerun' = [rerun EXCEPT ![h] = TRUE]
              /\ gfrom' = [gfrom EXCEPT ![h] = IF gfrom[h] = None THEN None ELSE Drain(h)]
              /\ outlived' = [outlived EXCEPT ![h] = FALSE]
              /\ pc' = [pc EXCEPT ![h] = "ready"]
              /\ UNCHANGED <<outcome, seq, batch, gto, conn>>
         ELSE /\ FenceWith(h, "unknown")
              /\ UNCHANGED <<seq, batch, gfrom, gto, outlived, rerun>>

(* reclaim, second message: KILL the old session (if it held the lock),     *)
(* GET_LOCK(db, 10) waits for its end, then epoch and commit_seq. The read  *)
(* takes its own snapshot, so no open transaction blocks it.                *)
HostReclaimsLock(h) ==
    /\ pc[h] = "lockWait"
    /\ BreakLockWait \/ lock = None
    /\ lock' = IF BreakLockWait THEN lock ELSE conn[h]
    /\ held' = [held EXCEPT ![h] = conn[h]]
    /\ Decide(h, dbEpoch, dbSeq)
    /\ UNCHANGED <<dbEpoch, dbSeq, log, sess, nextSid, owner, mode, epoch, losses>>

(* GET_LOCK(db, 10) times out: StoreLocked, the Store fences.               *)
HostLockTimesOut(h) ==
    /\ pc[h] = "lockWait" /\ lock # None
    /\ FenceWith(h, "unknown")
    /\ UNCHANGED <<dbEpoch, dbSeq, log, lock, sess, nextSid, owner, mode, epoch,
                   seq, held, batch, gfrom, gto, outlived, rerun, losses>>

(* The reconnect's own connection drops, after GET_LOCK may have run.       *)
HostLosesReclaim(h) ==
    /\ pc[h] = "lockWait" /\ losses < MaxLosses
    /\ lock' \in IF lock = None THEN {None, conn[h]} ELSE {lock}
    /\ conn' = [conn EXCEPT ![h] = None]
    /\ pc' = [pc EXCEPT ![h] = "reconnect"]
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, dbSeq, log, sess, nextSid, owner, mode, epoch, seq,
                   held, batch, gfrom, gto, outlived, rerun, outcome>>

(* Every Access saved and nothing held open: RELEASE_ALL_LOCKS and close.   *)
HostCloses(h) ==
    /\ pc[h] = "ready" /\ batch[h] > Work[h] /\ gfrom[h] = None
    /\ lock' = IF lock = conn[h] THEN None ELSE lock
    /\ sess' = [sess EXCEPT ![conn[h]].alive = FALSE]
    /\ conn' = [conn EXCEPT ![h] = None]
    /\ pc' = [pc EXCEPT ![h] = "closed"]
    /\ UNCHANGED <<dbEpoch, dbSeq, log, nextSid, owner, mode, epoch, seq, held,
                   batch, gfrom, gto, outlived, rerun, outcome, losses>>

\* Every Host stopped and no session holds an unrun message: an end, not a deadlock.
Finished ==
    /\ \A h \in Hosts : pc[h] \in {"closed", "fenced", "refused", "down"}
    /\ \A s \in Sids : ~sess[s].alive \/ sess[s].msg = NoMsg
    /\ UNCHANGED vars

Next ==
    \/ \E h \in Hosts :
          \/ HostOpens(h) \/ HostRefused(h) \/ HostSendsBatch(h)
          \/ HostWritesAccess(h) \/ HostResends(h) \/ HostWrote(h)
          \/ HostHolds(h) \/ HostCommitsGroup(h) \/ HostCommitsGroupWithWrites(h)
          \/ HostCommitted(h) \/ HostFenceFailed(h) \/ HostLosesConnection(h)
          \/ HostReclaimReads(h) \/ HostReclaimsLock(h) \/ HostLockTimesOut(h)
          \/ HostLosesReclaim(h) \/ HostCloses(h)
          \/ HostGuardRefused(h) \/ HostRolledBack(h)
    \/ \E s \in Sids : ServerRuns(s) \/ ServerRefuses(s) \/ ServerEndsSession(s)
    \/ ServerForgetsLock
    \/ Finished

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules. Each is one sentence a reader can check against the contract.     *)

InLog(h, b) == \E i \in 1..Len(log) : log[i][1] = h /\ log[i][2] = b

TypeOK ==
    /\ \A h \in Hosts : \A b \in 1..MaxWork : outcome[h][b] \in Outcomes
    /\ lock \in Sids \cup {None}
    /\ \A h \in Hosts : (gfrom[h] = None) <=> (gto[h] = None)
    /\ \A h \in Hosts : gfrom[h] # None => gfrom[h] <= gto[h]

\* An Access is saved at most once, however often its transaction runs.
SavedOnce ==
    \A h \in Hosts : \A b \in 1..Work[h] :
        Cardinality({i \in 1..Len(log) : log[i][1] = h /\ log[i][2] = b}) <= 1

\* A Host that tells its caller "saved" is right.
SavedMeansSaved ==
    \A h \in Hosts : \A b \in 1..Work[h] : outcome[h][b] = "saved" => InLog(h, b)

\* A Host that tells its caller "nothing was saved" stays right.
NotSavedMeansNotSaved ==
    \A h \in Hosts : \A b \in 1..Work[h] : outcome[h][b] = "notSaved" => ~InLog(h, b)

\* A transaction's Accesses run again only while nothing of them is saved.
RerunOnlyUnsaved ==
    \A h \in Hosts :
        (rerun[h] /\ pc[h] = "ready" /\ gfrom[h] # None)
            => \A b \in gfrom[h]..gto[h] : ~InLog(h, b)

\* A Host's saved Accesses are a prefix of its work, apart from Accesses a
\* guard refused: a group never lands later Accesses while losing earlier ones
\* whose callers it already answered.
NoGapInSavedWork ==
    \A h \in Hosts : \A b \in 1..Work[h] :
        InLog(h, b) => \A c \in 1..b : InLog(h, c) \/ outcome[h][c] = "refused"

\* An Access its guard refused, answered as refused, is never saved later.
RefusedMeansNotSaved ==
    \A h \in Hosts : \A b \in 1..Work[h] : outcome[h][b] = "refused" => ~InLog(h, b)

\* Only the Host that opened the Store last writes it: once another Host
\* opens, nothing the earlier one sent can commit.
OnlyLatestOwnerWrites ==
    \A i \in 1..Len(log) : log[i][3] = log[i][4] /\ owner[log[i][4]] = log[i][1]
=============================================================================
