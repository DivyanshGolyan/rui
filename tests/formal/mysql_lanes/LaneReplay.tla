--------------------------- MODULE LaneReplay ---------------------------
EXTENDS Naturals

(* Refine LaneRecovery.Settle for one two-member group. Each cut gets a new
   serial. Bound time to one window advance to keep the serial space finite. *)
CONSTANTS BreakHolder, BreakReload, BreakPrefix, BreakDiscard, BreakDrain, BreakProof
VARIABLES r, stopping
vars == <<r, stopping>>

Init ==
    /\ stopping = FALSE
    /\ r = [phase |-> "commit", ticket |-> 1, durable |-> 0, discarded |-> {},
            uncertain |-> FALSE, seq |-> 0, saved |-> 0, consumed |-> 0, returned |-> 0,
            attempt |-> 0, elapsed |-> FALSE, holder |-> 0, expected |-> 0]

Done == r.phase \in {"done", "fenced"}
NeedsProof == r.phase \in {"commit", "ack"} \/ r.uncertain
Target == IF r.ticket = 1 THEN 2 ELSE r.saved + 1

Finish(reason) ==
    r' = [r EXCEPT !.phase = reason, !.returned = 2,
                   !.consumed = IF BreakPrefix THEN 0 ELSE @]

Publish ==
    r' = [r EXCEPT !.uncertain = FALSE, !.saved = Target, !.consumed = Target, !.returned = Target,
                   !.durable = r.ticket, !.phase = IF Target = 2 THEN "done" ELSE "next"]

(* An unanswered COMMIT may land before exclusive access returns. *)
LoseCommit ==
    \E result \in {r.saved, Target} :
        r' = [r EXCEPT !.phase = "away", !.uncertain = TRUE, !.seq = result]

WindowPasses ==
    /\ r.phase = "away" /\ ~r.elapsed
    /\ UNCHANGED stopping
    /\ \E remaining \in 0..(r.attempt - 1) :
        r' = [r EXCEPT !.elapsed = TRUE, !.attempt = remaining]

Reconnect ==
    IF r.attempt = 3 THEN Finish("fenced")
    ELSE r' = [r EXCEPT !.phase = "inspect", !.attempt = @ + 1]

Inspect ==
    \/ /\ r.holder # 0
       /\ IF r.holder # r.expected THEN Finish("fenced")
          ELSE r' = [r EXCEPT !.phase = "release"]
    \/ \* The predecessor has left. GET_LOCK succeeds before the reply.
       r' = [r EXCEPT !.phase = "proof", !.holder = r.attempt,
                         !.expected = IF BreakHolder THEN @ ELSE r.attempt]
    \/ Finish("fenced")  \* Foreign owner or epoch.

Prove ==
    IF r.seq > r.saved THEN Publish
    ELSE r' = [r EXCEPT !.phase = "reloadSend", !.uncertain = FALSE,
                        !.discarded = IF BreakDiscard THEN (r.durable + 1)..r.ticket
                                      ELSE @ \cup {r.ticket}]

Step ==
    /\ ~Done
    /\ UNCHANGED stopping
    /\ IF stopping /\ (~NeedsProof \/ BreakProof) /\ ~BreakDrain THEN Finish("done")
       ELSE CASE r.phase = "next" -> r' = [r EXCEPT !.phase = "send", !.ticket = @ + 1,
                                            !.holder = 0, !.expected = 0]
               [] r.phase = "send" -> r' = [r EXCEPT !.phase = "commit"]
               [] r.phase = "commit" -> LoseCommit \/ r' = [r EXCEPT !.seq = Target, !.phase = "ack"]
               [] r.phase = "ack" -> Publish
               [] r.phase = "away" -> Reconnect
               [] r.phase = "inspect" -> Inspect
               [] r.phase = "release" -> r' = [r EXCEPT !.phase = "inspect", !.holder = 0, !.expected = 0]
                                       \/ r' = [r EXCEPT !.phase = "away"]
               [] r.phase = "proof" -> Prove
               [] r.phase = "reloadSend" -> r' = [r EXCEPT !.phase = "reloadRead"]
               [] r.phase = "reloadRead" -> r' = [r EXCEPT !.phase = "next"]

LostSocket ==
    /\ r.phase \in {"inspect", "release", "proof", "reloadSend", "reloadRead", "send"}
    /\ UNCHANGED stopping
    /\ IF BreakReload /\ r.phase \in {"reloadSend", "reloadRead"} THEN Finish("fenced")
       ELSE r' = [r EXCEPT !.phase = "away"]

Next == Step \/ WindowPasses \/ LostSocket \/ (~stopping /\ stopping' = TRUE /\ UNCHANGED r) \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)

KnownHolder == r.phase = "inspect" => r.holder = r.expected
PrefixSettled == r.consumed = r.saved /\ r.saved <= r.seq /\ r.returned = IF Done THEN 2 ELSE r.saved
ReplayUnsaved == r.phase \in {"next", "send"} => r.saved = r.seq
Durable(s) == (1..s.durable) \ s.discarded
TicketFinal == [][(Durable(r) \subseteq Durable(r')) /\ (r.discarded \subseteq r'.discarded)]_vars
ProofBeforeDone == r.phase = "done" => ~r.uncertain /\ r.saved = r.seq
RetryReload == [][(r.phase \in {"reloadSend", "reloadRead"} /\ ~stopping) => r'.phase # "fenced"]_vars
StopSafe == [][(stopping /\ ~NeedsProof) => r'.phase \notin {"send", "commit"} \/ r' = r]_vars
BoundedReplay == [][WindowPasses \/ r.attempt <= r'.attempt]_vars
Drain == stopping ~> Done
=============================================================================
