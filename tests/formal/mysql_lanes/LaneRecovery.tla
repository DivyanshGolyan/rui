--------------------------- MODULE LaneRecovery ---------------------------
EXTENDS Naturals

CONSTANTS Lanes, Responses, ToolLanes,
          BreakLaunch, BreakTool, BreakReply, BreakAck, BreakConsume,
          BreakStop, BreakMessage, BreakReplay, BreakSibling, BreakGate, BreakHandoff,
          BreakLimit, BreakProgress

VARIABLES lane, blocked, fenced
vars == <<lane, blocked, fenced>>

Initial == [unit |-> "writing", width |-> 0, connection |-> "up",
            pending |-> FALSE, seq |-> 0, replied |-> FALSE,
            input |-> "none", permit |-> TRUE, live |-> FALSE, starts |-> 0]

Init ==
    /\ lane = [i \in Lanes |-> Initial]
    /\ blocked = {}
    /\ fenced = FALSE

Update(i, value) ==
    /\ ~fenced
    /\ lane' = [lane EXCEPT ![i] = value]
    /\ UNCHANGED <<blocked, fenced>>

Ready(l) == l.connection = "up" /\ (~BreakProgress \/ blocked = {})

FinishWrite(i, l) ==
    /\ Ready(l)
    /\ l.unit = "writing"
    /\ Update(i, [l EXCEPT !.unit = "open", !.width = @ + 1])

Append(i, l) ==
    /\ Ready(l)
    /\ l.unit = "open" /\ l.width < Responses
    /\ BreakLimit \/ l.width < 16
    /\ Update(i, [l EXCEPT !.unit = "writing"])

SendCommit(i, l) ==
    /\ Ready(l)
    /\ l.unit = "open"
    /\ Update(i, [l EXCEPT !.unit = "sent", !.pending = TRUE])

ServerCommits(i, l) ==
    /\ l.pending
    /\ Update(i, [l EXCEPT !.pending = FALSE, !.seq = @ + 1])

Prove(i, l) ==
    /\ Ready(l)
    /\ l.unit = "sent" /\ ~l.pending
    /\ Update(i, [l EXCEPT !.unit = "proved"])

Reply(i, l) ==
    /\ Ready(l)
    /\ ~l.replied
    /\ l.unit = "proved" \/ (BreakReply /\ l.unit = "sent")
    /\ Update(i, [l EXCEPT !.replied = TRUE])

ClientInput(i, l) ==
    /\ l.starts = 0 /\ l.input = "none"
    /\ \E kind \in {"stop", "message"} : Update(i, [l EXCEPT !.input = kind])

Handoff(i, l) ==
    /\ l.permit
    /\ BreakHandoff \/ blocked = {}
    /\ l.unit = "proved" \/ (l.unit = "sent" /\ IF i \in ToolLanes THEN BreakTool ELSE BreakLaunch)
    /\ l.input # "stop" \/ BreakStop
    /\ l.input # "message" \/ BreakMessage
    /\ Update(i, [l EXCEPT !.permit = BreakConsume, !.live = TRUE, !.starts = @ + 1])

Lose(i) ==
    /\ ~fenced
    /\ lane' = [lane EXCEPT ![i].connection = "down"]
    /\ blocked' = blocked \cup {i}
    /\ UNCHANGED fenced

Reconnect(i, l) ==
    /\ l.connection = "down"
    /\ Update(i, [l EXCEPT !.connection = "waiting"])

Reclaim(i, l) ==
    /\ l.connection = "waiting"
    /\ Update(i, [l EXCEPT !.connection = "exclusive", !.pending = FALSE])

Fence(l) ==
    /\ ~fenced
    /\ l.connection # "up"
    /\ fenced' = TRUE
    /\ UNCHANGED <<lane, blocked>>

Settle(i, l) ==
    /\ ~fenced
    /\ l.connection = "exclusive" \/ (BreakReplay /\ l.connection = "waiting" /\ l.pending)
    /\ LET wrongLane == BreakAck /\ l.unit = "sent" /\ \E j \in Lanes \ {i} : lane[j].seq = 1
           settled == IF l.seq = 1 \/ wrongLane
                      THEN [l EXCEPT !.connection = "up", !.unit = "proved"]
                      ELSE [l EXCEPT !.connection = "up", !.unit = "writing", !.width = 0]
       IN lane' = [j \in Lanes |-> IF j = i THEN settled
                        ELSE IF BreakSibling THEN [lane[j] EXCEPT !.live = FALSE]
                        ELSE lane[j]]
    /\ blocked' = IF BreakGate THEN {} ELSE blocked \ {i}
    /\ UNCHANGED fenced

Drive(i) ==
    LET l == lane[i] IN
    FinishWrite(i, l) \/ Append(i, l) \/ SendCommit(i, l) \/ ServerCommits(i, l) \/ Prove(i, l) \/ Reply(i, l)

Next ==
    \/ \E i \in Lanes :
          LET l == lane[i] IN
          \/ Drive(i)
          \/ ClientInput(i, l)
          \/ Handoff(i, l)
          \/ Lose(i)
          \/ Reconnect(i, l)
          \/ Reclaim(i, l)
          \/ Settle(i, l)
          \/ Fence(l)
    \/ /\ fenced /\ UNCHANGED vars

Spec == Init /\ [][Next]_vars /\ \A i \in Lanes : WF_vars(Drive(i))

Proved(l) == l.unit = "proved" /\ l.seq = 1
LaunchAfterProof == \A i \in Lanes \ ToolLanes : lane[i].starts > 0 => Proved(lane[i])
ToolAfterProof == \A i \in ToolLanes : lane[i].starts > 0 => Proved(lane[i])
ReplyAfterProof == \A i \in Lanes : lane[i].replied => lane[i].unit = "proved"
AcknowledgedSaved == \A i \in Lanes : lane[i].replied => lane[i].seq = 1
PermitOnce == \A i \in Lanes : lane[i].starts <= 1
CurrentAtLaunch == \A i \in Lanes : lane[i].starts > 0 => lane[i].input = "none"
KeepLiveWork == \A i \in Lanes : lane[i].starts > 0 => lane[i].live
NoAmbiguousReplay == \A i \in Lanes : lane[i].unit = "writing" => ~lane[i].pending /\ lane[i].seq = 0
AllLossesCovered == blocked = {i \in Lanes : lane[i].connection # "up"}
GroupLimit == \A i \in Lanes : lane[i].width <= 16

StartAllowed ==
    [][(\E i \in Lanes : lane'[i].starts > lane[i].starts) =>
       (~fenced /\ \A j \in Lanes : lane[j].connection = "up")]_vars

HealthyProgress == \A i \in Lanes :
    (lane[i].connection = "up" /\ ~lane[i].replied) ~>
    (lane[i].replied \/ lane[i].connection # "up" \/ fenced)
=============================================================================
