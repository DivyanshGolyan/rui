# Landing and release evidence

## Landing cadence

`main` is the integration branch; `stable` and the latest release are what users run.
Main requires pull requests and the `admission` check, with only the admin pull-request bypass ([enforced by test_admission.py](../../tests/ci/test_admission.py)). It does not require an up-to-date base. Squash merges under linear history.
A PR's checks qualify its merge with the base they ran on, so a green PR merges without rerunning after `main` moves. Nothing runs on `main` per merge.
Breaks the PR tier misses, including two PRs that pass alone but break `main` together, are caught by [scheduled promotion](#scheduled-promotion) within one three-hour tick, which publishes nothing while HEAD is red.
The owner accepted on 18 Nov 2026 that the fast PR tier lets more breaks reach `main`, found there within hours.
A Store schema edit compiles every unit partition on the PR tier ([enforced by test_ci_plan.py](../../tests/ci/test_ci_plan.py)).

[ci_plan.py](../../tests/ci/ci_plan.py) keeps native macOS, `typecheck-macos`, the previous-release upgrade, renderer contracts, the cache-execution proof and the Linux-memory checks out of the PR tier and runs them at promotion. The owner accepted on 18 Nov 2026 that a defect only those checks catch surfaces at promotion rather than on the PR; over five measured days they took about 48% of PR runner-minutes. Scheduled promotion applies the same selection to each batch since `stable`.

The [previous installed-release upgrade](../../.github/workflows/previous-release-upgrade.yml) runs on both systems in every promotion. Its fixture is a pinned v0.88.0 Host on wire 22, so the check also gates observation of a Host on another wire. Fixtures with unconfirmed release stay private on the runner at the path the job log records.

For a Store format change, run `python3 tests/ci/schema_number.py --check` and `python3 tests/ci/schema_rules.py check`, exercise the affected migrations with `-Dtest-filter`, and confirm the new step fails when its statements are removed. Existing main digest rows and steps stay unchanged. A skipped MySQL witness is not proof; run it against a configured server.

The documentation lane skips heavyweight policy, product builds and suites.
Reference and consistency checks remain reviewed evidence, not automated link validation.
Local `prepush.py` gives cheap feedback only; [landing](../agents/landing.md#publish-and-merge) keeps current-candidate admission and clean Codex evidence as the merge gates.
Correctness failures are fixed on the PR before it reaches `main`.

### Scheduled promotion

[Promote](../../.github/workflows/promote.yml) runs every three hours and promotes main HEAD. GitHub's scheduler is best effort and drops slots; a watcher outside GitHub dispatches a missed one with `gh workflow run promote.yml --ref main -f slot=true`. A `slot` dispatch counts as scheduled and takes no `sha`. The batch job's `scheduled` output alone decides whether a run is scheduled.

The batch runs from `stable`, so a failing step's suspects are the commits since the last release.
A HEAD with a red `main-qualified` record is not requalified; its scheduled run fails naming the red run. The way out is a fix merged to `main`, or, for a flake or infrastructure red, `gh run rerun <id> --failed` on that run, which rewrites the record.
Otherwise HEAD is qualified or its green record is published, and a green HEAD that `main` has moved past since the last release becomes a release without anyone dispatching it.

Set the repository variable `SCHEDULED_RELEASES` to `paused` (`gh variable set SCHEDULED_RELEASES --body paused`) to hold scheduled publication; scheduled runs still qualify HEAD. Deleting the variable resumes it.
Every run records HEAD's verdict as the `main-qualified` commit status. [main_qualified.py](../../tests/ci/main_qualified.py) alone writes or reads it.
Runs never overlap. GitHub keeps one waiting run per group, so a newer tick or dispatch replaces a waiting one. A scheduled tick that replaces a waiting dispatch promotes main HEAD; dispatch again after the running promotion when the replaced one named a `sha`.

### Promote

[Promote](../../.github/workflows/promote.yml) is the only path to a release. It starts on the [schedule](#scheduled-promotion) for main HEAD, or by hand: `gh workflow run promote.yml --ref main`.
`-f sha=<commit>` names a first-parent `main` commit after `stable`; `-f sha=qualified` names the newest one with a green record. A green record whose run still holds the release archives publishes at once, with no qualification. A red record refuses the promotion: fix forward and promote a later commit, or promote an earlier green one. Otherwise only main HEAD can be promoted; it is qualified and its verdict recorded.
Promote is the sole caller of [qualification-tier.yml](../../.github/workflows/qualification-tier.yml), the one owner of the tier and its verdict. Promote publishes after it.

Suspects rank the batch's commits for a failing step without replaying anything. A suspect is a candidate, never a verdict.
A manual bisect (`bisect-step` and a range on Promote) replays one named build-target step by binary search over the batch's first-parent commits, within a 90-minute budget. A script step such as `pty` has no build target and is refused.

Each new promotion-red issue carries an `escape:<class>` label saying why the PR tier did not catch the failure. The label is the record, so relabelling changes what recurrences show. The classes are defined in [report_issue.py](../../tests/ci/report_issue.py).
A new issue of a class a selection rule can fix repeats when an issue with the same label was filed within 14 days; the filer then comments on it and adds `escape-repeat`, which asks for a narrow `select_tests` rule.

A red promotion publishes nothing and leaves `stable` where it is; fix forward on `main` through ordinary PRs and promote again. A suspect list never turns a promotion green, and a promotion never merges or reverts.

The owner accepted on 18 Nov 2026 that the release build runs before qualification decides, so a release-only failure in the tested executable is named by its suspects. A failed release build fails the promotion.
Only when every tier passes does Promote call [Release](../../.github/workflows/release.yml) with the qualified SHA, the planned version and the run holding the archives. Release publishes them and never rebuilds.
Promote when something users need has landed; with a green record that takes minutes.

No completion callback or global open-issue hold owns `stable`.
[Scheduled promotion](#scheduled-promotion) is the only scheduled CI workflow and the only automatic trigger of a release. Manual qualification and resource campaigns are diagnostics, not a second release authority.
Record recurring failures by fixture and assertion, keep their counterexamples, and close them through the fixing commit. An unrelated open issue does not freeze publication of qualified main commits.
Report native architecture, skips and unrun cases; cross-compilation and skips are not native passes.
Keep cleanup and resource bounds, and do not retry failed required acceptance to obtain a pass. Only a [listed flake](gates.md#listed-flakes) reruns, and only its listed signature may fail then pass.

## Release publication

[Release](../../.github/workflows/release.yml) runs only inside a green [promotion](#promote) and publishes the immutable main SHA it qualified, from the archives of the qualifying run.
Release build records `SHA256SUMS` when it packs the archives and npm tarballs. Publication checks the downloads against that record, so a byte that changed after the tests cannot ship. Only verified publication advances `stable`, which never rewinds.
To recover an interrupted publication, rerun the promotion's failed jobs: `gh run rerun <promotion run id> --failed`. [Retry infrastructure failures](gates.md#ci-artifacts-and-caches) reruns an all-infrastructure first attempt once.

On a ready PR that changes the wire files, the plan checks compatibility before Linux starts, and admission checks it again. After publishing, [recheck_wire_prs.py](../../tests/ci/recheck_wire_prs.py) reruns those PRs' failed preflights.
A released `wire_version` names one wire contract, so [release.py](../../tests/ci/release.py) plans and publishes no commit whose `wire_version` the newest release shipped with another contract.
Publication also refuses while `main` holds the commit's `wire_version` with another contract, since a PR reads that number as unreleased until its tag exists and can merge while the commit qualifies.
Its error names the fix: merge a PR that raises `src/wire_version.zig` by one, then rerun the promotion's failed jobs.
A red recheck step means the release did ship; its error names each PR it could not recheck. Do not rerun the promotion: push to each named PR, or rerun its failed wire preflight. A run past GitHub's 30-day rerun limit needs a push.

Drafts and orphan tags reserve a version for their exact SHA, and recovery reuses that identity rather than skipping incomplete publication. A newer main SHA gets a newer version; one release covers a whole promotion batch.
Archives are run artifacts kept for seven days, less a two-hour margin for reuse, so rerun a promotion's failed jobs within that window.
The targets are portable: a baseline CPU, glibc 2.34 on Linux and macOS 15 on Apple Silicon. Linux executables are stripped, and their debug info ships as a separate `-debug` archive that crash traces read once extracted beside them.
The Linux x86_64 archive job compiles the CLI and serving Host as separate ReleaseSafe objects on the same runner. The final link joins both objects with the native libraries and the candidate version. The job builds these objects cold from the checked-out source.
The Linux x86_64 archive job can reuse OpenSSL and nghttp2 libraries and headers from the trusted dependency warmer. It verifies the pinned package and build-tool identity and each file's digest before linking. A cache miss or verification failure uses the ordinary source build. Both paths send the freshly linked release through the same qualification tier.

Promote's qualification tier measures the released linux-x86_64 executable with [host_memory.py](../../tests/ci/host_memory.py) once, before publication. Its per-agent verdict is the only gate. The publish job reuses that table without measuring again. Numbers compare only release to release on the same runner type; nothing fails on them, and a row that cannot be measured says `not measured` with its reason. Only a real promotion run measures on the hosted runner.

Manual evidence, not hosted: tagged archives installed through the filled installer on macOS 15 and under dash on Ubuntu 22.04 x86-64 (glibc 2.35). Debian 11 (glibc 2.31) refuses to load the Linux build. A `rui host serve` crash showed source lines only with the `-debug` archive extracted beside the build.
No hosted job checks a crash trace. Hosted runs of a released archive are the promotion's upgrade check, renderer contracts and Host memory measurement.
