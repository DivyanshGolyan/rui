-------------------------- MODULE SessionDelivery --------------------------
EXTENDS BackgroundDelivery

\* Root 1 has either a chain or sibling leaves. Each edge is named by its
\* child. Mode puts an older ordinary input before Stop on 1 -> 2.
\* A result for the parent waits through its archive or open import. The answer
\* to the ordinary input can stand behind that result on the same edge, and the
\* archive cannot finish without it, so the archiving parent takes the result
\* into custody and applies it later.
CONSTANTS N, Siblings, StopCount, Producers, Mode, Deletable, Focus,
          BreakForward, BreakOrder, BreakDedup, BreakRefuse, BreakGone,
          BreakQuiet, BreakWake, BreakProof, BreakCustody
Nodes == 1..N
Children == 2..N
Parent(c) == IF Siblings THEN 1 ELSE c-1
Kids(s) == {c \in Children : Parent(c) = s}
ASSUME /\ N >= 2 /\ Producers \subseteq Children /\ Deletable \subseteq Nodes
       /\ Mode \in {"none", "archive", "import"} /\ (Mode = "none" \/ Deletable = {})
       /\ Focus = 0 \/ (Focus \in Children /\ Kids(Focus) = {} /\ Focus \notin Deletable)
Msg(k,c,i) == [kind |-> k, child |-> c, event |-> i]
Stop(c,i) == Msg("stop",c,i)
Result(c) == Msg("result",c,1)
Activity(c) == Msg("activity",c,1)
Push == Msg("input",2,0)
Answer == Msg("answer",2,1)
Initial == IF Mode = "none" THEN {} ELSE {Push}
Answers == IF Mode = "none" THEN {} ELSE {Answer}
Stops == {Stop(c,i) : c \in Children, i \in 1..StopCount}
Results == {Result(c) : c \in Producers}
Activities == {Activity(c) : c \in Producers}
Mail == Initial \cup Answers \cup Stops \cup Results \cup Activities
Down(s,i) == {Stop(c,i) : c \in Kids(s)}
Target(m) == IF m.kind \in {"stop","input"} THEN m.child ELSE Parent(m.child)
Inputs(s) == {m \in Initial \cup Results : Target(m) = s}

\* receipts = peer command keys. rejected records their refusal verdicts.
\* reply[c] is a disposable read of a durable answer by the sender's owner,
\* never a required response from the receiver's Host. A deleted lifetime
\* remains missing. Surviving commands and committed mail are retained.
\* behind: the child posted its answer after its ending. kept: results received
\* into custody (pending_child_result) and not yet applied.
VARIABLES issued, opened, completed, cancelled, outbox, receipts, rejected,
          acked, goneAck, reply, Gone, holding, deferred,
          history, pending, taken, covered, repeated, reordered, behind, kept
peer == <<issued,opened,completed,cancelled,outbox,receipts,rejected,
          acked,goneAck,reply,Gone,holding,deferred,
          history,pending,taken,covered,repeated,reordered,behind,kept>>
all == <<vars,peer>>
Upward(c) == {Result(c), Activity(c)}
Earlier(m) ==
    CASE m \in Answers -> IF behind THEN Upward(2) \cap outbox ELSE {}
      [] m \in Results \cup Activities -> IF behind \/ m.child # 2 THEN {} ELSE Answers \cap outbox
      [] OTHER -> {n \in Mail : n.child = m.child /\ Target(n) = Target(m) /\ n.event < m.event}
none == Msg("none",0,0)
Empty == [c \in Children |-> none]
PeerInit ==
    /\ Init /\ issued = 0 /\ opened = {} /\ completed = {} /\ cancelled = {}
    /\ outbox = Initial /\ receipts = {} /\ rejected = {} /\ acked = {}
    /\ goneAck = {} /\ reply = Empty /\ Gone = {}
    /\ holding = (Mode # "none") /\ deferred = FALSE
    /\ history = {} /\ pending = {} /\ taken = {} /\ covered = {}
    /\ repeated = FALSE /\ reordered = FALSE /\ behind = FALSE /\ kept = {}

Cut(s) ==
    /\ covered' = covered \cup (history \cap Inputs(s))
    /\ pending' = pending \ Inputs(s)
    /\ IF s = Focus THEN CommitLocalStop ELSE UNCHANGED vars
RootStop ==
    /\ hostUp /\ 1 \notin Gone /\ issued < StopCount
    /\ issued' = issued + 1 /\ Cut(1)
    /\ outbox' = outbox \cup Down(1, issued+1)
    /\ UNCHANGED <<opened,completed,cancelled,receipts,rejected,acked,goneAck,
                   reply,Gone,holding,deferred,history,taken,repeated,reordered,behind,kept>>

\* Each producer models a single Turn. A natural close and a received Stop
\* can each win at the child. Confirming the parent's command adds Activity only.
BeginTurn(c) ==
    /\ hostUp /\ c \in Producers \ (Gone \cup opened \cup completed \cup cancelled)
    /\ opened' = opened \cup {c}
    /\ UNCHANGED <<vars,issued,completed,cancelled,outbox,receipts,rejected,acked,
                   goneAck,reply,Gone,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
CloseTurn(c) ==
    /\ hostUp /\ c \in opened \ Gone
    /\ opened' = opened \ {c} /\ completed' = completed \cup {c}
    /\ outbox' = outbox \cup {Result(c)}
    /\ UNCHANGED <<vars,issued,cancelled,receipts,rejected,acked,goneAck,
                   reply,Gone,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
StopEffect(m) ==
    LET c == m.child IN
    /\ Cut(c) /\ opened' = opened \ {c}
    /\ cancelled' = cancelled \cup (opened \cap {c})
    /\ outbox' = outbox \cup (IF BreakForward THEN {} ELSE Down(c,m.event))
                  \cup (IF c \in opened THEN {IF BreakQuiet THEN Result(c) ELSE Activity(c)} ELSE {})
    /\ UNCHANGED <<history,behind,kept>>
\* The child answers the ordinary input in the transaction that receives it.
AnswerPush(m) ==
    /\ outbox' = outbox \cup (IF m = Push THEN {Answer} ELSE {})
    /\ behind' = IF m = Push THEN Upward(2) \cap outbox # {} ELSE behind
Apply(m) ==
    /\ history' = history \cup {m}
    /\ pending' = IF BreakWake THEN pending ELSE pending \cup {m}
\* ReceiveResult: an archiving parent whose own call still waits for an answer.
Claimed == Push \in outbox /\ Answer \notin receipts
Keeps(m) == m \in Results /\ holding /\ Mode = "archive" /\ Claimed /\ ~BreakCustody
OtherEffect(m) ==
    /\ IF Keeps(m) THEN kept' = kept \cup {m} /\ UNCHANGED <<history,pending>>
       ELSE /\ UNCHANGED kept
            /\ IF m \in Inputs(Target(m)) THEN Apply(m) ELSE UNCHANGED <<history,pending>>
    /\ AnswerPush(m)
    /\ UNCHANGED <<vars,opened,cancelled,covered>>
Head(m) == m \in outbox \ acked /\ (BreakOrder \/ Earlier(m) \subseteq acked)
Attempt(m) == hostUp /\ Head(m) /\ Target(m) \notin Gone
Waits(m) == holding /\ m \in Results /\ ~Keeps(m)
MustRefuse(m) == Waits(m) \/ (m = Push /\ Mode = "import")
Receive(m) ==
    /\ Attempt(m) /\ ~MustRefuse(m)
    /\ IF m \in receipts /\ ~BreakDedup THEN UNCHANGED <<vars,peer>>
       ELSE /\ receipts' = receipts \cup {m}
            /\ repeated' = (repeated \/ m \in receipts)
            /\ reordered' = (reordered \/ ~(Earlier(m) \subseteq acked))
            /\ IF m.kind = "stop" THEN StopEffect(m) ELSE OtherEffect(m)
            /\ UNCHANGED <<issued,completed,rejected,acked,goneAck,reply,Gone,holding,deferred,taken>>
Refuse(m) ==
    /\ Attempt(m) /\ MustRefuse(m) /\ m \notin receipts
    /\ IF Waits(m) \/ BreakRefuse
       THEN /\ deferred' = TRUE /\ UNCHANGED <<receipts,rejected,outbox,behind>>
       ELSE /\ receipts' = receipts \cup {m} /\ rejected' = rejected \cup {m}
            /\ AnswerPush(m) /\ UNCHANGED deferred
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,acked,goneAck,
                   reply,Gone,holding,history,pending,taken,covered,repeated,reordered,kept>>
\* Drain: the held result is applied once the archive has settled.
Drain(m) ==
    /\ hostUp /\ m \in kept /\ ~holding /\ Target(m) \notin Gone
    /\ kept' = kept \ {m} /\ Apply(m)
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,reply,Gone,holding,deferred,taken,covered,repeated,reordered,behind>>
ReleaseHold ==
    /\ holding /\ ~(Mode = "archive" /\ Claimed)
    /\ holding' = FALSE /\ deferred' = FALSE
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,reply,Gone,history,pending,taken,covered,repeated,reordered,behind,kept>>
Delete(s) ==
    /\ s \in Deletable \ Gone /\ Gone' = Gone \cup {s}
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,reply,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
ReadReply(m) ==
    /\ hostUp /\ Head(m) /\ reply[m.child] = none
    /\ m \in receipts \/ (~BreakGone /\ Target(m) \in Gone) \/ BreakProof
    /\ reply' = [reply EXCEPT ![m.child] = m]
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,Gone,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
Ack(m) ==
    /\ hostUp /\ reply[m.child] = m
    /\ acked' = acked \cup {m} /\ reply' = [reply EXCEPT ![m.child] = none]
    /\ goneAck' = IF m \in receipts THEN goneAck ELSE goneAck \cup {m}
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   Gone,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
LoseAnswer(c) ==
    /\ reply[c] # none /\ reply' = [reply EXCEPT ![c] = none]
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,Gone,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
Take(s) ==
    /\ hostUp /\ s \notin Gone /\ (pending \cap Inputs(s)) # {}
    /\ taken' = taken \cup (pending \cap Inputs(s)) /\ pending' = pending \ Inputs(s)
    /\ UNCHANGED <<vars,issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,reply,Gone,holding,deferred,history,covered,repeated,reordered,behind,kept>>
Crash ==
    /\ HostDies /\ reply' = Empty
    /\ UNCHANGED <<issued,opened,completed,cancelled,outbox,receipts,rejected,
                   acked,goneAck,Gone,holding,deferred,history,pending,taken,covered,repeated,reordered,behind,kept>>
Restart == HostStarts /\ UNCHANGED peer
Local == Focus # 0 /\ UNCHANGED peer /\
         (PersonStartsTurn \/ StartTurn \/ InputBoundary \/ TurnEnds \/
          (\E a \in Actions : Dispatch(a) \/ Promote(a) \/ Settle(a) \/ Recover(a)))
Serve(c) == \E m \in {n \in Mail : n.child = c} : Receive(m) \/ Refuse(m) \/ ReadReply(m)
Record(c) == \E m \in {n \in Mail : n.child = c} : Ack(m)
Pickup == \E s \in Nodes : Take(s)
Drains == \E m \in Results : Drain(m)
PeerNext ==
    \/ RootStop \/ Crash \/ Restart \/ Local \/ ReleaseHold \/ Pickup \/ Drains
    \/ \E c \in Children : Serve(c) \/ Record(c) \/ LoseAnswer(c)
    \/ \E c \in Producers : BeginTurn(c) \/ CloseTurn(c)
    \/ \E s \in Deletable : Delete(s)

\* Results need the parent's archive to settle or its import to seal. An archive
\* settles only after the parent's own calls have their answers.
\* The ordinary push to an importing child receives a definitive refusal.
PeerSpec == /\ PeerInit /\ [][PeerNext]_all /\ WF_all(Restart) /\ WF_all(ReleaseHold)
            /\ SF_all(Pickup) /\ SF_all(Drains) /\ \A c \in Children : SF_all(Serve(c)) /\ SF_all(Record(c))

Proof == /\ acked \subseteq outbox /\ acked \ goneAck \subseteq receipts
         /\ goneAck \subseteq {m \in acked \ receipts : Target(m) \in Gone}
         /\ receipts \subseteq outbox /\ outbox \subseteq Mail
         /\ kept \subseteq receipts \cap Results
         /\ (holding => history \cap Results = {})
         /\ rejected \subseteq (receipts \cap Initial)
         /\ rejected = (IF Mode = "import" THEN receipts \cap Initial ELSE {})
Causal == /\ \A m \in outbox \cap Stops :
               IF Parent(m.child) = 1 THEN m.event <= issued
               ELSE Stop(Parent(m.child),m.event) \in receipts
          /\ Focus = 0 \/ (stopAsked = (\E i \in 1..StopCount : Stop(Focus,i) \in receipts))
OnlyActivity == /\ completed \cap cancelled = {}
                /\ (outbox \cap Results) = {Result(c) : c \in completed}
                /\ (outbox \cap Activities) = {Activity(c) : c \in cancelled}
Once == ~repeated
PairOrder == ~reordered
OrdinaryInput == /\ history = ((receipts \ (rejected \cup kept)) \cap (Results \cup Initial))
                 /\ pending = history \ (taken \cup covered)
                 /\ taken \subseteq history /\ covered \subseteq history
PathGone(c) == (Gone \cap (IF Siblings THEN {c} ELSE 2..c)) # {}
EveryStop == \A i \in 1..StopCount : (issued >= i) ~> (\A c \in Children : PathGone(c) \/ Stop(c,i) \in receipts)
EveryResult == \A c \in Producers : (c \in completed) ~> (Parent(c) \in Gone \/ Result(c) \in history)
EveryActivity == \A c \in Producers : (c \in cancelled) ~> (Parent(c) \in Gone \/ Activity(c) \in receipts)
EveryAck == \A m \in Mail : (m \in outbox) ~> (m \in acked)
EveryWake == \A m \in Results \cup Initial : (m \in pending) ~> (Target(m) \in Gone \/ m \in taken \cup covered)
\* Expected counterexamples witness two outstanding reads and a deferred head.
OneSlot == Cardinality({c \in Children : reply[c] # none}) <= 1
NoDeferral == ~deferred
=============================================================================
