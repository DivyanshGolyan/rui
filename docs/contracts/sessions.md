# Session stops and outcomes

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Session provenance

A Session's nullable `creator` is the Session named by validated creation `parent` input, else the Session that sent its first admitted Message through `message_agent`, whether the Session was created empty or by that call (Divyansh, 2026-11-20).
A first Message from a person or script, including `rui session send` or `rui session start` run from a Session's Bash, leaves it null, and later Messages never set it.
The Store saves it once as `session.creator_ref`, for attached and detached Sessions alike, and replay and later configuration preserve it; a sender creator brings no lifecycle parent.
Labels, shared Workspaces and peer Messages after the first never establish a creator.

Creator is provenance; `session.parent_ref` is lifecycle attachment.
Only attachment controls parent-caused stops, child-ending Messages and ancestor Activity forwarding; a creator alone grants none of them ([Agent identity and peer composition](model-io.md#agent-identity-and-peer-composition) owns those rules).
[Store format and upgrades](store.md#store-format-and-upgrades) owns migration: existing parent links give a known creator, and format 88 applies the first-Message sender rule to earlier Sessions.
[Session listing](cli.md#session-listing) and [public Session activity](inspection.md#public-session-activity) expose this fact.

### App lane

A Session's `app_lane` names the lane root whose app tool declaration it runs on; a Session with no parent is its own root, and a root with no declaration, or one whose row is gone, offers no app tools.
Only a lane root declares app tools: `appTools` on a child is refused `app_tools_on_child`.
Every Session in one tree shares its root's lane, attached or detached.
The Store saves the lane at creation and never updates it, so configuring a child or replaying its creation leaves it unchanged.
`session.app_tool_set_id` is the content-addressed set a lane root declares; NULL means none.
[Store format and upgrades](store.md#store-format-and-upgrades) owns the migration step that adds the columns.

### Stops and terminal outcomes

#### Stopping selected work

A **Session stop** selects current work once; its saved selection prevents that work from advancing but does not close the reusable Session.
It binds the key, Session, active Turn (if any), queued admission cutoff, Action cutoff and answer with stop authority, and excludes unselected input through the cutoff, including between failure and successor admission. Input after the cutoff and earlier committed results are unaffected.

Acknowledgment confirms the saved intent and selection, not that the work has finished.
Completion is the selected Turn's terminal outcome with atomic occupancy release, plus each selected Action's terminal outcome through the Action cutoff; with neither, the queued-input exclusion commit completes the stop.
An accepted background receipt remains the original Tool Result; stop waits for the Action's sole Resolution without replacing it.
Completion proves neither remote provider termination nor the end of billing, and is not safe resource release: model transport may still retain custody for local cleanup.

Matching retries recover the original selection and answer, including idle stops; a fresh stop needs a fresh key.
Concurrent use of one Session by retrying callers is outside expected usage.
`rui session stop --all` sends one ordinary stop with its own key for each Session the overview's Ctrl-X could stop; it adds no cross-Session authority, and a Session that starts work after its listing page is read is not stopped.

#### Pinning a Session

Pinning is shared organization for one Store, independent of configuration, work and model Messages.
Its desired state is explicit, so repeating pin with a fresh key is an accepted no-op that keeps the first pin order and repeating unpin is harmless; unpin then pin gives the newest order.
An unknown Session rejects either value; pinning an archiving or archived Session rejects, while unpinning an archived one is accepted.
Replay classifies the saved key and semantic digest before current state and returns the historical answer, never applying an old pin after unpin or archive; reusing a key for another target or value conflicts.

Pinned rows appear once below New Session, newest pin first, and activity never reorders them; `overview_view` owns the one order, and the client keeps no optimistic pin state or second comparator.
The row gesture sends the desired value captured in the drawn frame and never opens the row or moves focus, selection or draft. There is no pin marker or menu.
Admitting archive intent clears the pin in the same transaction, even while its stop is pending; restore and Message-unarchive never resurrect it, and ordinary stop never clears it.
Parents and children organize independently.

#### Archiving a Session

Archive organization is independent of derived work state: the archive intent points to an ordinary durable Session stop, so an incomplete stop derives `archiving` and a completed one `archived` (`active` means unarchived, not necessarily running). There is no archive worker or recovery queue.
A request atomically saves intent, clears the pin and selects current work for stop, with the stop's usual guarantee; the Session stays in the unarchived view while pending, and Host restart retains intent and stop.

A new Message during `archiving` rejects `session_archiving`; one to an `archived` Session clears the intent in the same admission transaction.
Restore (`archived:false`) changes organization only, never starts work, and during `archiving` rejects `archive_pending`.
Replay never restores an old archive intent.
Archive preserves settings, Conversation, results, files and child organization.
Archive freezes suppression of undelivered child endings, and child closures keep it while the parent is archived; a stop records whether it discharged a parent-caused obligation, whoever chose its key.
These facts keep old child results from waking a restored parent without dropping their forwarded history; genuinely fresh work after restore can still notify it.

#### Interrupting one model operation

An exact **Model Interruption** targets one unresolved model Operation, validates owner, parentage and applicability, and commits an `Interrupted` Resolution with exact target and provenance.
It does not stop the Session or choose its next Operation: continue only for independently admitted applicable messages, else derive a cancelled Turn outcome.
Actions have no interruption command; Session stop interrupts unresolved model work with causal stop provenance.
Neither path accepts partial or late continuation or retries interrupted work.

Persist an accepted stop as its key, Session, optional selected Turn and admission cutoff, and derive excluded messages from them.
Persist every exact-interruption target, rejected ones included, as Session, Turn and Operation under its command.
An interrupted model Operation carries the causing command key if and only if its Resolution is `Interrupted`.
Do not add a selected Operation or completion flag to a stop, a stop identifier, a second Turn-outcome identity, per-message stop flags, or a uniqueness constraint that would stop independent stops selecting the same Turn.

Stop resolves unattempted Actions without execution; active Bash gets best-effort process-group interruption.
Edit can stop without changes before mutation; afterward Rui retains custody for safe execution, observation and cleanup, with no rollback promise.
Lost custody yields an indeterminate result.
Every accepted Tool Call still has one terminal outcome from which core derives its call-ordered result.
Pending messages and permissions selected by stop become inapplicable through those facts, not per-item flags.

#### Failing and continuing a Turn

A definitive inability to continue fails a Turn only after no unresolved Operation or effect, actionable permission or missing terminal outcome can change its meaning.
Unselected queued messages neither prevent failure nor inherit its outcome.
Failure atomically saves the unique typed outcome for the selected messages and releases occupancy, with no earlier failure-intent stage; an Operation-caused failure references the resolved Operation instead of copying evidence.
Tool errors, retryable failures, recoverable overflow and direct interruption do not fail the Turn automatically.

After release, the [queue invariant](conversation.md#conversation-entries-and-pending-messages) drives a successor from any eligible pending input in admission order, with no extra submission or public resume call; with none, failure starts no work, and new input joins the same queue.
Untouched queued messages receive the outcome of the Turn that later takes them.
Continuation retains saved conversation without reprojecting messages or automatically replaying failed or uncertain effects.
Required missing, corrupt or incompatible continuation must be repaired before work proceeds; new input cannot bypass validation.

#### Reading message applicability

Applied means entry into model context, not provider consumption; unapplied content and reason stay inspectable.
Established bindings and exclusions are final, and untouched admissions stay pending across another Turn's failure.
A command fixed to the old Turn rejects.
Crash alone is neither failure nor cancellation: reopening invents no terminal outcome.

#### Example: pending input after failure or stop

B admitted while A runs stays queued if A fails before selecting it, is failed with the Turn that selected it (never requeued), or is cancelled and never revives if stop excluded it first. Retrying B's key never adds another B.

## Required evidence

### Provenance reads

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Creator provenance](#session-provenance) on listing and Activity | `protocol_reply.zig` `Session list facts own complete rows and render semantic output after scratch reuse`; `activity_golden_tests.zig` `activity golden every kind`; `clients/ts/test/unit.test.ts` `session summaries preserve independent creator and parent references and nulls`; `creator_tests.zig`; `sqlite_tests/migration.zig` `schema 88 creator migration names the Session that sent each Session's first Message` | Listing and Activity checks cover public values and decoding only; persistence and backfill are the last two |

### Durable controls

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| [Control replay and conflicts](admission.md#recovering-a-submission-after-a-lost-reply) | `'exact model interruption'`, `'idle Session stop'`, `'controls remove scheduled retries'`, `'allow once survives'`, `'model revisions'` | Reopen is not crash recovery |
| Native control replay | `control_integration.py`, `bash_integration.py`, `admission_integration.sh` | None |

### Control races and acknowledgement

| Contract | Canonical checks | Limits and exceptions |
| --- | --- | --- |
| Gated race ordering | `control_integration.py`, `human_cli_integration.py` `incomplete_input_case`, `dispatch_integration.py` | A first-call full-drain mutant must fail the unresolved-sentinel assertion. Pasted typeahead before readiness must not approve an Action |
| First committed control wins; [hint grants no authority](inspection.md#live-control-notification) | `prove_pre_handoff_stop`, `prove_sealed_interruption_and_cleanup`, `'without a control hint'` | Not remote termination. Omitting `finishCustodyNow` on the superseded branch must fail the zero-custody deadline; no automated mutation located |
| Release within eight seconds | `HostDiagnostics.wait_model_cleanup`, `wait_for_execution_release`, `host_process_test.py` | Not an idle-population census; no native macOS coverage |
| [Stop excludes selected prefix](#stopping-selected-work) | `'Session stop freezes'` | Successor-selection race: none located |
