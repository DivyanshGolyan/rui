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
| `ClaimedOnce` | An app call is claimed by one claim at most. | Two apps run the same call. |
| `NoLiveCutOff` | The cut-off never ends a claim whose line is still open. | A working app's answer is thrown away. |
| `WaiterEventuallyRuns` | A foreground call waiting while background calls hold every credit eventually runs. | A stuck Session. Holds only because deadlines end every call. |

The local final Resolution and its admission share one transaction. Peer work takes separate commits. `EveryStop` checks surviving paths, `EveryResult` and `EveryActivity` check the two possible child closures, and `EveryAck` and `EveryWake` check recording the answer and taking or cutting off input. These checks assume fair service per edge and restart. A waiting result also needs the parent’s archive or import to finish. The result then wakes the parent and restores it if archived. A cancellation that only confirms the parent’s command publishes Activity alone. `Import` also models a future ordinary message to an importing child that receives a definitive refusal.

## Run it

Run `python3 tests/formal/check.py --trace` with Java 11 or later. `Pr1550.cfg` and `AppCalls.cfg` check local delivery. `Local.cfg` exercises a remote Stop against a running Action. `Relay`, `Siblings`, `Twice`, `Close`, `Orphan`, `Import` and `Archive` cover propagation, deletion, refusal, ordering and recovery.

## Model steps and code

| Model action | Code |
| --- | --- |
| `Dispatch`, `WaiterRuns` | `src/store/domain/action.zig` `next_ready_action`, reading `capacity.hasCredit()` (a stop_action starts without credit) |
| `Promote` | `control.choose` in `src/store/domain/action_control.zig` (no capacity input) |
| `Settle`, `Recover` | `src/store/domain/action.zig` `SettleAttempt` (`settle_facts`) and `RecoverUncertain` (`uncertain_actions`), then `sourced_input.Final.admit`; the permission `deny` in `src/store/domain/command.zig` `DecidePermission` takes the same path |
| `RootStop`, `Receive` | `command.zig` selects the receiving Turn and cutoffs, then enqueues one message per direct attachment. |
| `CloseTurn`, `StopEffect`, `OtherEffect` | `turn.queueCloseOr` publishes the ending. `command.endingPayload` distinguishes news from confirmation. `DeliverChildEnding` records Activity, any new input and the onward publication together. |
| `Refuse`, `ReleaseHold` | `message_admission.reach` defers a result during archive or import. `DeliverChildEnding` leaves the receipt unwritten until a later attempt succeeds. |
| `ReadReply`, `Ack` | `AcknowledgeDelivery.readReceipt` reads the committed receipt. `AcknowledgeDelivery` records the answer in a sender write. |
| `HandToServer`, `SettleHeld` | `src/store/domain/action_task.zig` `HandToServer` (handle + background in one transaction, custody ends); `src/server_mcp_tasks.zig` polls and settles without custody; `RecoverUncertain` skips Actions with an `action_task` row |
| `AppClaim`, `AppAnswer` | `src/store/domain/app_call.zig` `ClaimNext` (first claim wins, `action.ready_sql`); `src/server_replies.zig` answer route, `SettleAttempt` with the claimant handle |
| `AppExpire`, `CutOff`, `LineCloses` | `app_call.zig` `ExpireOne`; `src/execution_turn.zig` `cutOffClosedLines` running `RecoverUncertain` `.closed`; `src/line_intake.zig` `OpenLines` |
| `StartTurn`, `InputBoundary` | `src/store/domain/model_admission.zig` `queued_input_sql` |

The small cases have fixed links and disposable reply slots. They omit content, engine behavior, creation and dynamic membership.

## A violation

Replay it as a `src/store/tests/action.zig` test, one transaction per step. If the code cannot take a step, fix the model; otherwise report it with the path. Never weaken a rule to pass.
