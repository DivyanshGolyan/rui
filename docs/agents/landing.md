# Land a change

[AGENTS.md](../../AGENTS.md#authority) owns authorization and the [standing landing grant](../../AGENTS.md#landing).
[Landing cadence](../verification/release.md#landing-cadence) owns candidate admission, promotion, releases, strict paths and recovery.

## Publish and merge

Before publishing, establish or reuse the focused evidence in Evidence.
A PR body has Goal, Summary, Evidence and Merge danger sections; `pr_shape.py` checks only Goal and Summary.
The Summary lists every behavior change in the diff, small ones included, so the summary and the diff agree.
PRs changing `src/` follow [Shape before code](../../CODING_STANDARDS.md#shape-before-code); review checks the shape.
Every PR commit states its test commands and results.
Open every PR with `python3 tests/ci/open_pr.py open` (see its `--help`).
Codex reviews a draft only on request and a ready PR on each push.
Once Codex is clean on the published head, run `python3 tests/ci/open_pr.py ready`; selected CI then runs once on that head, and the PR merges when it is green.
Two PRs may open ready with `open_pr.py open --ready`, so CI runs beside review: a fix for a red `main`, and a PR other open PRs are waiting on.
After a push, a base change, a review finding or a Codex usage limit, follow [Review evidence](#review-evidence).
Performance changes include A/B numbers.

Screens show the PR head only, with no before capture (Divyansh, 2026-12-02). A UI PR names its states on one line, `Screens: state-a, state-b`, chosen from the [feature map](../../.claude/skills/verify-rui/features/README.md); `plan` refuses a UI PR without that line or `No screen change:`.
On every push of a ready PR, [the Screens workflow](../../.github/workflows/screens.yml) builds the head, captures those states beside the tests and publishes them; its comment reruns `admission` if `admission` finished first. Tests never wait for screens. `verify-rui frames` stays the way to look at a screen while working.
Admission accepts a sticky screens comment for the current head, or for an earlier head that the current one only extends with commits touching no `src/` file, so capture after the last Codex fix.
A change that provably draws nothing different may instead carry `No screen change: <nonempty reason>` on its own line.
Interaction changes show the sequence with a recording or labelled before/after screenshots, stating the source revision, terminal surface and limits, keeping raw capture provenance, and excluding secrets.
Show before/after PNGs to the requester in your conversation when possible; humans may instead upload `github.com/user-attachments` media.
A local path or CI artifact pointer alone does not meet the evidence requirement, and visual evidence does not replace behavior assertions or hosted acceptance.
Keep published commits unchanged so their CI evidence keeps its SHA.

Green means `admission` succeeded on the PR's current head; it need not rerun after `main` moves.
When `admission` fails, [Retry infrastructure failures](../../.github/workflows/infra-retry.yml) comments the errors; editing the PR body reruns `plan` and `admission` when only those failed ([Admission notice](../../.github/workflows/admission-notice.yml)).
The live main ruleset must keep matching [main-ruleset.json](../../.github/main-ruleset.json); no check compares them yet.
Follow [Review](../../CODING_STANDARDS.md#review) for Codex requests and findings.
Ship later fixes as follow-up PRs.

The admin bypass in [the main ruleset](../../.github/main-ruleset.json) is a last resort for changes on the critical path. Use it only when every red or missing check is a macOS job that GitHub never assigned a runner, every check that ran passed, and an infra-retry also failed to get a runner; state why in the merge commit or a PR comment.

Merge `origin/main` into a PR only when it conflicts with `main`. [Conflict alert](../../.github/workflows/conflict-alert.yml) cancels a PR's running checks when `main` moves it into conflict, and nothing reruns them until the merge push; after that merge, refresh local evidence and wait for the new head's CI, including its required all-unit compile.
A PR that merely trails `main` merges as it is.

## Review evidence

A clean review covers a change, not a directory. Changing what runs, what passes or what counts as evidence needs [fresh review](../../CODING_STANDARDS.md#review). A one-line test that accepts a new result changes what passes.

1. Start from the latest completed Codex summary for this PR. A receipt alone cannot clear findings. After pushing a fix, run `python3 tests/ci/open_pr.py resolve THREAD_ID…` from its published head for the threads it answered. For a ready PR into `main`, this wakes the merge workflow. Retry the same command after an interruption. If you resolve on GitHub instead, dispatch the workflow on `main` afterward.
2. Check the full change from the reviewed commit to the candidate with `python3 tests/ci/merge_review.py N` on a ready PR into `main`. The same head qualifies. A later head qualifies only if it descends from the reviewed commit, has the identical Git tree and shares its merge base with `main`. This proves history-only changes. Even a prose edit or an added test needs review while the checker cannot prove equivalence across different trees.
3. After a retarget (including GitHub moving a stacked PR to `main`) or a forced base update, post a new `@codex review` comment. The gate needs an unedited maintainer request after that event and before the bot’s answer. A late answer alone still leaves the old base in doubt.
4. If proof fails, request fresh review. If GitHub is unreadable, restore access and check again. A clean review still needs successful `admission` on the exact head, resolved threads and any [merged parents](#concurrent-prs).

**Codex usage limit.** Only a failed Codex summary for the reviewed commit and the bot’s usage-limit notice open this path. Get one stand-in review from GPT-6.3 Astra, in a fresh Rui Session that did not write the code. From a checkout of this repository:

```bash
echo 'Review PR #N. Follow .claude/agents/pr-reviewer.md.' | rui session start --model gpt-6.3-astra --label 'Review PR #N'
```

If Rui can't be reached, run that file as the Claude `pr-reviewer` agent instead. Post either verdict with `python3 tests/ci/open_pr.py review` (see `--help`). If it found issues, fix the class of each finding and post `open_pr.py review --reviewer MODEL --fixed` on the corrected head. The first verdict links the failed summary revision and notice. If the bot replaces its summary, the gate verifies the original in GitHub’s edit history. A clean verdict or correction marks the draft ready. Later pushes follow the same comparison above. If a push fails it after a clean verdict or correction, post `@codex review` again. Its new failed summary and limit notice open one fresh stand-in review of the new head.

[Merge reviewed PRs](../../.github/workflows/arm-reviewed.yml) checks ready owner PRs into `main` on review updates, completed checks and pushes to `main`. It asks GitHub to squash the verified SHA once. It disables an existing auto-merge request and stops that attempt. Dispatch the workflow to check again after a missed event or a read failure. For a manual merge, use `gh pr merge N --squash --match-head-commit SHA` with the full candidate SHA. These checks govern the workflow and [agent hook](../../.claude/hooks/review_before_merge.py). Direct merges on GitHub, including the [manual macOS exception](#publish-and-merge), and generated PRs are outside this automation.

## Concurrent PRs

Before splitting work across lanes and again before opening a PR, compare its changed files with open PRs, including PRs opened since work began.
`open_pr.py open` does this on the committed branch; pass `--base PARENT` for a stacked PR.
The overlap check ([pr_overlap.py](../../tests/ci/pr_overlap.py)) also flags open PRs that use a top-level or public Zig or Python name the branch renames or removes.
It misses other semantic dependencies, files GitHub shows no patch for, and PRs opened afterward; git can also merge edits to one file cleanly while one removes a name the other uses.

A change that renames, removes or changes the signature of a name other files use lands only when no open PR uses it, or after it fixes those PRs too.
Run `python3 tests/ci/pr_overlap.py` again and search open PRs' diffs for each changed signature, since it does not detect signature changes.
Fix each dependent PR on its branch, with its owner's lane told, or wait until it lands.
PRs sharing source, API or operational ownership stack on that dependency, including across lanes.
Documentation-only overlap needs no stacking when the owners compare the changed sections, confirm there is no semantic dependency or contradictory contract, and record that comparison before publication and merge.
Keep sole-writer worktrees and actual source/API dependency order; a textual non-conflict does not establish semantic independence.
Land a stack in order; only its front PR takes `origin/main`. When a PR lands, GitHub deletes its branch and retargets the next PR to `main`.
Before landing the child, check that its head includes each merged parent’s final head (`git merge-base --is-ancestor PARENT_HEAD CHILD_HEAD`). Otherwise merge the missing head into it, or `origin/main` on a conflict, and wait for the new head’s CI. A squash gives `main` new commits, so a clean merge can still undo a parent’s last fix.
After retargeting, follow [Review evidence](#review-evidence). Green admission on the same head still counts.

## CI failures

Diagnose failures through [rui-ci-triage](../../.claude/skills/rui-ci-triage/SKILL.md) and follow Evidence for reruns, strict-path holds and failure retention.
The pre-push hook re-runs the last CI red as described in local feedback evidence, except a red that is a Zig build, which PR CI re-runs (`prepush.py --full` runs it locally). Checks get stricter by tier: pre-push compiles no Zig, PR CI runs the selected suites, Promote runs everything.
A red whose failing file or fixture is outside the PR's diff is first reproduced on `main`; when `main` itself is red, it gets one fix owner, and the PR's owner is not asked to fix it.

`main` is red while an open `main-red` issue says so. PR CI runs as usual while it is red: a PR that a red target fails reads that issue rather than fixing it.
PRs run a fast tier, so a break can reach `main`; [scheduled promotion](../verification/release.md#scheduled-promotion) finds it and files one `main-red` issue per cause.
The thread that authored the named commit's PR owns the fix and starts it promptly: a fix-forward PR with `Fixes #N`, or a pure revert of that one PR. Both follow [Review evidence](#review-evidence).
The owner writes `Owner: <thread title>` on the issue when it starts, so no other thread assumes the red is unowned.
`open_pr.py open` refuses a second fix for a red another open PR claims (a `Fix main` title, or `Fixes #N` for an open `main-red` issue) until that PR has gone 30 minutes without an update; review or help the first fix instead, or pass `--separate-red REASON` for a different red.
If that thread has ended, or the issue is bot-filed, the coordinating agent hands it to the thread that owns the failing fixture.
A verdict that the red did not reproduce at HEAD, or already failed at the batch's base, names no commit; triage it as below.
A red counts as fixed only when a commit between the red and a later green changed its failing fixture or owner.
For a recurring fixture-and-assertion signature on SHAs that did not touch its code, update or file one issue for that signature and own the race fix. Preserve the assertion's strength.
The fixing commit says `Fixes #N`, and a recurrence reopens the issue.

Before opening a fix, search open CI issues for the touched fixture and include `Fixes #N` for each issue it fixes. Issues record defects; they do not form a separate publication gate.
When a `ci-red` issue closes, give it exactly one cause label: `cause:real` when the fix changed product behavior, else `cause:compile`, `cause:stale`, `cause:fixture`, `cause:flake`, `cause:policy` or `cause:infra`. A reopened issue keeps its label; change it if the next fix finds another cause.
[tp_rate.py](../../tests/ci/tp_rate.py) reports the weekly share of real bugs among closed `ci-red` issues.

## Promote

Promotion publishes a release and advances `stable`; merging never does. [Scheduled promotion](../verification/release.md#scheduled-promotion) publishes green `main` on its own.
Dispatch a promotion by hand without asking once the merged batch holds a fix users are waiting for and the next tick is too late: `gh workflow run promote.yml --ref main`, or `-f sha=qualified` for the newest green commit while main HEAD is red.
Whoever dispatches a promotion watches it to the end and reports the result unprompted. A failed step means the promotion is red; report it at once, since its suspects are in the run's log.
Fix forward through an ordinary PR, then promote again.
A Promote run whose only failure is its `Fail a scheduled run whose main HEAD is red` step is a reminder, not a new red: triage the run its error names, file nothing, and leave it out of green-rate counts.
Recover a red Release as [Release publication](../verification/release.md#release-publication) says.
