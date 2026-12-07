-------------------------- MODULE BackgroundDelivery --------------------------
(***************************************************************************)
(* A background Action's final result as Session input: exactly once,     *)
(* stop wins, and the credit it keeps.                                     *)
(*                                                                         *)
(* Code (feature/final-delivery, #1550, shared saved/owed-stop predicate):                    *)
(*   src/action_control.zig            choose: promotion keeps its credit  *)
(*   src/store/domain/sourced_input.zig Final.admit                        *)
(*   src/store/domain/action.zig        SettleAttempt, RecoverUncertain,   *)
(*                                      settle_facts, uncertain_facts,     *)
(*                                      actionStoppedSql, eligibleSql      *)
(*   src/store/domain/command.zig       StopSession (session_stop row,     *)
(*                                      owed settlement), DecidePermission *)
(*   src/store/domain/model_admission.zig queued_input_sql, bind_messages  *)
(*   src/store/domain/turn.zig          parent stop owes child stops       *)
(*   src/store/domain/action_task.zig   HandToServer: an MCP task handle   *)
(*   src/server_mcp_tasks.zig           polls a server-held task, settles  *)
(*   src/store/domain/app_call.zig      ClaimNext, ExpireOne: app calls    *)
(*   src/server_replies.zig             claim and answer routes            *)
(*   src/execution_turn.zig             cutOffClosedLines (RecoverUncertain *)
(*                                      .closed scope)                     *)
(*                                                                         *)
(* Every Store write is one serialized transaction, so each action below  *)
(* is one transaction. One Session is modelled; a stop of its attached     *)
(* parent reaches it first as an owed stop (session_stop_owed, unsettled), *)
(* and later as its own session_stop row.                                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Actions,     \* the Session's Actions that may run in background
    Credits,     \* the Host's custody credits
    AppActions,  \* the Actions that call an app tool: offered, then claimed by an app line
    \* The fix under test: final admission also treats an owed parent stop
    \* as stopped. TRUE matches action.stoppedSql shared by every reader.
    AdmitChecksOwed,
    \* Mutations that remove a guard #1550 has. All FALSE describes it.
    BreakStoppedCheck,   \* Final.admit ignores `stopped`
    BreakResolvedGuard,  \* a Resolution may be written twice
    BreakClaimOnce,      \* ClaimNext may claim a call already claimed
    BreakOpenLineCheck   \* the cut-off sweep ignores which lines are open

VARIABLES
    phase,       \* [Actions -> "idle" | "fg" | "bg" | "server" | "offered" | "claimed" | "done"]
    orphan,      \* [Actions -> BOOL]: its Host died before it resolved
    admitted,    \* set of final inputs: [a, id, afterStop, bound]
    resolutions, \* [Actions -> Nat]: Resolutions written
    nextId,      \* next admission_id
    stopCut,     \* session_stop.admission_cutoff (0: never stopped)
    actStopped,  \* [Actions -> BOOL]: covered by a session_stop action_cutoff
    owed,        \* the parent's stop is owed here and unsettled
    stopAsked,   \* a stop (own or parent's) has been requested: history
    turnOpen,
    hostUp,
    waiter,      \* a new foreground call: "none" | "waiting" | "running" | "done"
    appBg,       \* [Actions -> BOOL]: an app call was moved to background
    line,        \* the app's current line (a token; tokens never repeat)
    lineUp,      \* that line is open
    claimLine,   \* [Actions -> Nat]: the line whose claim holds the call (0: none)
    claims,      \* [Actions -> Nat]: claims written
    liveCutOff   \* history: a cut-off ended a claim whose line was still open

vars == <<phase, orphan, admitted, resolutions, nextId, stopCut, actStopped,
          owed, stopAsked, turnOpen, hostUp, waiter, appBg, line, lineUp,
          claimLine, claims, liveCutOff>>
appVars == <<appBg, line, lineUp, claimLine, claims, liveCutOff>>

Held == Cardinality({a \in Actions : phase[a] \in {"fg", "bg"}})
        + (IF waiter = "running" THEN 1 ELSE 0)

Init ==
    /\ phase = [a \in Actions |-> "idle"]
    /\ orphan = [a \in Actions |-> FALSE]
    /\ admitted = {}
    /\ resolutions = [a \in Actions |-> 0]
    /\ nextId = 1
    /\ stopCut = 0
    /\ actStopped = [a \in Actions |-> FALSE]
    /\ owed = FALSE /\ stopAsked = FALSE
    /\ turnOpen = FALSE /\ hostUp = TRUE
    /\ waiter = "none"
    /\ appBg = [a \in Actions |-> FALSE]
    /\ line = 1 /\ lineUp = TRUE
    /\ claimLine = [a \in Actions |-> 0]
    /\ claims = [a \in Actions |-> 0]
    /\ liveCutOff = FALSE

(* A model request in the Turn calls a tool: an Attempt takes a credit.    *)
Dispatch(a) ==
    /\ hostUp /\ turnOpen /\ phase[a] = "idle" /\ ~actStopped[a] /\ ~owed
    /\ a \in AppActions \/ Held < Credits
    /\ phase' = [phase EXCEPT ![a] = IF a \in AppActions THEN "offered" ELSE "fg"]
    /\ UNCHANGED <<orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* action_control.choose: any non-core Action not stopped, no capacity.    *)
Promote(a) ==
    /\ hostUp /\ phase[a] = "fg" /\ ~actStopped[a] /\ ~orphan[a]
    /\ phase' = [phase EXCEPT ![a] = "bg"]
    /\ UNCHANGED <<orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* The same promotion of an app call, offered or claimed: no credit moves. *)
PromoteApp(a) ==
    /\ hostUp /\ phase[a] \in {"offered", "claimed"} /\ ~actStopped[a] /\ ~orphan[a] /\ ~appBg[a]
    /\ appBg' = [appBg EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter, line, lineUp, claimLine, claims, liveCutOff>>

(* Final.admit inside the Resolution's transaction.                       *)
StoppedForAdmit(a) ==
    /\ ~BreakStoppedCheck
    /\ actStopped[a] \/ (AdmitChecksOwed /\ owed)

Resolve(a) ==
    /\ resolutions' = [resolutions EXCEPT ![a] = resolutions[a] + 1]
    /\ phase' = [phase EXCEPT ![a] = "done"]
    /\ IF (phase[a] \in {"bg", "server"} \/ appBg[a]) /\ ~StoppedForAdmit(a)
       THEN /\ admitted' = admitted \cup
                 {[a |-> a, id |-> nextId, afterStop |-> (stopAsked \/ actStopped[a]), bound |-> FALSE]}
            /\ nextId' = nextId + 1
       ELSE UNCHANGED <<admitted, nextId>> /\ UNCHANGED appVars

(* SettleAttempt: the call finishes, fails, times out (its deadline) or    *)
(* ends stopped. Always possible for a live call: deadlines bound it.      *)
Settle(a) ==
    /\ hostUp /\ phase[a] \in {"fg", "bg"} /\ ~orphan[a]
    /\ Resolve(a)
    /\ UNCHANGED <<orphan, stopCut, actStopped, owed, stopAsked, turnOpen,
                   hostUp, waiter>> /\ UNCHANGED appVars

(* HandToServer: the server took the call as a task. One transaction      *)
(* records the handle and backgrounds the Action; the Host's custody ends  *)
(* there, so the credit is free. A stopped Action is refused.              *)
HandToServer(a) ==
    /\ hostUp /\ phase[a] \in {"fg", "bg"} /\ ~orphan[a]
    /\ ~actStopped[a] /\ ~(AdmitChecksOwed /\ owed)   \* action.actionStopped
    /\ phase' = [phase EXCEPT ![a] = "server"]
    /\ UNCHANGED <<orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* The poller settles a server-held task: its result, its ttl, a stop or   *)
(* a question. No custody: the Store's resolved-once guard keeps it single. *)
(* Host death leaves it alone and recovery skips it, so any Host settles it. *)
SettleHeld(a) ==
    /\ hostUp /\ phase[a] = "server"
    /\ Resolve(a)
    /\ UNCHANGED <<orphan, stopCut, actStopped, owed, stopAsked, turnOpen,
                   hostUp, waiter>> /\ UNCHANGED appVars

(* The resolved-once guard (`resolution_code IS NULL`), broken.            *)
SettleAgain(a) ==
    /\ BreakResolvedGuard /\ hostUp /\ phase[a] = "done" /\ resolutions[a] = 1
    /\ phase' = [phase EXCEPT ![a] = "bg"]
    /\ UNCHANGED <<orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

HostDies ==
    /\ hostUp
    /\ hostUp' = FALSE
    /\ orphan' = [a \in Actions |-> orphan[a] \/ phase[a] \in {"fg", "bg", "claimed"}]
    /\ turnOpen' = FALSE
    /\ waiter' = IF waiter = "running" THEN "done" ELSE waiter
    /\ lineUp' = FALSE
    /\ UNCHANGED <<phase, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, appBg, line, claimLine, claims, liveCutOff>>

HostStarts ==
    /\ ~hostUp /\ hostUp' = TRUE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, owed, stopAsked, turnOpen, waiter>> /\ UNCHANGED appVars

(* RecoverUncertain: an indeterminate Resolution, never a retry.          *)
Recover(a) ==
    /\ hostUp /\ orphan[a] /\ phase[a] \in {"fg", "bg", "claimed"}
    /\ Resolve(a)
    /\ orphan' = [orphan EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<stopCut, actStopped, owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* StopSession on this Session: session_stop with both cutoffs; the       *)
(* selected Turn ends. Running calls then settle as stopped.               *)
ApplyStop ==
    /\ stopCut' = nextId - 1
    /\ actStopped' = [a \in Actions |-> TRUE]
    /\ turnOpen' = FALSE

UserStops ==
    /\ hostUp /\ ~stopAsked
    /\ ApplyStop
    /\ stopAsked' = TRUE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, owed, hostUp, waiter>> /\ UNCHANGED appVars

(* A per-Action stop selects only this unresolved Action.                 *)
StopAction(a) ==
    /\ hostUp /\ phase[a] \in {"fg", "bg", "server", "offered", "claimed"} /\ ~actStopped[a]
    /\ actStopped' = [actStopped EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* The attached parent stops: turn.zig owes this Session a stop.           *)
ParentStops ==
    /\ hostUp /\ ~stopAsked
    /\ owed' = TRUE /\ stopAsked' = TRUE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* The owed stop settles as this Session's own StopSession.               *)
OwedStopSettles ==
    /\ hostUp /\ owed
    /\ ApplyStop
    /\ owed' = FALSE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopAsked,
                   hostUp, waiter>> /\ UNCHANGED appVars

Eligible(i) == ~i.bound /\ i.id > stopCut
BindEligible == admitted' = {[i EXCEPT !.bound = i.bound \/ Eligible(i)] : i \in admitted}

(* model_admission: queued input starts a Turn when none is open.          *)
StartTurn ==
    /\ hostUp /\ ~turnOpen /\ \E i \in admitted : Eligible(i)
    /\ BindEligible
    /\ turnOpen' = TRUE
    /\ UNCHANGED <<phase, orphan, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, hostUp, waiter>> /\ UNCHANGED appVars

(* The running Turn's next input boundary takes queued input.              *)
InputBoundary ==
    /\ hostUp /\ turnOpen /\ \E i \in admitted : Eligible(i)
    /\ BindEligible
    /\ UNCHANGED <<phase, orphan, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter>> /\ UNCHANGED appVars

(* A person's first message opens the Turn that calls the tools.           *)
PersonStartsTurn ==
    /\ hostUp /\ ~turnOpen /\ ~stopAsked /\ \A a \in Actions : phase[a] = "idle"
    /\ turnOpen' = TRUE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, owed, stopAsked, hostUp, waiter>> /\ UNCHANGED appVars

TurnEnds ==
    /\ turnOpen /\ \A a \in Actions : phase[a] \notin {"fg", "offered", "claimed"} \/ appBg[a]
    /\ turnOpen' = FALSE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, owed, stopAsked, hostUp, waiter>> /\ UNCHANGED appVars

(* Another foreground call needs a credit while background calls hold them. *)
WaiterArrives ==
    /\ waiter = "none" /\ hostUp
    /\ waiter' = "waiting"
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, owed, stopAsked, turnOpen, hostUp>> /\ UNCHANGED appVars

WaiterRuns ==
    /\ waiter = "waiting" /\ hostUp /\ Held < Credits
    /\ waiter' = "running"
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, owed, stopAsked, turnOpen, hostUp>> /\ UNCHANGED appVars

WaiterEnds ==
    /\ waiter = "running"
    /\ waiter' = "done"
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut,
                   actStopped, owed, stopAsked, turnOpen, hostUp>> /\ UNCHANGED appVars

(* ClaimNext: the first claim on an open line wins; action.ready_sql      *)
(* leaves a stopped call unoffered.                                        *)
AppClaim(a) ==
    /\ hostUp /\ lineUp /\ ~orphan[a]
    /\ phase[a] = "offered" \/ (BreakClaimOnce /\ phase[a] = "claimed")
    /\ ~actStopped[a] /\ ~(AdmitChecksOwed /\ owed)
    /\ phase' = [phase EXCEPT ![a] = "claimed"]
    /\ claimLine' = [claimLine EXCEPT ![a] = line]
    /\ claims' = [claims EXCEPT ![a] = claims[a] + 1]
    /\ UNCHANGED <<orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter, appBg, line, lineUp, liveCutOff>>

(* The claimant's answer settles only while its handle holds the call.    *)
AppAnswer(a) ==
    /\ hostUp /\ lineUp /\ phase[a] = "claimed" /\ claimLine[a] = line /\ ~orphan[a]
    /\ Resolve(a)
    /\ UNCHANGED <<orphan, stopCut, actStopped, owed, stopAsked, turnOpen,
                   hostUp, waiter>> /\ UNCHANGED appVars

(* ExpireOne: the wait ends a call unclaimed (failed) or claimed          *)
(* (indeterminate). Deadlines bound every app call.                       *)
AppExpire(a) ==
    /\ hostUp /\ phase[a] \in {"offered", "claimed"} /\ ~orphan[a]
    /\ Resolve(a)
    /\ UNCHANGED <<orphan, stopCut, actStopped, owed, stopAsked, turnOpen,
                   hostUp, waiter>> /\ UNCHANGED appVars

(* The line closes; the app opens a new one with a new token.             *)
LineCloses ==
    /\ hostUp /\ lineUp /\ lineUp' = FALSE
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter, appBg, line, claimLine, claims, liveCutOff>>

LineOpens ==
    /\ hostUp /\ ~lineUp /\ line < 3
    /\ lineUp' = TRUE /\ line' = line + 1
    /\ UNCHANGED <<phase, orphan, admitted, resolutions, nextId, stopCut, actStopped,
                   owed, stopAsked, turnOpen, hostUp, waiter, appBg, claimLine, claims, liveCutOff>>

(* RecoverUncertain .closed: ends a claim whose line is no longer open.   *)
CutOff(a) ==
    /\ hostUp /\ phase[a] = "claimed" /\ ~orphan[a]
    /\ (claimLine[a] # line \/ ~lineUp) \/ BreakOpenLineCheck
    /\ Resolve(a)
    /\ liveCutOff' = (liveCutOff \/ (lineUp /\ claimLine[a] = line))
    /\ UNCHANGED <<orphan, stopCut, actStopped, owed, stopAsked, turnOpen,
                   hostUp, waiter, appBg, line, lineUp, claimLine, claims>>

Next ==
    \/ \E a \in Actions : Dispatch(a) \/ Promote(a) \/ Settle(a) \/ Recover(a) \/ StopAction(a)
                          \/ SettleAgain(a) \/ HandToServer(a) \/ SettleHeld(a)
                          \/ PromoteApp(a) \/ AppClaim(a) \/ AppAnswer(a) \/ AppExpire(a) \/ CutOff(a)
    \/ LineCloses \/ LineOpens
    \/ HostDies \/ HostStarts \/ UserStops \/ ParentStops \/ OwedStopSettles
    \/ StartTurn \/ InputBoundary \/ PersonStartsTurn \/ TurnEnds
    \/ WaiterArrives \/ WaiterRuns \/ WaiterEnds

\* Deadlines end every live call; the Host comes back; owed stops settle.
Fairness ==
    /\ \A a \in Actions : SF_vars(Settle(a)) /\ SF_vars(Recover(a)) /\ SF_vars(SettleHeld(a))
                         /\ SF_vars(AppExpire(a))
    /\ WF_vars(HostStarts) /\ SF_vars(WaiterRuns) /\ SF_vars(OwedStopSettles)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
AdmissionsOf(a) == {i \in admitted : i.a = a}

\* Each final Resolution is delivered at most once.
DeliveredAtMostOnce == \A a \in Actions : Cardinality(AdmissionsOf(a)) <= 1

\* Each Action resolves once, even across Host death.
ResolvedOnce == \A a \in Actions : resolutions[a] <= 1

\* Stop wins: no Turn takes a background result that finished after the
\* Session (or its attached parent) was asked to stop.
StopWins == \A i \in admitted : i.bound => ~i.afterStop

\* An app call is claimed at most once: the first claim wins.
ClaimedOnce == \A a \in Actions : claims[a] <= 1

\* The cut-off sweep never ends a claim whose line is still open.
NoLiveCutOff == ~liveCutOff

\* Backgrounding keeps the call's credit: never more held than exist.
CreditsHeld == Held <= Credits

\* A foreground call waiting while background calls hold every credit
\* eventually runs: deadlines bound the wait.
WaiterEventuallyRuns == (waiter = "waiting") ~> (waiter # "waiting")
=============================================================================
