----------------------------- MODULE CohortGroup -----------------------------
(***************************************************************************)
(* What a cohort may tell its members when one member's write fails or a  *)
(* member's row changes between the cohort's read and its COMMIT.          *)
(*                                                                         *)
(* Code it describes:                                                      *)
(*   src/store/transition.zig  Members: begin (one read for the cohort),   *)
(*                             settle (each member's writes), release      *)
(*   src/store/Store.zig       Entry.finishCohort, Entry.holdCommit (one   *)
(*                             group COMMIT for the cohort),               *)
(*                             admitBashWatched (answers reset before      *)
(*                             every attempt), loss().redo_alone           *)
(*   src/store/engine/Mysql.zig  fence_guard and the per-write count       *)
(*                             guards, rolledBackGroup                     *)
(*                                                                         *)
(* A pass forms a cohort from the oldest pending members, at most `width` *)
(* of them. One read decides every member: a member whose row is gone is  *)
(* declined, the rest are admitted. The admitted members' writes, each     *)
(* with a guard that fails unless it changed exactly the row the read saw, *)
(* and one COMMIT go to the server together. A failed guard or a failed   *)
(* member write rolls the whole transaction back, so nothing of the        *)
(* cohort is saved. The Host then forgets every answer of the attempt and *)
(* redoes the pass with each member alone; a member that fails alone is    *)
(* told its own failure. A clean COMMIT restores the full width.           *)
(*                                                                         *)
(* Connection loss around the COMMIT is MysqlOwnership's: a cohort is one *)
(* group transaction there, and its rewind and redo are the same.          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    N,                  \* members, oldest first by number
    Cap,                \* the cohort width a clean pass uses
    Poison,             \* members whose own write always fails
    MaxEdits,           \* outside edits or deletes of member rows
    BreakCountGuard,    \* the server commits writes whose row changed
    BreakAnswerReset,   \* a redo keeps the failed attempt's answers
    BreakRedoAlone      \* a redo keeps the full width

Members == 1..N
Told == {"none", "admit", "decline", "failed"}

VARIABLES
    ver,        \* each member row's version; an outside edit or a save raises it
    gone,       \* rows deleted from outside
    saves,      \* times each member's admission was saved
    stale,      \* members saved although their row changed after the read
    pending,    \* members not yet told
    phase,      \* "idle", "decided" (read done), "sent" (writes and COMMIT sent)
    cohort,
    readVer,    \* the version the cohort's read saw
    verdict,    \* the Host's answer for each member, told once the COMMIT lands
    told,
    width,
    msg,        \* "none", "held" (on the server), "committed", "guard", "error"
    edits

vars == <<ver, gone, saves, stale, pending, phase, cohort, readVer, verdict, told, width, msg, edits>>

Oldest(S, k) == {m \in S : Cardinality({o \in S : o < m}) < k}

Admitted == {m \in cohort : verdict[m] = "admit"}

Init ==
    /\ ver = [m \in Members |-> 0]
    /\ gone = [m \in Members |-> FALSE]
    /\ saves = [m \in Members |-> 0]
    /\ stale = {}
    /\ pending = Members
    /\ phase = "idle"
    /\ cohort = {}
    /\ readVer = [m \in Members |-> 0]
    /\ verdict = [m \in Members |-> "none"]
    /\ told = [m \in Members |-> "none"]
    /\ width = Cap
    /\ msg = "none"
    /\ edits = 0

Form ==
    /\ phase = "idle"
    /\ pending # {}
    /\ cohort' = Oldest(pending, width)
    /\ readVer' = [m \in Members |-> IF m \in cohort' THEN ver[m] ELSE readVer[m]]
    /\ verdict' = [m \in Members |->
                     IF m \in cohort' THEN IF gone[m] THEN "decline" ELSE "admit"
                     ELSE verdict[m]]
    /\ phase' = "decided"
    /\ UNCHANGED <<ver, gone, saves, stale, pending, told, width, msg, edits>>

OutsideEdit(m) ==
    /\ edits < MaxEdits
    /\ m \in pending
    /\ ~gone[m]
    /\ \/ /\ ver' = [ver EXCEPT ![m] = @ + 1]
          /\ UNCHANGED gone
       \/ /\ gone' = [gone EXCEPT ![m] = TRUE]
          /\ UNCHANGED ver
    /\ edits' = edits + 1
    /\ UNCHANGED <<saves, stale, pending, phase, cohort, readVer, verdict, told, width, msg>>

Send ==
    /\ phase = "decided"
    /\ phase' = "sent"
    /\ msg' = "held"
    /\ UNCHANGED <<ver, gone, saves, stale, pending, cohort, readVer, verdict, told, width, edits>>

GuardHolds == \A m \in Admitted : ~gone[m] /\ ver[m] = readVer[m]

ServerRuns ==
    /\ msg = "held"
    /\ IF Admitted \cap Poison # {} THEN
          /\ msg' = "error"
          /\ UNCHANGED <<ver, saves, stale>>
       ELSE IF GuardHolds \/ BreakCountGuard THEN
          LET written == {m \in Admitted : ~gone[m]} IN
          /\ saves' = [m \in Members |-> IF m \in written THEN saves[m] + 1 ELSE saves[m]]
          /\ ver' = [m \in Members |-> IF m \in written THEN ver[m] + 1 ELSE ver[m]]
          /\ stale' = stale \cup {m \in written : ver[m] # readVer[m]}
          /\ msg' = "committed"
       ELSE
          /\ msg' = "guard"
          /\ UNCHANGED <<ver, saves, stale>>
    /\ UNCHANGED <<gone, pending, phase, cohort, readVer, verdict, told, width, edits>>

Answered == {m \in Members : verdict[m] # "none"}

HostCommitted ==
    /\ phase = "sent"
    /\ msg = "committed"
    /\ told' = [m \in Members |-> IF m \in Answered THEN verdict[m] ELSE told[m]]
    /\ pending' = pending \ Answered
    /\ verdict' = [m \in Members |-> "none"]
    /\ cohort' = {}
    /\ width' = Cap
    /\ msg' = "none"
    /\ phase' = "idle"
    /\ UNCHANGED <<ver, gone, saves, stale, readVer, edits>>

HostRolledBack ==
    /\ phase = "sent"
    /\ msg \in {"guard", "error"}
    /\ IF msg = "error" /\ Cardinality(cohort) = 1 THEN
          /\ told' = [m \in Members |-> IF m \in cohort THEN "failed" ELSE told[m]]
          /\ pending' = pending \ cohort
          /\ verdict' = [m \in Members |-> "none"]
          /\ width' = Cap
       ELSE
          /\ verdict' = IF BreakAnswerReset THEN verdict ELSE [m \in Members |-> "none"]
          /\ width' = IF BreakRedoAlone THEN width ELSE 1
          /\ UNCHANGED <<told, pending>>
    /\ cohort' = {}
    /\ msg' = "none"
    /\ phase' = "idle"
    /\ UNCHANGED <<ver, gone, saves, stale, readVer, edits>>

Done ==
    /\ pending = {}
    /\ phase = "idle"
    /\ UNCHANGED vars

Next ==
    \/ Form
    \/ Send
    \/ ServerRuns
    \/ HostCommitted
    \/ HostRolledBack
    \/ \E m \in Members : OutsideEdit(m)
    \/ Done

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ WF_vars(Form)
    /\ WF_vars(Send)
    /\ WF_vars(ServerRuns)
    /\ WF_vars(HostCommitted)
    /\ WF_vars(HostRolledBack)

TypeOK ==
    /\ ver \in [Members -> Nat]
    /\ gone \in [Members -> BOOLEAN]
    /\ saves \in [Members -> Nat]
    /\ stale \subseteq Members
    /\ pending \subseteq Members
    /\ phase \in {"idle", "decided", "sent"}
    /\ cohort \subseteq pending
    /\ verdict \in [Members -> {"none", "admit", "decline"}]
    /\ told \in [Members -> Told]
    /\ width \in 1..Cap
    /\ msg \in {"none", "held", "committed", "guard", "error"}

\* A member told it was admitted has its admission saved.
TellAdmittedMeansSaved == \A m \in Members : told[m] = "admit" => saves[m] = 1

\* A member told no, or told its own failure, has nothing saved.
DeclinedNotSaved == \A m \in Members : told[m] \in {"decline", "failed"} => saves[m] = 0

\* Every saved admission rests on the row as the cohort's read saw it.
SavedOnlyUnedited == stale = {}

\* One failing member does not keep the others waiting forever.
EveryMemberAnswered == <>(pending = {})
=============================================================================
