------------------------------- MODULE MysqlLanes ------------------------------
(***************************************************************************)
(* Several Store lanes on one MySQL Store: what keeps their commits safe   *)
(* when lanes or Hosts lose connections.                                   *)
(*                                                                         *)
(* A lane is one MySQL connection that owns a disjoint slice of Sessions.  *)
(* A unit leaves as two messages on the lane's session. The first holds    *)
(* its writes, which run in an open transaction and save nothing. The      *)
(* second is the lane's fence and COMMIT, which alone makes the unit       *)
(* durable (src/store/engine/Mysql.zig writeSave):                         *)
(*   UPDATE store_lane SET commit_seq=IF(commit_seq=<seen> AND             *)
(*     (SELECT epoch FROM store WHERE slot=1 FOR SHARE)=<seen>,            *)
(*     commit_seq+1,NULL), <id mark>=GREATEST(<id mark>,<value>) ...       *)
(*   WHERE lane=<lane>                                                     *)
(* A connection lost between the two saves nothing: the server rolls back  *)
(* the open transaction when its session ends. The epoch stays one fact    *)
(* per Store; each lane counts its own commits and keeps its own marks,    *)
(* and reload takes the highest mark of any lane (`mark`). The shared      *)
(* lock makes the epoch check and COMMIT one step (ServerRuns). Each lane  *)
(* connection holds its own GET_LOCK, so a lane's reconnect proves its     *)
(* earlier session ended before it reads its count.                        *)
(*                                                                         *)
(* Ids come from one counter per Host, shared by its lanes, which only     *)
(* rises. Lanes are independent: a lane whose COMMIT did not land rewinds  *)
(* alone (LaneRewinds) and writes its unit again with a fresh id. The Host *)
(* does not quiesce its other lanes.                                       *)
(*                                                                         *)
(* MysqlOwnership.tla covers one lane in detail (groups, row guards,       *)
(* rerun). This model leaves those out and adds the lane dimension.        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Lanes,        \* lane numbers; lane 1 opens the Store and raises the epoch
    WorkA,        \* units Host "A" writes on each lane
    WorkB,        \* units Host "B" writes on each lane: a restart's new Host
    MaxSessions,  \* bound on server sessions ever opened
    MaxLosses,    \* bound on lost connections and Host crashes
    \* Switches that break one guard each, so the checks can be seen failing.
    BreakLaneEpoch,  \* the lane fence compares the lane's commit_seq only
    BreakLaneLock,   \* a lane's reconnect reads its count without waiting for its GET_LOCK
    BreakMonotone    \* a rewind may lower the shared id counter

None == 0
Hosts == {"A", "B"}
Actors == Hosts \X Lanes
FirstLane == CHOOSE l \in Lanes : \A m \in Lanes : l <= m
Work(a) == IF a[1] = "A" THEN WorkA ELSE WorkB
MaxWork == IF WorkA >= WorkB THEN WorkA ELSE WorkB
Max(x, y) == IF x >= y THEN x ELSE y

VARIABLES
    dbEpoch,   \* store.epoch
    laneSeq,   \* store_lane.commit_seq, per lane
    mark,      \* store.<id>_mark, raised with GREATEST
    log,       \* committed units: [h, l, b, id, fe (fence epoch), ce (epoch at commit)]
    lock,      \* per lane: the session holding that lane's GET_LOCK, or None
    sess,      \* [1..MaxSessions -> [alive, msg, reply, open]]; open = the id of the writes, or None
    nextSid,
    host,      \* Host phase: down, up, fenced, crashed, refused, closed
    epoch,     \* the epoch the Host opened
    nextId,    \* the Host's id counter, shared by its lanes
    pc,        \* lane phase
    mode,      \* why a lane reconnects: "settle" (lost with a unit in flight) or "idle"
    conn,      \* the session this lane's connection reaches, or None
    held,      \* the session this lane took its GET_LOCK on
    seq,       \* the lane's last seen commit_seq
    unit,      \* the unit in flight or waiting to be redone, or None
    redo,      \* that unit is being written again after a rewind
    batch,     \* the next unit this lane writes
    outcome,   \* [actor -> [unit -> what the lane told its caller]]
    losses

vars == <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, host, epoch, nextId,
          pc, mode, conn, held, seq, unit, redo, batch, outcome, losses>>

Sids == 1..MaxSessions
NoMsg == [k |-> "none", h |-> "none", l |-> 0, b |-> 0, id |-> 0, e |-> 0, c |-> 0]
Ceiling == IF log = <<>> THEN 0
           ELSE CHOOSE n \in {log[i].id : i \in 1..Len(log)} : \A j \in 1..Len(log) : log[j].id <= n
LanesOf(h) == {<<h, l>> : l \in Lanes}

Init ==
    /\ dbEpoch = 0 /\ laneSeq = [l \in Lanes |-> 0] /\ mark = 0 /\ log = <<>>
    /\ lock = [l \in Lanes |-> None]
    /\ sess = [s \in Sids |-> [alive |-> FALSE, msg |-> NoMsg, reply |-> "none", open |-> None]]
    /\ nextSid = 1
    /\ host = [h \in Hosts |-> "down"]
    /\ epoch = [h \in Hosts |-> 0]
    /\ nextId = [h \in Hosts |-> 1]
    /\ pc = [a \in Actors |-> "down"]
    /\ mode = [a \in Actors |-> "none"]
    /\ conn = [a \in Actors |-> None]
    /\ held = [a \in Actors |-> None]
    /\ seq = [a \in Actors |-> 0]
    /\ unit = [a \in Actors |-> None]
    /\ redo = [a \in Actors |-> FALSE]
    /\ batch = [a \in Actors |-> 1]
    /\ outcome = [a \in Actors |-> [b \in 1..MaxWork |-> "none"]]
    /\ losses = 0

Attached(s) == \E a \in Actors : conn[a] = s
NewSession == [sess EXCEPT ![nextSid] = [alive |-> TRUE, msg |-> NoMsg, reply |-> "none", open |-> None]]

\* The Store fences: the Host stops every lane and drops their connections.
FenceHost(h) ==
    /\ host' = [host EXCEPT ![h] = "fenced"]
    /\ pc' = [a \in Actors |-> IF a[1] = h THEN "stopped" ELSE pc[a]]
    /\ conn' = [a \in Actors |-> IF a[1] = h THEN None ELSE conn[a]]

(* Lane 1 opens the Store: GET_LOCK(lane 1), raise the epoch, read its     *)
(* count, and load the id counter. The other lanes open on demand.        *)
HostOpens(h) ==
    /\ host[h] = "down" /\ lock[FirstLane] = None /\ nextSid \in Sids
    /\ LET a == <<h, FirstLane>> IN
       /\ sess' = NewSession
       /\ nextSid' = nextSid + 1
       /\ lock' = [lock EXCEPT ![FirstLane] = nextSid]
       /\ dbEpoch' = dbEpoch + 1
       /\ epoch' = [epoch EXCEPT ![h] = dbEpoch + 1]
       /\ nextId' = [nextId EXCEPT ![h] = Max(mark, Ceiling) + 1]
       /\ host' = [host EXCEPT ![h] = "up"]
       /\ conn' = [conn EXCEPT ![a] = nextSid]
       /\ held' = [held EXCEPT ![a] = nextSid]
       /\ seq' = [seq EXCEPT ![a] = laneSeq[FirstLane]]
       /\ pc' = [b \in Actors |-> IF b = a THEN "ready"
                                  ELSE IF b[1] = h THEN "opening" ELSE pc[b]]
    /\ UNCHANGED <<laneSeq, mark, log, mode, unit, redo, batch, outcome, losses>>

HostRefused(h) ==
    /\ host[h] = "down" /\ lock[FirstLane] # None
    /\ host' = [host EXCEPT ![h] = "refused"]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, epoch, nextId,
                   pc, mode, conn, held, seq, unit, redo, batch, outcome, losses>>

(* Another lane opens: GET_LOCK(its lane), then the epoch and its count.   *)
(* It waits while an earlier session still holds its lock.                 *)
LaneOpens(a) ==
    /\ pc[a] = "opening" /\ host[a[1]] = "up" /\ nextSid \in Sids
    /\ lock[a[2]] = None
    /\ sess' = NewSession
    /\ nextSid' = nextSid + 1
    /\ IF dbEpoch # epoch[a[1]]
       THEN /\ FenceHost(a[1])
            /\ UNCHANGED <<lock, held, seq>>
       ELSE /\ lock' = [lock EXCEPT ![a[2]] = nextSid]
            /\ conn' = [conn EXCEPT ![a] = nextSid]
            /\ held' = [held EXCEPT ![a] = nextSid]
            /\ seq' = [seq EXCEPT ![a] = laneSeq[a[2]]]
            /\ pc' = [pc EXCEPT ![a] = "ready"]
            /\ UNCHANGED host
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, epoch, nextId, mode, unit, redo,
                   batch, outcome, losses>>

\* The unit's first message: writes with a fresh id, run in an open transaction.
SendWrites(a, b) ==
    /\ sess' = [sess EXCEPT ![conn[a]].msg =
                  [k |-> "writes", h |-> a[1], l |-> a[2], b |-> b, id |-> nextId[a[1]],
                   e |-> 0, c |-> 0]]
    /\ nextId' = [nextId EXCEPT ![a[1]] = nextId[a[1]] + 1]
    /\ pc' = [pc EXCEPT ![a] = "writing"]

(* A lane starts its next unit.                                            *)
LaneSends(a) ==
    /\ pc[a] = "ready" /\ unit[a] = None /\ batch[a] <= Work(a) /\ conn[a] # None
    /\ host[a[1]] = "up"
    /\ SendWrites(a, batch[a])
    /\ unit' = [unit EXCEPT ![a] = batch[a]]
    /\ batch' = [batch EXCEPT ![a] = batch[a] + 1]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, mode,
                   conn, held, seq, redo, outcome, losses>>

(* After a rewind the lane writes its unit again from the Store.           *)
LaneResends(a) ==
    /\ pc[a] = "ready" /\ unit[a] # None /\ redo[a] /\ conn[a] # None
    /\ host[a[1]] = "up"
    /\ SendWrites(a, unit[a])
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, mode,
                   conn, held, seq, unit, redo, batch, outcome, losses>>

(* The server runs a writes message in an open transaction: nothing durable.*)
ServerWrites(s) ==
    /\ sess[s].alive /\ sess[s].msg.k = "writes"
    /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok", ![s].open = sess[s].msg.id]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, nextId, pc,
                   mode, conn, held, seq, unit, redo, batch, outcome, losses>>

(* The lane got its writes back: its fence and COMMIT go out as the second *)
(* message, on the same session.                                           *)
LaneWritten(a) ==
    /\ pc[a] = "writing" /\ conn[a] # None /\ sess[conn[a]].reply = "ok"
    /\ sess' = [sess EXCEPT ![conn[a]].reply = "none",
                            ![conn[a]].msg = [k |-> "commit", h |-> a[1], l |-> a[2],
                                              b |-> unit[a], id |-> 0,
                                              e |-> epoch[a[1]], c |-> seq[a]]]
    /\ pc' = [pc EXCEPT ![a] = "committing"]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, nextId, mode,
                   conn, held, seq, unit, redo, batch, outcome, losses>>

(* The server runs a message it holds, whether or not anyone still reads   *)
(* the answer. A COMMIT takes the id of its session's writes. A failed     *)
(* fence stops it before COMMIT, and the open transaction is rolled back.  *)
ServerRuns(s) ==
    LET m == sess[s].msg
        holds == /\ BreakLaneEpoch \/ m.e = dbEpoch
                 /\ m.c = laneSeq[m.l]
    IN /\ sess[s].alive /\ m.k = "commit" /\ sess[s].open # None
       /\ IF holds
          THEN /\ laneSeq' = [laneSeq EXCEPT ![m.l] = laneSeq[m.l] + 1]
               /\ mark' = Max(mark, sess[s].open)
               /\ log' = Append(log, [h |-> m.h, l |-> m.l, b |-> m.b, id |-> sess[s].open,
                                      fe |-> m.e, ce |-> dbEpoch])
               /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok", ![s].open = None]
          ELSE /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "fenced", ![s].open = None]
               /\ UNCHANGED <<laneSeq, mark, log>>
       /\ UNCHANGED <<dbEpoch, lock, nextSid, host, epoch, nextId, pc, mode, conn,
                      held, seq, unit, redo, batch, outcome, losses>>

LaneCommitted(a) ==
    /\ pc[a] = "committing" /\ conn[a] # None /\ sess[conn[a]].reply = "ok"
    /\ sess' = [sess EXCEPT ![conn[a]].reply = "none"]
    /\ seq' = [seq EXCEPT ![a] = seq[a] + 1]
    /\ outcome' = [outcome EXCEPT ![a][unit[a]] = "saved"]
    /\ unit' = [unit EXCEPT ![a] = None]
    /\ redo' = [redo EXCEPT ![a] = FALSE]
    /\ pc' = [pc EXCEPT ![a] = "ready"]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, nextId,
                   mode, conn, held, batch, losses>>

LaneFenceFailed(a) ==
    /\ pc[a] = "committing" /\ conn[a] # None /\ sess[conn[a]].reply = "fenced"
    /\ sess' = [sess EXCEPT ![conn[a]].reply = "none"]
    /\ FenceHost(a[1])
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, epoch, nextId, mode,
                   held, seq, unit, redo, batch, outcome, losses>>

(* A lane's connection drops; its session lives on until the server ends   *)
(* it, and may still run the message it holds. A unit that is not yet      *)
(* committed is settled too, since its COMMIT may still land.              *)
LaneLoses(a) ==
    /\ losses < MaxLosses /\ conn[a] # None /\ pc[a] \in {"ready", "writing", "committing"}
    /\ mode' = [mode EXCEPT ![a] = IF pc[a] = "ready" THEN "idle" ELSE "settle"]
    /\ pc' = [pc EXCEPT ![a] = "reconnect"]
    /\ conn' = [conn EXCEPT ![a] = None]
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, host, epoch,
                   nextId, held, seq, unit, redo, batch, outcome>>

(* The Host process dies; every lane's session lives on for a while.       *)
HostCrashes(h) ==
    /\ losses < MaxLosses /\ host[h] = "up"
    /\ host' = [host EXCEPT ![h] = "crashed"]
    /\ pc' = [a \in Actors |-> IF a[1] = h THEN "stopped" ELSE pc[a]]
    /\ conn' = [a \in Actors |-> IF a[1] = h THEN None ELSE conn[a]]
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, epoch, nextId,
                   mode, held, seq, unit, redo, batch, outcome>>

(* Reconnect, first message: the lane's IS_USED_LOCK and the epoch.        *)
LaneReclaimReads(a) ==
    /\ pc[a] = "reconnect" /\ host[a[1]] = "up" /\ nextSid \in Sids
    /\ sess' = NewSession
    /\ nextSid' = nextSid + 1
    /\ IF dbEpoch # epoch[a[1]] \/ (lock[a[2]] # None /\ lock[a[2]] # held[a])
       THEN FenceHost(a[1])
       ELSE /\ conn' = [conn EXCEPT ![a] = nextSid]
            /\ pc' = [pc EXCEPT ![a] = "lockWait"]
            /\ UNCHANGED host
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, epoch, nextId, mode, held, seq,
                   unit, redo, batch, outcome, losses>>

(* Reconnect, second message: KILL the old session, wait for the lane's    *)
(* GET_LOCK, then read the epoch and the lane's count. A lost COMMIT that  *)
(* landed is saved; one that did not leaves this lane alone to rewind.     *)
LaneReclaimsLock(a) ==
    /\ pc[a] = "lockWait" /\ host[a[1]] = "up"
    /\ BreakLaneLock \/ lock[a[2]] = None
    /\ lock' = IF BreakLaneLock THEN lock ELSE [lock EXCEPT ![a[2]] = conn[a]]
    /\ held' = [held EXCEPT ![a] = conn[a]]
    /\ LET readSeq == laneSeq[a[2]] IN
       IF dbEpoch # epoch[a[1]]
       THEN /\ FenceHost(a[1])
            /\ UNCHANGED <<seq, unit, outcome, redo>>
       ELSE IF mode[a] = "settle" /\ readSeq = seq[a] + 1
       THEN /\ seq' = [seq EXCEPT ![a] = seq[a] + 1]
            /\ outcome' = [outcome EXCEPT ![a][unit[a]] = "saved"]
            /\ unit' = [unit EXCEPT ![a] = None]
            /\ redo' = [redo EXCEPT ![a] = FALSE]
            /\ pc' = [pc EXCEPT ![a] = "ready"]
            /\ UNCHANGED <<host, conn>>
       ELSE IF mode[a] = "settle" /\ readSeq = seq[a]
       THEN /\ pc' = [pc EXCEPT ![a] = "redoWait"]
            /\ UNCHANGED <<host, seq, unit, outcome, conn, redo>>
       ELSE IF mode[a] = "idle" /\ readSeq = seq[a]
       THEN /\ pc' = [pc EXCEPT ![a] = "ready"]
            /\ UNCHANGED <<host, seq, unit, outcome, conn, redo>>
       ELSE /\ FenceHost(a[1])
            /\ UNCHANGED <<seq, unit, outcome, redo>>
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, sess, nextSid, epoch, nextId, mode,
                   batch, losses>>

(* GET_LOCK(lane, 10) times out: StoreLocked, the Store fences.           *)
LaneLockTimesOut(a) ==
    /\ pc[a] = "lockWait" /\ host[a[1]] = "up" /\ lock[a[2]] # None
    /\ FenceHost(a[1])
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, epoch, nextId, mode,
                   held, seq, unit, redo, batch, outcome, losses>>

(* The lane whose COMMIT did not land writes its unit again, alone. Its id *)
(* comes from the Store's ceiling. The counter only rises, so ids in       *)
(* flight on other lanes stay unique (BreakMonotone lowers it).            *)
LaneRewinds(a) ==
    /\ pc[a] = "redoWait" /\ host[a[1]] = "up"
    /\ nextId' = [nextId EXCEPT ![a[1]] =
                    IF BreakMonotone THEN Max(mark, Ceiling) + 1
                    ELSE Max(nextId[a[1]], Max(mark, Ceiling) + 1)]
    /\ redo' = [redo EXCEPT ![a] = TRUE]
    /\ pc' = [pc EXCEPT ![a] = "ready"]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, host, epoch, mode,
                   conn, held, seq, unit, batch, outcome, losses>>

(* The server ends a session no lane reads (KILL, wait_timeout): an unrun  *)
(* message is dropped, an open transaction rolls back, and the lane locks  *)
(* it held are freed.                                                      *)
ServerEndsSession(s) ==
    /\ sess[s].alive /\ ~Attached(s)
    /\ sess' = [sess EXCEPT ![s] = [alive |-> FALSE, msg |-> NoMsg, reply |-> "none", open |-> None]]
    /\ lock' = [l \in Lanes |-> IF lock[l] = s THEN None ELSE lock[l]]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, nextSid, host, epoch, nextId, pc, mode,
                   conn, held, seq, unit, redo, batch, outcome, losses>>

(* Every lane saved its work: RELEASE_ALL_LOCKS and close.                 *)
HostCloses(h) ==
    /\ host[h] = "up"
    /\ \A a \in LanesOf(h) : pc[a] = "ready" /\ unit[a] = None /\ batch[a] > Work(a)
    /\ lock' = [l \in Lanes |-> IF \E a \in LanesOf(h) : lock[l] = conn[a] THEN None ELSE lock[l]]
    /\ sess' = [s \in Sids |-> IF \E a \in LanesOf(h) : conn[a] = s
                               THEN [sess[s] EXCEPT !.alive = FALSE, !.open = None] ELSE sess[s]]
    /\ conn' = [a \in Actors |-> IF a[1] = h THEN None ELSE conn[a]]
    /\ pc' = [a \in Actors |-> IF a[1] = h THEN "closed" ELSE pc[a]]
    /\ host' = [host EXCEPT ![h] = "closed"]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, nextSid, epoch, nextId, mode, held,
                   seq, unit, redo, batch, outcome, losses>>

Finished ==
    /\ \A h \in Hosts : host[h] \in {"closed", "fenced", "crashed", "refused", "down"}
    /\ \A s \in Sids : ~sess[s].alive \/ sess[s].msg = NoMsg
    /\ UNCHANGED vars

Next ==
    \/ \E h \in Hosts : HostOpens(h) \/ HostRefused(h) \/ HostCrashes(h) \/ HostCloses(h)
    \/ \E a \in Actors : LaneOpens(a) \/ LaneSends(a) \/ LaneResends(a) \/ LaneWritten(a)
                         \/ LaneCommitted(a) \/ LaneFenceFailed(a) \/ LaneLoses(a)
                         \/ LaneRewinds(a) \/ LaneReclaimReads(a)
                         \/ LaneReclaimsLock(a) \/ LaneLockTimesOut(a)
    \/ \E s \in Sids : ServerWrites(s) \/ ServerRuns(s) \/ ServerEndsSession(s)
    \/ Finished

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules.                                                                   *)

InLog(a, b) == \E i \in 1..Len(log) : log[i].h = a[1] /\ log[i].l = a[2] /\ log[i].b = b

TypeOK ==
    /\ \A a \in Actors : \A b \in 1..MaxWork : outcome[a][b] \in {"none", "saved"}
    /\ \A l \in Lanes : lock[l] \in Sids \cup {None}
    /\ \A a \in Actors : redo[a] => unit[a] # None

\* A unit is saved at most once, however often it is sent.
SavedOnce ==
    \A a \in Actors : \A b \in 1..Work(a) :
        Cardinality({i \in 1..Len(log) : log[i].h = a[1] /\ log[i].l = a[2] /\ log[i].b = b}) <= 1

\* A lane that tells its caller "saved" is right.
SavedMeansSaved ==
    \A a \in Actors : \A b \in 1..Work(a) : outcome[a][b] = "saved" => InLog(a, b)

\* Nothing commits under an epoch another Host has since replaced.
OnlyLatestOwnerWrites == \A i \in 1..Len(log) : log[i].fe = log[i].ce

\* Two saved rows never share an id.
NoIdTwice == \A i, j \in 1..Len(log) : i # j => log[i].id # log[j].id

\* A lane's saved units are a prefix of its work: its Sessions' order holds.
NoGapInSavedWork ==
    \A a \in Actors : \A b \in 1..Work(a) : InLog(a, b) => \A c \in 1..(b - 1) : InLog(a, c)

\* A lane writes a unit again only while it is not saved.
RedoOnlyUnsaved ==
    \A a \in Actors : (redo[a] /\ pc[a] = "ready") => ~InLog(a, unit[a])

=============================================================================
