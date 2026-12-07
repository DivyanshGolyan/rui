---
name: verify-background-delivery
description: Model-check how a background Action's final Resolution becomes Session input (exactly once, stop wins including an attached parent's owed stop, promotion keeps its credit, waits bounded by deadlines). Use when a change touches action_control.choose, sourced_input Final.admit, SettleAttempt/RecoverUncertain/DecidePermission admission, the stop predicate sessionStopped in src/store/domain/action.zig, session_stop or session_stop_owed, or model_admission input selection.
---

# Verify background final delivery

A TLA+ model in `tests/formal/background_delivery/` checks every order of: a Turn dispatching a call, promotion to background, the call settling or timing out, Host death and indeterminate recovery, a user stop, an attached parent's stop arriving first as an owed stop and settling later, input boundaries and Turn starts, and a second foreground call waiting for a credit.

## The rules

| Rule | Plain words | Harm if broken |
| --- | --- | --- |
| `DeliveredAtMostOnce` | A background result reaches the Session at most once. | The model acts on one result twice. |
| `ResolvedOnce` | An Action resolves once, even across Host death. | Two contradictory results. |
| `StopWins` | No Turn takes a result that finished after the Session or its attached parent was asked to stop. | Model work after the person pressed stop. |
| `CreditsHeld` | Backgrounding keeps the call's own credit; never more credits held than exist. | Overcommitted Host. |
| `ClaimedOnce` | An app call is claimed by one claim at most. | Two apps run the same call. |
| `NoLiveCutOff` | The cut-off never ends a claim whose line is still open. | A working app's answer is thrown away. |
| `WaiterEventuallyRuns` | A foreground call waiting while background calls hold every credit eventually runs. | A stuck Session. Holds only because deadlines end every call. |

Delivery when due needs no rule of its own: in the code and the model, a background Resolution not stopped admits its input in the same transaction.

## Run it

`python3 tests/formal/check.py --trace` (Java 11+; the runner is described in the `verify-mysql-ownership` skill). `Pr1550.cfg` and `OwedStopChecked.cfg` both require `StopWins`; `AppCalls.cfg` adds an app call (offered, claimed by a line, answered, expired, cut off). `AdmitChecksOwed=TRUE` matches the shared stop predicate in `src/store/domain/action.zig`, used by final admission facts and model input selection. Read results with the pstack `/statechart` skill.

## Model steps and code

| Model action | Code |
| --- | --- |
| `Dispatch`, `WaiterRuns` | `src/store/domain/action.zig` `next_ready_action`, reading `capacity.hasCredit()` (a stop_action starts without credit) |
| `Promote` | `control.choose` in `src/store/domain/action_control.zig` (no capacity input) |
| `Settle`, `Recover` | `src/store/domain/action.zig` `SettleAttempt` (`settle_facts`) and `RecoverUncertain` (`uncertain_facts`), then `sourced_input.Final.admit`; the permission `deny` in `src/store/domain/command.zig` `DecidePermission` takes the same path |
| `UserStops`, `OwedStopSettles` | `src/store/domain/command.zig` `StopSession`, with `admission_cutoff` and `action_cutoff`; owed settlement sets `session_stop_owed.settled=1` |
| `ParentStops` | `src/store/domain/turn.zig` inserts `session_stop_owed` (settled=0) for attached children |
| `HandToServer`, `SettleHeld` | `src/store/domain/action_task.zig` `HandToServer` (handle + background in one transaction, custody ends); `src/server_mcp_tasks.zig` polls and settles without custody; `RecoverUncertain` skips Actions with an `action_task` row |
| `AppClaim`, `AppAnswer` | `src/store/domain/app_call.zig` `ClaimNext` (first claim wins, `action.ready_sql`); `src/server_replies.zig` answer route, `SettleAttempt` with the claimant handle |
| `AppExpire`, `CutOff`, `LineCloses` | `app_call.zig` `ExpireOne`; `src/execution_turn.zig` `cutOffClosedLines` running `RecoverUncertain` `.closed`; `src/line_intake.zig` `OpenLines` |
| `StartTurn`, `InputBoundary` | `src/store/domain/model_admission.zig` `queued_input_sql` |

Every Store write is one serialized transaction, so each model action is one transaction. Left out: several Sessions, MCP/Bash differences other than a server-held task, core tools (never Actions), the auto-background threshold (it calls the same promotion owner), and content.

## A violation

Replay it as a `src/store/tests/action.zig` test, one transaction per step. If the code cannot take a step, fix the model; otherwise report it with the path. Never weaken a rule to pass.
