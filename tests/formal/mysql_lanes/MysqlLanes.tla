------------------------------- MODULE MysqlLanes ------------------------------
(***************************************************************************)
(* Several Store lanes on one MySQL Store: what keeps their commits safe   *)
(* when lanes or Hosts lose connections.                                   *)
(*                                                                         *)
(* A lane is one MySQL connection that owns a disjoint slice of Sessions.  *)
(* Its unit (one transaction) leaves as one message: writes, the lane's    *)
(* fence and COMMIT. The fence (src/store/engine/Mysql.zig writeSave) is   *)
(*   UPDATE store_lane SET commit_seq=IF(commit_seq=<seen> AND             *)
(*     (SELECT epoch FROM store WHERE slot=1 FOR SHARE)=<seen>,            *)
(*     commit_seq+1,NULL), <id mark>=GREATEST(<id mark>,<value>) ...       *)
(*     WHERE lane=<lane>                                                   *)
(* so the epoch stays one fact per Store, while each lane counts its own   *)
(* commits and keeps its own marks; reload takes the highest mark of any   *)
(* lane, which `mark` models. The shared lock makes the epoch check and    *)
(* COMMIT one step against a Host's epoch raise (ServerRuns). Each lane    *)
(* connection holds its own GET_LOCK, so a lane's                          *)
(* reconnect proves its earlier session ended before it reads its count.   *)
(* Ids come from one Host counter shared by every lane. A lane whose       *)
(* COMMIT did not land is redone from the Store after a rewind, which      *)
(* reloads the counter from max(mark, ceiling)+1; the Host first stops     *)
(* starting units and waits until no lane has a unit in flight.            *)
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
    BreakQuiesce     \* a rewind runs while other lanes still have units in flight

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
    sess,      \* [1..MaxSessions -> session]
    nextSid,
    host,      \* Host phase: down, up, quiesce, fenced, crashed, refused, closed
    epoch,     \* the epoch the Host opened
    nextId,    \* the Host's id counter, shared by its lanes
    pc,        \* lane phase
    mode,      \* why a lane reconnects: "settle" (lost while committing) or "idle"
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
    /\ sess = [s \in Sids |-> [alive |-> FALSE, msg |-> NoMsg, reply |-> "none"]]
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
NewSession == [sess EXCEPT ![nextSid] = [alive |-> TRUE, msg |-> NoMsg, reply |-> "none"]]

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
    /\ pc[a] = "opening" /\ host[a[1]] \in {"up", "quiesce"} /\ nextSid \in Sids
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

\* The unit's one message: writes with a fresh id, the lane fence and COMMIT.
Send(a, b) ==
    /\ sess' = [sess EXCEPT ![conn[a]].msg =
                  [k |-> "whole", h |-> a[1], l |-> a[2], b |-> b, id |-> nextId[a[1]],
                   e |-> epoch[a[1]], c |-> seq[a]]]
    /\ nextId' = [nextId EXCEPT ![a[1]] = nextId[a[1]] + 1]
    /\ pc' = [pc EXCEPT ![a] = "committing"]

(* A lane starts its next unit; a quiescing Host starts none.              *)
LaneSends(a) ==
    /\ pc[a] = "ready" /\ unit[a] = None /\ batch[a] <= Work(a) /\ conn[a] # None
    /\ host[a[1]] = "up" \/ (BreakQuiesce /\ host[a[1]] = "quiesce")
    /\ Send(a, batch[a])
    /\ unit' = [unit EXCEPT ![a] = batch[a]]
    /\ batch' = [batch EXCEPT ![a] = batch[a] + 1]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, mode,
                   conn, held, seq, redo, outcome, losses>>

(* After a rewind the lane writes its unit again from the Store.           *)
LaneResends(a) ==
    /\ pc[a] = "ready" /\ unit[a] # None /\ redo[a] /\ conn[a] # None
    /\ host[a[1]] = "up"
    /\ Send(a, unit[a])
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, nextSid, host, epoch, mode,
                   conn, held, seq, unit, redo, batch, outcome, losses>>

(* The server runs a message it holds, whether or not anyone still reads   *)
(* the answer. A failed fence stops it before COMMIT.                      *)
ServerRuns(s) ==
    LET m == sess[s].msg
        holds == /\ BreakLaneEpoch \/ m.e = dbEpoch
                 /\ m.c = laneSeq[m.l]
    IN /\ sess[s].alive /\ m.k = "whole"
       /\ IF holds
          THEN /\ laneSeq' = [laneSeq EXCEPT ![m.l] = laneSeq[m.l] + 1]
               /\ mark' = Max(mark, m.id)
               /\ log' = Append(log, [h |-> m.h, l |-> m.l, b |-> m.b, id |-> m.id,
                                      fe |-> m.e, ce |-> dbEpoch])
               /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "ok"]
          ELSE /\ sess' = [sess EXCEPT ![s].msg = NoMsg, ![s].reply = "fenced"]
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
(* it, and may still run the message it holds.                             *)
LaneLoses(a) ==
    /\ losses < MaxLosses /\ conn[a] # None /\ pc[a] \in {"ready", "committing"}
    /\ mode' = [mode EXCEPT ![a] = IF pc[a] = "committing" THEN "settle" ELSE "idle"]
    /\ pc' = [pc EXCEPT ![a] = "reconnect"]
    /\ conn' = [conn EXCEPT ![a] = None]
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, host, epoch,
                   nextId, held, seq, unit, redo, batch, outcome>>

(* The Host process dies; every lane's session lives on for a while.       *)
HostCrashes(h) ==
    /\ losses < MaxLosses /\ host[h] \in {"up", "quiesce"}
    /\ host' = [host EXCEPT ![h] = "crashed"]
    /\ pc' = [a \in Actors |-> IF a[1] = h THEN "stopped" ELSE pc[a]]
    /\ conn' = [a \in Actors |-> IF a[1] = h THEN None ELSE conn[a]]
    /\ losses' = losses + 1
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, epoch, nextId,
                   mode, held, seq, unit, redo, batch, outcome>>

(* Reconnect, first message: the lane's IS_USED_LOCK and the epoch.        *)
LaneReclaimReads(a) ==
    /\ pc[a] = "reconnect" /\ host[a[1]] \in {"up", "quiesce"} /\ nextSid \in Sids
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
(* landed is saved; one that did not waits for a rewind.                  *)
LaneReclaimsLock(a) ==
    /\ pc[a] = "lockWait" /\ host[a[1]] \in {"up", "quiesce"}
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
            /\ host' = [host EXCEPT ![a[1]] = "quiesce"]
            /\ UNCHANGED <<seq, unit, outcome, conn, redo>>
       ELSE IF mode[a] = "idle" /\ readSeq = seq[a]
       THEN /\ pc' = [pc EXCEPT ![a] = "ready"]
            /\ UNCHANGED <<host, seq, unit, outcome, conn, redo>>
       ELSE /\ FenceHost(a[1])
            /\ UNCHANGED <<seq, unit, outcome, redo>>
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, sess, nextSid, epoch, nextId, mode,
                   batch, losses>>

(* GET_LOCK(lane, 10) times out: StoreLocked, the Store fences.           *)
LaneLockTimesOut(a) ==
    /\ pc[a] = "lockWait" /\ host[a[1]] \in {"up", "quiesce"} /\ lock[a[2]] # None
    /\ FenceHost(a[1])
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, epoch, nextId, mode,
                   held, seq, unit, redo, batch, outcome, losses>>

(* No lane has a unit whose fate is open: none committing, none waiting to *)
(* settle a lost COMMIT.                                                    *)
Quiet(h) ==
    \A a \in LanesOf(h) :
        \/ pc[a] \in {"redoWait", "opening", "down"}
        \/ pc[a] = "ready" /\ (unit[a] = None \/ redo[a])
        \/ pc[a] \in {"reconnect", "lockWait"} /\ mode[a] = "idle"

(* `rewindLost`: once every lane is quiet, reload the id counter from the  *)
(* Store and redo every lane whose COMMIT did not land.                    *)
HostRewinds(h) ==
    /\ host[h] = "quiesce" /\ (BreakQuiesce \/ Quiet(h))
    /\ \E a \in LanesOf(h) : pc[a] = "redoWait"
    /\ nextId' = [nextId EXCEPT ![h] = Max(mark, Ceiling) + 1]
    /\ redo' = [a \in Actors |-> IF a[1] = h /\ pc[a] = "redoWait" THEN TRUE ELSE redo[a]]
    /\ pc' = [a \in Actors |-> IF a[1] = h /\ pc[a] = "redoWait" THEN "ready" ELSE pc[a]]
    /\ host' = [host EXCEPT ![h] = IF \E a \in LanesOf(h) : pc[a] = "reconnect" /\ mode[a] = "settle"
                                   THEN "quiesce" ELSE "up"]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, lock, sess, nextSid, epoch, mode,
                   conn, held, seq, unit, batch, outcome, losses>>

(* The server ends a session no lane reads (KILL, wait_timeout): an unrun  *)
(* message is dropped and the lane locks it held free.                    *)
ServerEndsSession(s) ==
    /\ sess[s].alive /\ ~Attached(s)
    /\ sess' = [sess EXCEPT ![s] = [alive |-> FALSE, msg |-> NoMsg, reply |-> "none"]]
    /\ lock' = [l \in Lanes |-> IF lock[l] = s THEN None ELSE lock[l]]
    /\ UNCHANGED <<dbEpoch, laneSeq, mark, log, nextSid, host, epoch, nextId, pc, mode,
                   conn, held, seq, unit, redo, batch, outcome, losses>>

(* Every lane saved its work: RELEASE_ALL_LOCKS and close.                 *)
HostCloses(h) ==
    /\ host[h] = "up"
    /\ \A a \in LanesOf(h) : pc[a] = "ready" /\ unit[a] = None /\ batch[a] > Work(a)
    /\ lock' = [l \in Lanes |-> IF \E a \in LanesOf(h) : lock[l] = conn[a] THEN None ELSE lock[l]]
    /\ sess' = [s \in Sids |-> IF \E a \in LanesOf(h) : conn[a] = s
                               THEN [sess[s] EXCEPT !.alive = FALSE] ELSE sess[s]]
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
    \/ \E h \in Hosts : HostOpens(h) \/ HostRefused(h) \/ HostCrashes(h)
                        \/ HostRewinds(h) \/ HostCloses(h)
    \/ \E a \in Actors : LaneOpens(a) \/ LaneSends(a) \/ LaneResends(a) \/ LaneCommitted(a)
                         \/ LaneFenceFailed(a) \/ LaneLoses(a) \/ LaneReclaimReads(a)
                         \/ LaneReclaimsLock(a) \/ LaneLockTimesOut(a)
    \/ \E s \in Sids : ServerRuns(s) \/ ServerEndsSession(s)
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
