# Rui coding standards

## Shape before code

Before writing code for a change to `src/`, show the changed structure in a fenced diagram, diff-sketch or tree in the PR's `## Summary`.
The plan checks for a nonempty closed sketch in Summary; review answers the applicable questions below, not a repeated section template:

- **Values in.** The value each user action or worker result arrives as.
  An input carries what the user saw (the drawn row, list or frame), never state re-read later.
- **Who decides.** The core `step` or transition function that makes each decision; shell code only applies the effects it returns.
- **Owner reused.** For each behavior that already exists (joining a reader, reporting a failure, editor recovery, a choice), the function the change calls.
  A second path doing an existing job is a finding.
- **Facts derived.** For each new flag, marker or counter, the committed fact it is derived from instead.
- **Outcomes whole.** Each result type crossing a boundary and the one function that settles it on completion, cancel and departure; no field is dropped on the way.

When a review finding falls under one of these, the fix names it and corrects every site in the change before the next push.

## Review

Codex is the code review; request `@codex review for duplicated authority and braided concerns, and against the PR's Summary shape and against the linked issue's goal; group symptoms by owner` when production or operational changes invalidate the previous review.
[Landing](docs/agents/landing.md#publish-and-merge) owns draft-first publication, clean review evidence and its reuse exceptions.
The [Code Review Rules](AGENTS.md#code-review-rules) own how it groups and orders its findings; the rules it applies stay here.
The author's own reviews are design reviews of the approved design, and a redesign when fixes keep producing new findings.
Reviewers apply the rules below and the [product tenets](docs/verification/gates.md#product-tenets).
The author fixes each finding at its class, or records in the PR why it stays.
A person's signoff does not gate landing a green change with a clean review ([Landing](AGENTS.md#landing), [Review evidence](docs/agents/landing.md#review-evidence)).

Review parity and failure paths as well as the diff:

- **Intent.** Read the PR Goal and linked issue before the diff; identify drift from the issue, a wrong approach to its goal, and symptom patches where redesign of an earlier finding fits.
- **Parity.** List what the change re-implements, replaces or drops: each sibling component, previous version and contract line it touches.
  Confirm each keeps its behavior.
  A second implementation of a behavior an existing component owns is a finding.
- **Discarded failures.** List every error a secondary path (after commit, on cancel or return, in a worker, during setup or teardown, a catch-all switch arm) discards, turns into `null` or treats as unreachable.
  Route each to the main path's failure boundary, or justify it beside the code.
- **In-flight effects.** Each effect the change emits has one record from emission to a definite answer.
  On every exit (return, error, cancel), the owner reports each still-open record to the caller's failure boundary.
- **Consumers.** When the change alters a shared value (a label, status text, column, step list, exit convention or file list), search for the old form. A test or fixture that restates it reads it from its owner instead; a consumer that cannot (a skill, helper script or document) changes in the same change.
- **Runnable instructions.** A command in a skill, doc or script runs as written on the platforms it names: required inputs are supplied, nothing depends on one machine's paths or permissions, and a step that needs a person (such as a hardware check at the Mac) says so.
- **Tests.** A change to production logic gets one owner test per promise at the lowest level that observes it, and the replaced legacy tests deleted. A new test that names no invariant, checks internals, waits on time or replays one bug is a finding.
- **Design.** Check the change against the approved design, not only the issue derived from it.
  An edit to a contract document that makes it match the change's own code is a finding, and so is a "by design" that cites text the same change added.

Trace beyond changed lines to owning state/control flow and existing causes of workarounds.
Identify duplicated authority, scattered policy and dependencies on private representation, call order or cleanup details; connect findings to the change.
Justify affected state, layers, caches, queues and per-slot allocations by required behavior or demonstrated cost.

Validate findings against the contract and owner.
For each actionable finding, give code/location, scenario, consequence, correction, removable machinery, preserved guarantees and behavior/memory verification. **Simplify first:** lead the correction with the simpler design that removes the finding's whole class, such as deleting a copy, deriving a fact instead of syncing it, or giving a rule one owner; offer the smallest complete patch only when no such design exists, and say why.
Simple means unbraided, as in Rich Hickey's "Simple Made Easy": independent concerns kept independent, whatever the line count.
Quantify relevant memory multipliers; distinguish estimates from measurements.
Prefer simplicity, explainability and memory efficiency over implementation speed.
Keep unrelated cleanup separate; exclude personal style, speculative extensibility and gate-enforced formatting.
