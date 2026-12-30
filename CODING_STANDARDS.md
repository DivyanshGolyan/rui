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
  Pass values in or derive them. If you need to store new state, explain why neither works.
- **Growth.** For each list, queue, cache, read or loop the change adds: what makes it grow (chats, chat length, running time), what happens when it gets large, and the test that shows it.
- **Outcomes whole.** Each result type crossing a boundary and the one function that settles it on completion, cancel and departure; no field is dropped on the way.

When a review finding falls under one of these, the fix names it and corrects every site in the change before the next push.

## Review

[Review evidence](docs/agents/landing.md#review-evidence) says who reviews and when.
[Landing](docs/agents/landing.md#publish-and-merge) owns publication and merge order.
Reviewers apply the rules below and the [product tenets](docs/verification/gates.md#product-tenets).
A person's signoff does not gate landing a green change with a clean review ([Review evidence](docs/agents/landing.md#review-evidence)).

### Responding to findings

Check the finding against the approved design and the code that owns the behavior.
Fix the cause across the affected sites or record in the PR why the behavior should stay.

When a later review finds another case, compare it with the earlier one before editing.
Run `python3 tests/ci/pr_timeline.py --repeat-findings N` with your PR number in place of `N`.
It links the first two findings on each file, from posted reviews and inline threads, that refer to different commits.
Check for a shared cause even when paths differ. Read the reviews directly if the lookup fails.

If the cases share an assumption, name it and test it with a failing input and a nearby input that should still work.
For example, if collapsing a sidebar hides the selected chat, check which chat Enter opens after unpinning or refreshing the list too.
Prefer an existing owner such as a parser or state transition. If the assumption fails, redesign the rule there and verify both outcomes before the next push.
Handle independent findings separately.

### What to review

Review parity and failure paths as well as the diff.

- **Intent.** Read the PR Goal and linked issue before the diff; identify drift from the issue, a wrong approach to its goal, and symptom patches where redesign of an earlier finding fits.
- **Parity.** List what the change re-implements, replaces or drops: each sibling component, previous version and contract line it touches.
  Confirm each keeps its behavior.
  A second implementation of a behavior an existing component owns is a finding.
- **Discarded failures.** List every error a secondary path (after commit, on cancel or return, in a worker, during setup or teardown, a catch-all switch arm) discards, turns into `null` or treats as unreachable.
  Route each to the main path's failure boundary, or justify it beside the code.
- **In-flight effects.** Each effect the change emits has one record from emission to a definite answer.
  On every exit (return, error, cancel), the owner reports each still-open record to the caller's failure boundary.
  For grouped work, verify that a failed member still leaves every committed member's result observable by its caller.
- **Consumers.** When the change alters a shared value (a label, status text, column, step list, exit convention or file list), search for the old form. A test or fixture that restates it reads it from its owner instead; a consumer that cannot (a skill, helper script or document) changes in the same change.
- **Runnable instructions.** A command in a skill, doc or script runs as written on the platforms it names: required inputs are supplied, nothing depends on one machine's paths or permissions, and a step that needs a person (such as a hardware check at the Mac) says so.
- **Tests.** A change to production logic gets one owner test per promise at the lowest level that observes it, and the replaced legacy tests deleted. A new test that names no invariant, checks internals, waits on time or replays one bug is a finding.
  Drive the production code that makes the decision under test. A fixture that makes that decision itself is a finding.
  For example, a test of Host recovery can supply a failed provider reply and advance the clock, but it must not choose the retry or settle the attempt itself.
  Keep expected results independent. A reference implementation can predict the outcome, but cannot stand in for the code under test.
- **Design.** Check the change against the approved design, not only the issue derived from it.
  An edit to a contract document that makes it match the change's own code is a finding, and so is a "by design" that cites text the same change added.

Trace beyond changed lines to owning state/control flow and existing causes of workarounds.
Identify duplicated authority, scattered policy and dependencies on private representation, call order or cleanup details; connect findings to the change.
Justify affected state, layers, caches, queues and per-slot allocations by required behavior or demonstrated cost.

Validate findings against the contract and owner.
For each actionable finding, give code/location, scenario, consequence, correction, removable machinery, preserved guarantees and behavior/memory verification. **Simplify first:** lead the correction with the simpler design that removes the finding's whole class, such as removing a behavior the Goal can be met without, deleting a copy, deriving a fact instead of syncing it, or giving a rule one owner; offer the smallest complete patch only when no such design exists, and say why.
Simple means unbraided, as in Rich Hickey's "Simple Made Easy": independent concerns kept independent, whatever the line count.
Quantify relevant memory multipliers; distinguish estimates from measurements.
Prefer simplicity, explainability and memory efficiency over implementation speed.
Keep unrelated cleanup separate; exclude personal style, speculative extensibility and gate-enforced formatting.

## Comments

The code is the documentation. Say it with a name, a type, a test or a lint, not a comment.
`tests/ci/comments.py` refuses every comment except these.

1. **Directive.** A line a tool reads: a shebang on line 1; `// zig fmt: off` and `on`; `# noqa:` naming only style codes; `# shellcheck disable=` naming only style codes; `//go:build`, `//go:embed`, `//go:generate`; `// prettier-ignore`; `// @ts-expect-error` in a `clients/ts/test/*.test.ts` type test; a `# v1.2.3` tag after a pinned `uses:` in a workflow.
2. **npm API doc.** A `/** */` comment directly above an exported declaration in `clients/ts/src`, or above a member of one. `npm run check` in `clients/ts` places every `/** */` there with TypeScript's parser, so a constraint note in that directory uses `//`.
3. **Docstring that code needs.** A Python module docstring in a file that reads `__doc__`, and a docstring that is the only statement of its body.
4. **Constraint note.** A fact about something outside Rui that Rui cannot change and the code below must obey: an operating system, a protocol, a vendor service, a dependency, the Zig compiler or standard library. Its first line starts with the subject, then an optional qualifier (version, section, issue), then a colon and the fact. It is at most 4 lines.

   ```
   // Darwin: shutdown returns ENOTCONN after the peer has closed.
   // RFC 9113 §8.2.1: field names are lowercase, and nghttp2 enforces it.
   // MySQL 8.4.13 (#3264): the hash join returns wrong rows here; block_nested_loop=off avoids it.
   ```

   The subject comes from `SUBJECTS` in `tests/ci/comment_rule.py`, or is `RFC <number>`. A bare issue number or URL is not a subject, and a bare issue link does not pass alone. A new subject is a change to that list in its own PR.

A surprise in Rui's own code is not a constraint: rename, extract or retype until it is obvious, or pin it with a test.
Generated files are out of scope. A comment marker inside a string literal is data.

`tests/ci/comments.allow` lists the comments that predate this rule. It only shrinks: delete the comment or give it form 4, then run `python3 tests/ci/comments.py --update-allow`.
