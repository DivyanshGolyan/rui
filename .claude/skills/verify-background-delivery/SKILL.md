---
name: verify-background-delivery
description: Check final Action input, credit, Stop receipt, outbox propagation and replay when changing action_control, sourced_input, StopSession, admission or peer delivery.
---

# Verify background final delivery

`tests/formal/background_delivery/BackgroundDelivery.tla` models local Actions. `SessionDelivery.tla` composes it with the peer protocol. Interleave dispatch, settlement, Host death, Stop receipt and replay. In the peer cases an incoming Stop takes effect when the receiving Session commits it.

## The rules

| Rule | Plain words | Harm if broken |
| --- | --- | --- |
| `DeliveredAtMostOnce` | A background result reaches the Session at most once. | The model acts on one result twice. |
| `ResolvedOnce` | An Action resolves once, even across Host death. | Two contradictory results. |
| `StopWins` | No Turn takes a result that finished after a local Stop covered its Action. | Model work after the person pressed stop. |
| `CreditsHeld` | Backgrounding keeps the call's own credit; never more credits held than exist. | Overcommitted Host. |
| `ClaimedOnce` | Each offer of an app call is claimed at most once. A call whose claimant is lost is offered again only if its tool is `replay: safe`, and only up to its restart limit. | Two apps run a call that is not safe to repeat. |
| `NoLiveCutOff` | The cut-off never ends a claim whose line is still open. | A working app's answer is thrown away. |
| `WaiterEventuallyRuns` | A foreground call waiting while background calls hold every credit eventually runs. | A stuck Session. Holds only because deadlines end every call. |

The local final Resolution and its admission share one transaction. Peer work takes separate commits. `EveryStop` checks surviving paths, `EveryResult` and `EveryActivity` check the two possible child closures, and `EveryAck` and `EveryWake` check recording the answer and taking or cutting off input. These checks assume fair service per edge and restart. A result for a parent that is archiving or importing waits without a receipt until that finishes, then wakes the parent and restores it if archived. The exception is an archiving parent whose own peer call still waits for an answer: it takes the result into custody and applies it later, because its archive cannot finish without that answer. A cancellation that only confirms the parent's command publishes Activity alone. `Import` also models an ordinary message to an importing child, which is refused for good.

## Run it

Run `python3 tests/formal/check.py --trace` with Java 11 or later. `Pr1550.cfg` and `AppCalls.cfg` check local delivery; `AppCalls.cfg` includes a safe app call offered again, and `UnsafeApp.cfg` an unsafe one that must not be. `Local.cfg` exercises a remote Stop against a running Action. `Relay`, `Siblings`, `Twice`, `Close`, `Orphan`, `Import` and `Archive` cover propagation, deletion, refusal, ordering and recovery; `Archive` also covers a result taken into custody.

## Model steps and code

| Model action | Code |
| --- | --- |
| `Dispatch`, `WaiterRuns` | `src/store/domain/action.zig` `next_ready_action`, reading `capacity.hasCredit()` (a stop_action starts without credit) |
| `Promote` | `choose` in `src/action_control.zig`, called from `src/store/domain/action_control.zig` (no capacity input) |
| `Settle`, `Recover` | `src/store/domain/action.zig` `SettleAttempt` and `RecoverUncertain`, then `sourced_input.Final.admit`; the permission `deny` in `src/store/domain/command.zig` `DecidePermission` takes the same path. `RecoverUncertain` offers a safe app call again instead of settling it when `app_call.decide` says so |
| `RootStop`, `Receive` | `command.zig` selects the receiving Turn and cutoffs, then enqueues one message per direct attachment. |
| `CloseTurn`, `StopEffect`, `OtherEffect` | `turn.queueCloseOr` closes the Turn and `command.endingPayload` separates news from confirmation. On the receiving side, `src/store/domain/mail.zig` `Receive` commits one message: a Stop selects its Turn through `StopSession.select`, and an ending goes through `command.zig` `ReceiveResult` (called from `src/store/domain/tree_mail.zig` `Hook.stage`), which records Activity and any new input together |
| `Refuse`, `ReleaseHold` | `message_admission.reach` says whether the target can take the message. `ReceiveResult` leaves a result for an archiving or importing parent without a receipt, so it is sent again; `MessageDelivery` answers a message with a refusal that is final |
| `Keeps`, `Drain` | `ReceiveResult` keeps the result in `pending_child_result` when the archiving parent has a peer call claimed, or when an earlier result is still kept. `tree_mail.DiscoverHeld` and `tree_mail.Drain` apply it later |
| `ReadReply`, `AnswerPush`, `Ack` | The receipt is `session_received.through_id`, written with the message's effect. `src/store/session_mail.zig` `decide` tells a repeat from a new message. `src/store/mail_round.zig` proves the receiving write durable, and only then `mail.Forget` marks the message delivered on the sender's side |
| `HandToServer`, `SettleHeld` | `src/store/domain/action_task.zig` `HandToServer` (handle + background in one transaction, custody ends); `src/server_mcp_tasks.zig` polls and settles without custody; `RecoverUncertain` skips Actions whose `task_handed_at` is set |
| `AppClaim`, `AppAnswer` | `src/store/domain/app_call_steps.zig` `ClaimNext` (first claim wins, `action.ready_sql`); `src/server_replies.zig` answer route, `SettleAttempt` with the claimant handle |
| `AppExpire`, `CutOff`, `LineCloses` | `app_call_steps.zig` `ExpireOne`; `src/server_execution.zig` `ActionTimers.cutOff` running `RecoverUncertain` `.closed` through its connection's unit, which may offer a safe call again; `src/line_intake.zig` `OpenLines` |
| `StartTurn`, `InputBoundary` | `src/store/domain/model_admission.zig` `queued_input_sql` |

The small cases have fixed links and disposable reply slots. They omit content, engine behavior, creation, approvals and dynamic membership.

## A violation

Replay it as a test in `src/store/tests/action.zig`, or `src/store/tests/mail.zig` for a peer case, one transaction per step. If the code cannot take a step, fix the model; otherwise report it with the path. Never weaken a rule to pass.
