------------------------------ MODULE HostLink ------------------------------
(***************************************************************************)
(* A client watching one Host target through src/host_link.zig: every     *)
(* change the Host makes is eventually read, whatever happens to the line, *)
(* the Host, its Store or an upgrade in between.                           *)
(*                                                                         *)
(* One target is modelled (the list, a chat or a command behave alike).    *)
(* Each client action is one call of host_link.update and ends in Settle,  *)
(* as update ends in settle. A superseded ticket's answers are dropped by   *)
(* the ledger, so the model drops them at supersede time. Timers are fair   *)
(* Tick steps. Host restarts, line deaths, refusals, Store failures and    *)
(* upgrades are bounded; Host writes are not, so a chat streaming output   *)
(* forever is in scope. Any write may be marked; the mark is cleared only  *)
(* when a read served after it is applied (or the target is dropped), and  *)
(* a later write may be marked again, so every write is an obligation,     *)
(* not only the first.                                                     *)
(*                                                                         *)
(*   Action          host_link.zig                                         *)
(*   Interest        reconcile                                             *)
(*   DialAnswer      onDialed (open, capacity, other, instance_changed,    *)
(*                   unreachable_host)                                     *)
(*   ChangedFrame    onFrame .changed, owe                                 *)
(*   FailFrame       onFrame .failed                                       *)
(*   Closed          onClosed                                              *)
(*   Silence         onTick .open                                          *)
(*   ReadReply       readDone, readFailed                                  *)
(*   ProbeReply      onHostRead                                            *)
(*   Tick            onTick: a failed target's retry, .backoff, .polling,  *)
(*                   .store_failed                                         *)
(*   Holds, Release  onHolds, .upgrade.released                            *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    \* TRUE marks a write only after an earlier write was read, so the
    \* mutations must also fail once the client has caught up.
    MarkAfterCatchUp,
    MaxInst,     \* Host instances 1..MaxInst
    Drops,       \* lines that die or go silent
    Refusals,    \* dials refused for capacity or another reason
    StoreFails,
    Upgrades,
    \* Mutations, each removing one rule host_link has. All FALSE is the code.
    BreakForgetDuringRead,   \* a change during a read does not owe another
    BreakSupersedeOnChanged, \* a change during a read cancels and reissues it
    BreakStoreReprobe        \* store_failed probes once and never again

VARIABLES s

Phases == {"clean", "dirty", "reading", "reading_dirty", "failed"}
Links == {"idle", "dialing", "open", "probing", "backoff", "polling", "held", "storeFailed"}

TypeOK ==
    /\ s.link \in Links
    /\ s.phase \in Phases
    /\ s.rd \in {"none", "asked", "served", "failed"}
    /\ s.pr \in {"none", "asked", "answered"}
    /\ s.storeProbe \in {"out", "timer", "none"}
    /\ s.fail \in {"none", "store_failed", "host_stopping"}
    /\ s.known \in 0..MaxInst /\ s.rdInst \in 0..MaxInst /\ s.inst \in 1..MaxInst /\ s.prInst \in 0..MaxInst
    /\ s.mark \in BOOLEAN /\ s.rdMark \in BOOLEAN
    /\ s.wrote \in BOOLEAN /\ s.rdWrote \in BOOLEAN /\ s.caught \in BOOLEAN

Init ==
    s = [ \* client: host_link.State
          link |-> "idle", retry |-> FALSE, storeProbe |-> "none", known |-> 0,
          watched |-> FALSE, phase |-> "clean", sent |-> FALSE,
          \* in flight under current tickets
          dial |-> FALSE, rd |-> "none", rdInst |-> 0, rdMark |-> FALSE, rdWrote |-> FALSE,
          pr |-> "none", prSeen |-> "up", prInst |-> 0,
          \* the line: Host side, then frames not yet handled by the client
          ln |-> FALSE, hostWatches |-> FALSE, watchMsg |-> FALSE,
          chg |-> FALSE, fail |-> "none", closedEv |-> FALSE,
          \* the Host
          up |-> TRUE, inst |-> 1, storeOk |-> TRUE, custody |-> FALSE,
          \* ghosts: a marked write not yet read; any write yet; an earlier write was read
          mark |-> FALSE, wrote |-> FALSE, caught |-> FALSE,
          drops |-> Drops, refusals |-> Refusals, storeFails |-> StoreFails,
          upgrades |-> Upgrades ]

(* host_link's helpers, as functions of the state. *)

\* dropLine and startDial supersede .line: the line's frames, its dial answer
\* and its watch are gone, and the Host closes its end.
DropLine(x) ==
    [x EXCEPT !.dial = FALSE, !.ln = FALSE, !.hostWatches = FALSE, !.watchMsg = FALSE,
              !.chg = FALSE, !.fail = "none", !.closedEv = FALSE, !.sent = FALSE]
StartDial(x) == [DropLine(x) EXCEPT !.dial = TRUE, !.link = "dialing"]
Probe(x) == [x EXCEPT !.link = "probing"]

Owe(x) ==
    IF ~x.watched THEN x
    ELSE [x EXCEPT !.phase =
            IF x.phase \in {"clean", "dirty"} THEN "dirty"
            ELSE IF x.phase = "failed" THEN "failed"
            ELSE IF BreakForgetDuringRead THEN x.phase ELSE "reading_dirty"]

EnterPolling(x, retry) == Owe([x EXCEPT !.link = "polling", !.retry = retry])

\* changedInstance: every read is about the old instance; the watch is resent.
ChangedInstance(x, i) ==
    [x EXCEPT !.known = i, !.rd = "none", !.sent = FALSE,
              !.phase = IF x.watched THEN "dirty" ELSE x.phase]

\* wantsProbe: probing, polling without a known instance (reads wait for it), or
\* a Store failure whose next probe is due.
WantsProbe(x) ==
    /\ x.watched
    /\ \/ x.link = "probing"
       \/ x.link = "polling" /\ x.known = 0
       \/ x.link = "storeFailed" /\ x.storeProbe = "out"

\* settle: the one place that turns the state into effects.
Settle(x) ==
    LET a == IF ~x.watched
             THEN LET b == CASE x.link \in {"open", "dialing"} -> [DropLine(x) EXCEPT !.link = "idle"]
                             [] x.link \in {"probing", "backoff", "polling", "storeFailed"} -> [x EXCEPT !.link = "idle"]
                             [] OTHER -> x
                  IN b
             ELSE IF x.link = "idle" THEN StartDial(x) ELSE x
        \* settleProbe: a probe is out exactly while the link wants the Host observed
        p == IF WantsProbe(a) THEN (IF a.pr = "none" THEN [a EXCEPT !.pr = "asked"] ELSE a)
             ELSE [a EXCEPT !.pr = "none"]
        f == IF p.link \in {"open", "polling"} /\ p.watched /\ p.phase = "dirty" /\ p.known # 0
             THEN [p EXCEPT !.phase = "reading", !.rd = "asked", !.rdInst = p.known] ELSE p
    IN IF f.link = "open" /\ f.watched /\ ~f.sent
       THEN [f EXCEPT !.sent = TRUE, !.watchMsg = TRUE] ELSE f

Opened(x) ==
    Owe([x EXCEPT !.dial = FALSE, !.ln = TRUE, !.link = "open", !.known = x.inst,
                  !.fail = IF x.storeOk THEN "none" ELSE "store_failed"])

OnChanged(x) ==
    IF BreakSupersedeOnChanged /\ x.watched /\ x.phase \in {"reading", "reading_dirty"}
    THEN [x EXCEPT !.rd = "asked", !.rdInst = x.known, !.phase = "reading"]
    ELSE Owe(x)

ReadDone(x) ==
    [x EXCEPT !.rd = "none", !.mark = x.mark /\ ~x.rdMark, !.caught = x.caught \/ x.rdWrote,
              !.phase = CASE x.phase = "reading" -> "clean"
                          [] x.phase = "reading_dirty" -> "dirty"
                          [] OTHER -> x.phase]

ReadFailed(x) ==
    LET y == [x EXCEPT !.rd = "none", !.phase = "failed"]
    IN IF y.link = "polling" THEN Probe(y) ELSE y

OnHostRead(x) ==
    LET moved == x.prInst # 0 /\ x.known # 0 /\ x.prInst # x.known
        a == IF moved THEN ChangedInstance(x, x.prInst)
             ELSE IF x.prInst # 0 THEN [x EXCEPT !.known = x.prInst] ELSE x
        b == [a EXCEPT !.pr = "none"]
    IN CASE b.link = "probing" ->
              [b EXCEPT !.link = IF b.prSeen = "held" THEN "held" ELSE "backoff"]
         [] b.link = "polling" /\ (b.prSeen = "held" \/ b.prInst = 0) ->
              [b EXCEPT !.link = IF b.prSeen = "held" THEN "held" ELSE "backoff"]
         [] b.link = "storeFailed" ->
              IF moved THEN StartDial(b)
              ELSE [b EXCEPT !.storeProbe = IF BreakStoreReprobe THEN "none" ELSE "timer"]
         [] OTHER -> b

OnHolds(x) ==
    LET a == IF x.link \in {"open", "dialing"} THEN DropLine(x) ELSE x
    IN [a EXCEPT !.link = "held"]

(* Client steps: one host_link.update each. *)

Interest ==
    s' = Settle(IF s.watched
                THEN [s EXCEPT !.watched = FALSE, !.rd = "none", !.phase = "clean", !.mark = FALSE]
                ELSE [s EXCEPT !.watched = TRUE, !.phase = "dirty"])

Admissible == s.known = 0 \/ s.known = s.inst

DialAnswer ==
    /\ s.dial
    /\ \/ ~s.up /\ s' = Settle(Probe([s EXCEPT !.dial = FALSE]))
       \/ s.up /\ ~Admissible /\ s' = Settle(Probe(DropLine(s)))
       \/ s.up /\ Admissible /\ s.refusals > 0
          /\ \/ s' = Settle(EnterPolling([s EXCEPT !.dial = FALSE, !.refusals = @ - 1], TRUE))
             \/ s' = Settle([s EXCEPT !.dial = FALSE, !.refusals = @ - 1, !.link = "backoff"])
       \/ s.up /\ Admissible /\ s' = Settle(Opened(s))

ChangedFrame == s.chg /\ s' = Settle(OnChanged([s EXCEPT !.chg = FALSE]))

FailFrame ==
    /\ s.fail # "none"
    /\ s' = Settle(IF s.fail = "store_failed"
                   THEN [DropLine(s) EXCEPT !.link = "storeFailed", !.storeProbe = "out"]
                   ELSE Probe(DropLine(s)))

Closed == s.closedEv /\ s' = Settle(Probe(DropLine(s)))

Silence ==
    /\ s.link = "open" /\ s.drops > 0
    /\ s' = Settle(Probe(DropLine([s EXCEPT !.drops = @ - 1])))

ReadReply ==
    /\ s.rd \in {"served", "failed"}
    /\ s' = Settle(IF s.rd = "served" THEN ReadDone(s) ELSE ReadFailed(s))

ProbeReply == s.pr = "answered" /\ s' = Settle(OnHostRead(s))

Tick ==
    \/ s.link \in {"open", "polling"} /\ s.watched /\ s.phase = "failed"
       /\ s' = Settle([s EXCEPT !.phase = "dirty"])
    \/ s.link = "backoff" /\ s' = Settle(StartDial(s))
    \/ s.link = "polling" /\ s' = Settle(Owe(s))
    \/ s.link = "polling" /\ s.retry /\ s' = Settle(StartDial(s))
    \/ s.link = "storeFailed" /\ s.storeProbe = "timer"
       /\ s' = Settle([s EXCEPT !.storeProbe = "out"])

Holds ==
    /\ s.upgrades > 0 /\ s.up /\ ~s.custody /\ s.inst < MaxInst
    /\ s' = Settle(OnHolds([s EXCEPT !.upgrades = @ - 1, !.custody = TRUE, !.up = FALSE,
                                     !.ln = FALSE, !.hostWatches = FALSE]))

Release ==
    /\ s.custody
    /\ s' = Settle(LET a == [s EXCEPT !.custody = FALSE, !.up = TRUE, !.inst = @ + 1, !.storeOk = TRUE]
                   IN IF a.link = "held" THEN Probe(a) ELSE a)

(* Host steps. *)

Write ==
    /\ s.up /\ s.storeOk
    /\ \E marked \in IF s.watched /\ ~s.mark /\ (s.caught \/ ~MarkAfterCatchUp) THEN BOOLEAN ELSE {FALSE} :
       s' = [s EXCEPT !.mark = @ \/ marked, !.wrote = MarkAfterCatchUp,
                      !.chg = @ \/ (s.ln /\ s.hostWatches)]

\* line.zig: a watch frame marks every watched Session dirty.
AcceptWatch == s.watchMsg /\ s.ln /\ s' = [s EXCEPT !.watchMsg = FALSE, !.hostWatches = TRUE, !.chg = TRUE]

ServeRead ==
    /\ s.rd = "asked"
    /\ s' = [s EXCEPT !.rd = IF s.up /\ s.storeOk /\ s.inst = s.rdInst THEN "served" ELSE "failed",
                      !.rdMark = s.mark, !.rdWrote = s.wrote]

ProbeAnswer ==
    /\ s.pr = "asked"
    /\ s' = [s EXCEPT !.pr = "answered",
                      !.prSeen = IF s.custody THEN "held" ELSE IF s.up THEN "up" ELSE "stopped",
                      !.prInst = IF s.up THEN s.inst ELSE 0]

LineDies ==
    /\ s.ln /\ s.drops > 0
    /\ s' = [s EXCEPT !.ln = FALSE, !.hostWatches = FALSE, !.closedEv = TRUE, !.drops = @ - 1]

Stop ==
    /\ s.up /\ ~s.custody /\ s.inst < MaxInst
    /\ \E stopping \in BOOLEAN :
        s' = [s EXCEPT !.up = FALSE, !.ln = FALSE, !.hostWatches = FALSE,
                       !.closedEv = @ \/ s.ln,
                       !.fail = IF s.ln /\ stopping THEN "host_stopping" ELSE @]

\* A Host whose Store failed stays up and refuses work until it is restarted.
StoreFail ==
    /\ s.up /\ s.storeOk /\ s.storeFails > 0 /\ s.inst < MaxInst
    /\ s' = [s EXCEPT !.storeOk = FALSE, !.storeFails = @ - 1,
                      !.fail = IF s.ln THEN "store_failed" ELSE @]

StopFailed == ~s.storeOk /\ Stop

Start == ~s.up /\ ~s.custody /\ s' = [s EXCEPT !.up = TRUE, !.inst = @ + 1, !.storeOk = TRUE]

Next ==
    \/ Interest \/ DialAnswer \/ ChangedFrame \/ FailFrame \/ Closed \/ Silence
    \/ ReadReply \/ ProbeReply \/ Tick \/ Holds \/ Release
    \/ Write \/ AcceptWatch \/ ServeRead \/ ProbeAnswer \/ LineDies \/ Stop \/ StoreFail \/ Start

\* The client reacts to everything it is sent and every timer it set; the Host
\* answers what it is asked, a stopped Host is started, a Host with a failed
\* Store is restarted, and an upgrade finishes. Writes, deaths, refusals and
\* interest changes need no fairness.
Fairness ==
    /\ WF_s(DialAnswer) /\ WF_s(ChangedFrame) /\ WF_s(FailFrame) /\ WF_s(Closed)
    /\ WF_s(ReadReply) /\ WF_s(ProbeReply) /\ WF_s(Tick) /\ WF_s(Release)
    /\ WF_s(AcceptWatch) /\ WF_s(ServeRead) /\ WF_s(ProbeAnswer)
    /\ WF_s(StopFailed) /\ WF_s(Start)

Spec == Init /\ [][Next]_s /\ Fairness

(* Rules. *)

\* A read in progress always has its answer coming: no dead end.
NoStrandedRead == s.watched => (s.phase \in {"reading", "reading_dirty"} <=> s.rd # "none")

\* A change the client has not read is always owed somewhere it will act on:
\* the target owes a read, the read in flight will see it, a frame is coming,
\* or the link is not live and opens or polls with every target owed.
NoForgottenChange ==
    s.mark =>
        \/ s.phase \in {"dirty", "reading_dirty", "failed"}
        \/ s.phase = "reading" /\ (s.rd \in {"asked", "failed"} \/ (s.rd = "served" /\ s.rdMark))
        \/ s.chg \/ s.watchMsg \/ s.closedEv \/ s.fail # "none"
        \/ s.link # "open"

\* Every write to a watched target is eventually read, or the target is dropped.
Fresh == s.mark ~> ~s.mark
=============================================================================
