# CI gates

## CI artifacts and caches

[Selected CI](../../.github/workflows/check.yml) cancels superseded PR checks per branch.
The release publisher is serialized and never treats cancelled acceptance as a pass.
Build caches hold compilation inputs and outputs, not acceptance.
One exception, on PRs only: a ready PR's plan carries Linux targets that the PR's last green `linux pr` passed and the new push cannot reach, selecting from the candidate that run tested ([carry_results.py](../../tests/ci/carry_results.py)). Promote's suites always run fresh.
All Zig unit Run steps bypass Zig acceptance caching, and Go tests use `-count=1`.
Cache-policy changes run [the fixed-seed execution regression](../../tests/ci/cache_execution.py) in promotion when the batch changed cache policy, never on pull requests.
Cache policy is the proof, the prune script and the cache publication policy module themselves, and changed non-comment lines that name a Zig build cache or `has_side_effects` in the build, the workflows and the setup action, whose caches are all build caches; any change to the `cache_execution` job counts too.
The plan never selects it for a pull request, so `admission` requires it skipped there.
Build-cache keys separate native tools, Apple SDK, architecture, dependency pins, scripts, source inputs and shard.
The native-tool identity names only tools whose output Zig's own cache cannot see. On Linux that is the OS release, architecture, glibc version, make and perl (`src/build_transport.sh` runs perl Configure and make, compiling with `zig cc`), never Ubuntu package revisions, so runner images that GitHub rolls out side by side share snapshots; macOS also names Apple clang, Xcode and the SDK, which that script compiles with.
Only `main` saves caches; PR jobs restore main's snapshots and save none, so PR caches never feed a privileged workflow or evict main's.
Ordinary Linux PR checks with mixed build targets restore the pinned dependency baseline and the separately verified screen observer when selected. Linux unit-only PR checks use the compact unit producer snapshot. Promotion's compiler producers keep their own compilation snapshots.
Setup restores caches and captures missing exact keys; an explicit `save-only` invocation of the same cache composite runs under `always()` after compilation, before long failure diagnostics.
The cache owner's `save-keys.cjs` derives publication keys from the setup and bounded work outcomes; it never overwrites an exact hit.
Only completed work is published under an exact key. The compiler download may save after later failure, but only after installation and version verification finish.
Outside the compacted Linux `compiled` and `compiled-unit` partitions, build and build-runner compilation that fails or times out after successful setup saves under `<exact>-partial-<run_id>-<run_attempt>`. A failed setup or fetch publishes no compilation snapshot.
These partial keys match the existing prefix restore keys, report a non-exact hit, and therefore still run dependency fetch and the full build before publishing a complete exact key.
The final publication owner sends every build candidate to [cache_snapshot.py](../../tests/ci/cache_snapshot.py). Both compacted Linux partitions require successful compilation and compaction before publication. The `compiled` receipt must describe successful main LLVM compilation of the full gate and the installed production CLI products. The original CLI-specific audit may remove the five known executable layouts and their exact `_zcu.o` companion. Optional upgrade and PR CLI layouts require a corresponding current installed binary.
The main Linux publishers mark restored local manifests unread after restat and before compilation, when a probe shows that reads move access times. Zig reads a manifest when checking a cache hit. Publication captures access times before reading manifest contents. The `compiled` audit can then remove directories containing linked native executables or shared libraries, their `_zcu.o` objects and in-directory aliases when every owner is local and unread and no manifest input references them. The audit invalidates those owners before removing outputs. It retains C objects, archives, generated sources, global objects, packages, unowned outputs and unknown layouts. A mark that missed a current installed binary declines publication. Without a usable mark, `compiled` can still use its CLI-specific audit.
Zero-length h files are Zig's never-finalized cache misses. Compaction retains and reports them, excludes them from owner/input/output provenance, and checks that they remain unchanged during the audit. Complete zero-input manifests still decode normally; any nonempty malformed manifest skips the entire compaction.

Linux `compiled` uses v4 publication keys. Linux `compiled-unit` uses v5 keys and publishes only after the complete unit build and its cache audit succeed. The audit uses the successful producer's installed binary digests and the manifest read marks to protect current outputs, including tests installed under different names from the compiler cache. If the read mark or executable provenance is unavailable, the unit snapshot is declined. GitHub still receives the verified same-run unit artifact. Both partitions restore their own snapshots, then use the v2 baseline as a seed.
macOS `compiled` uses a v3 key, so its first combined build starts fresh rather than exact-hitting the rest-only snapshot. Maintenance retains the newest complete and partial snapshot per platform, partition and native-tool identity, and deletes PR caches and the rest. Maintenance logs deleted key identities and retained bytes per main cache group, so compiler-cache disappearance can be distinguished from scripted deletion.
The opt-in `cache_profile` workflow dispatch records the restored inventory and filesystem accesses, then compares the original and compacted main cache with unchanged and edited LLVM and PR producers. Each arm starts from the same main-only checkpoint and compares named compilation/cache statuses and verbose C/link invocations. It also streams before/after tar+zstd byte counts. Diagnostics disable publication; those profiles never enter main's saved LLVM snapshot. This experiment is compilation evidence, never test acceptance.
Package, previous-release and actionlint caches remain save-on-success, with the previous-release build and linter install required to finish first.
Shards configure and save the build runner after verified artifact restoration and before acceptance. The runner snapshot contains only the global compiler cache. Verified fixture executables live in the workspace and come from the current run's handoff. On Linux Promote, ordinary caller groups without a live engine share a worker and restore once. Each group's original command, time limit and failure diagnostics still run. The execution partition, live engine groups and dedicated measurements have their own workers.
Hosted compiled workers look for the exact stock Zig command driver when their runner snapshot misses. A verified compiler-only artifact from trusted main maintenance can supply that driver if it has also been evicted from Actions cache. The worker acquires its pinned packages and runs the normal acceptance commands in either case.
Cold acceptance still bypasses build, package and build-runner caches.
A [job timeout cancels the job](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_idtimeout-minutes), and [cancellation forcibly terminates remaining work after five minutes](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-cancellation), so `always()` alone cannot guarantee an upload then.
New work-step deadlines exist only to reserve cache publication time: job budget minus a 25-minute cold-setup allowance minus a three-minute save reserve, and only when that limit covers the slowest sampled green step plus at least two minutes.
The allowance covers the observed 213-second setup (Selected run 43832831879) plus four further retry/request windows (200 + 90 seconds each); it is accounting, not a setup deadline or a measured bound on network tails.
The workflow comments and cache-maintenance regression record the observed durations and run IDs and check both the derivation and the margin.
Setup/fetch, cache uploads, linter installation, shard restore/rebuild and subsequent shard configuration have no new step deadline. Existing acceptance and manual bisect deadlines are unchanged.
Where the measured save window cannot fit, including short-budget unit/typecheck/proof/codegen jobs, compilation retains only its unchanged job deadline. Saves still run on step failure; on a job timeout they run only if GitHub allows them. Hard runner loss, forced cancellation or an upload failure can also prevent publication.
Partial Zig compilation caches are safe to restore: [Zig's content-addressed cache validates hashed inputs and manifests, treating incomplete manifests as misses](https://github.com/ziglang/zig/blob/0.17.1/lib/std/Build/Cache.zig).
That safety argument is source inspection, not a claim of native interrupted-build qualification; cached output never substitutes for test execution.

Linux x86_64 pull requests use `-Dpr-ci=true`: both `rui-pr-check` and the synthetic-release `rui-upgrade-release-fixture` are ReleaseSafe integration products built without LLVM through `product.addIntegrationRui`.
The upgrade fixture uses the same production sources with a synthetic release identity; its archive size and checksum are derived from the supplied binary.
In PR mode only, that fixture also strips debug data, matching shipped Linux archive packaging and avoiding unnecessary checksum and extraction work in native publication tests.
Shipping and default local product builds use Zig's default backend. Native Linux x86_64 CI also uses the Zig x86 backend for `rui-pause-check`, with ReleaseSafe product code and SQLite in both the PR and promotion tiers.
A Linux PR producer that selects the synthetic upgrade fixture can link its regular and upgrade actors from one ReleaseSafe implementation object. Each actor links its own version and revision record, and the synthetic archive actor remains stripped.

Each platform builds its target closure once with `ci-build -Dci-targets=...`.
Compile-only producers prepare pinned Zig and the selected screen observer sources. The execution jobs install their own Go, Node, Python packages and tmux as needed by their suites.
A ready PR's single `linux pr` job instead compiles its closure in place with `build_artifact.py compile` and transfers no artifact. It restores a trusted main build snapshot read-only, choosing `compiled-unit` when it only needs the native or Store unit roots and `compiled` when it also builds integrations. The Linux unit producers use stable fixture identities across main and PR compiles. The worker still validates inputs through Zig and executes every selected test freshly.
An ordinary ready PR with one non-isolated execution batch, identical compile and execution targets, and no live MySQL requirement uses one Zig graph to compile and execute its selection. Each target waits for its own prerequisites. The job requires the policy verdict, fresh acceptance and completed pinned dependency fetch before admission. Isolated targets, expanded compile selections and live MySQL checks retain the separate phases.
Linux x86_64 producers use eight Zig async job slots so subprocess waits do not serialize independent compiles. `-Dpr-ci` still selects the PR integration products.
Changes to the shared artifact producer select the full Linux build gate and Debug admission, which promotion runs with native macOS; a PR runs `test-logic` through the changed producer (Two tiers).
On Linux, when the selection compiles the single-threaded unit test binary alongside other gates, one producer builds only that binary (`-Dci-part=unit`) and another builds the rest (`-Dci-part=rest`); build.zig refuses a split whose selection never reaches the unit compile. macOS never splits: one producer builds every part (`-Dci-part=all`).
[build_artifact.py](../../tests/ci/build_artifact.py) transfers the executables and pinned package sources through immutable same-run artifacts that expire after one day.
Workers accept either one whole part or exactly the unit and rest parts, with disjoint executable inventories that together match the extracted tree, and verify each exact artifact ID, archive digest, run, source and tree, an attempt no later than their own (a rerun of failed jobs keeps its passed producer's artifact), platform selection, OS, architecture, compiler digest and executable hashes before use; runner image versions are logged, not compared.
Extraction rejects traversal, special files, hardlinks and symlinks.
On any mismatch or rejection the worker discards the artifact, fetches pinned packages and compiles its own checkout with `ci-build`, stating why; a failed local fetch or compile stops the worker with its exit status.
The receipt records compilation, never a test result.
Gates then execute through the existing driver with `-Dci-artifacts=.zig-cache/o/ci-compiled`. When Promote plans a macOS release, the existing producer compiles the fixtures and runs the independent full-execution unit roots while the Darwin archive builds. The existing native suite job waits for both jobs, verifies the Darwin archive's identity and runs the process and caller gates against the archived executable. If the archive job fails or yields no artifact, the suite can compile the candidate locally for diagnosis while the release verdict stays red.
The macOS process-only gate runs independent fixtures concurrently on one worker. After they finish, admission and peer run serially because they assert that a crashed Host's socket survives and share the per-UID endpoint directory with other Hosts.
On hosted promotion with the verified release executable, the independent process fixtures and ordinary selected integration targets share one execution batch. Admission and peer run after that batch drains, even when it reports a failure. Real-clock witnesses and other isolated targets keep their existing batch boundaries.

Linux promotion runs the Store, native, H2 and PostgreSQL units as soon as their verified unit artifact is available. That lane owns the live MySQL dialect receipt. The other Linux workers wait for the fixture artifact and their x86 release archive, then verify the archive ID, run, digest, candidate version and SHA, and GNU debug companion. A missing or failed archive schedules one shared source build for diagnosis and still blocks publication when a release was planned. A worker can rebuild rejected fixtures against the verified release executable it already has.
The unit worker uses the lightweight Zig build-runner cache and restores pinned sources separately, since the unit artifact carries executables and the CPU manifest.
Go tests, the string sanitizer and fixture C helpers compile fresh in their worker.
Every selected gate executes on the run's own revision; no earlier result substitutes for execution.

The compiled handoff selects Zig's baseline CPU (`x86_64` on Linux, `apple_m1` on macOS ARM64) and emits `ci-cpu.json`.
Consumers check that manifest before any gate.
The build graph rejects incompatible target or optimization overrides.
Transport's C build uses explicit platform targets without host-specific CPU flags.
Ordinary local builds keep native CPU selection.
Architecture and runner-image equality do not establish CPU compatibility.

A fixture that retains a failed root copies its `probe.log`, PTY gate metadata and native-observation failure metadata through [host_process.py](../../tests/integration/host_process.py), excluding private directories, symlinks and special files.
Each root reserves one of sixteen slots, holding at most eight files and one MiB, so concurrent fixtures stay within 128 files and sixteen MiB.
Uploads expire after three days.
Successful gates do not capture.
Native observation failure metadata is copied after reap and before temporary-root deletion.

[Cache maintenance](../../.github/workflows/cache-maintenance.yml) warms pinned native libraries for the CI baseline CPU (`baseline`) and macOS's hosted compiled partition after trusted main pushes that change dependency pins, native build scripts or cache setup. Promote's required Linux producers save their compiled snapshots as they build the qualification inputs.
Dispatch cache maintenance on `main` to prewarm both Linux producer partitions (`compiled` and `compiled-unit`) and macOS's single producer (`compiled`, all parts) for a planned repin or cache recovery. This runs the same `build_artifact.py build` command with the full promotion core (`check-full`, `test-logic`, `admission-debug-integration`).
The warmers retain their 120-minute job budget and have a derived 92-minute compile step. Baseline stays at 30 minutes, runner maintenance at 15, previous release at 45, Linux unit/typecheck at 15, cache proof/codegen at 20, ordinary Linux shards at 35 and Renderer contracts at 45. A job that absorbs others may take a budget up to the sum of the budgets it replaces, and no other existing budget rises. The macOS producer absorbs `macos_build_unit`, so it rises from 60 to 90 minutes (120 is the sum), and its compile step from 32 to 62 minutes (the same 28-minute setup and save allowance). macOS suites absorb the three former suite rows, so the job rises from 35 to 60 minutes (105 is their sum) and its native step to 45 minutes. Only the measured, sufficiently long jobs receive derived work-step deadlines.
A build partition restores its own newest snapshot, for the current dependencies first and then across a dependency repin; a partition with neither, such as one only pull requests run, starts from that baseline for the current dependencies, and no partition restores another's snapshot.
It also compiles the build runner on six Linux slots and one Mac, so test shards on the CPU models those slots drew restore it from main.
Cleanup keeps main's newest complete snapshot per platform, partition and native-tool identity, per build-runner CPU model, of each platform's compiler and of the package set, and removes every PR cache; these are targets, not a quota. It separately keeps at most the newest partial compilation snapshot per platform/partition/identity or runner CPU prefix, so a partial cannot evict the retained complete snapshot.
Warm compilation snapshots are not test acceptance. Cleanup waits for all maintenance publishers, including the previous-release warmer.
Maintenance also publishes the pinned historical executable per platform as a 30-day Actions artifact for the read-only upgrade check. When maintenance runs, it refreshes the executable if a verified artifact has fewer than seven days left. Upgrade checks verify the trusted main workflow, platform and source identity, and the archive digest before reuse. An unavailable or rejected artifact falls back to compilation from the pinned source. The install and compatibility checks still run on each platform.
The API-only cleanup job runs trusted main code with cache-deletion permission and consumes no producer code, caches or artifacts.
Completion-triggered cleanup follows main's cache producers. Pull request checks and on-demand macOS qualification restore caches without starting cleanup.

CI uses standard `ubuntu-24.04` and Apple Silicon `macos-15` runners, plus `ubuntu-24.04-arm` for the Linux arm64 release build and the optional [self-hosted Mac runner](#self-hosted-mac-runner) for eligible Selected checks, including promotion's, with no paid host or storage expansion.
Free eligibility does not prove capacity; report the actual runner outcome and do not raise paid spend silently.
Automatic test retries are limited to [listed flakes](#listed-flakes) and one failed-batch rerun on a manually dispatched non-promotion run whose diff touches no strict path. Retain both results for a rerun.
Infrastructure failures are not test execution: [Retry infrastructure failures](../../.github/workflows/infra-retry.yml) reruns a PR run's or a Promote run's failed jobs once when every failure was infrastructure (no runner took or kept the job, or a step that only fetches, installs or starts services failed with a network error such as GitHub's 504) and the PR run still tests the PR's head, or no later Promote run started.
A build or test step's failure, a later attempt, any check failure in the run or a failed job routed to `rui-mac` (whose hook rejects the bot that triggers the rerun) never reruns, and a rerun job's tests had not run.
A promotion's rerun also reruns the tier's `qualify / qualified` verdict and Release, so publication still requires every tier, and Release resumes an interrupted publication rather than publishing twice ([Release publication](release.md#release-publication)).

## On-demand Linux Store checks

[Store Linux](../../.github/workflows/store-linux.yml) runs one diagnostic on a fresh GitHub-hosted VM. Dispatch from `main` with full commit SHAs from trusted branches in this repository. Supply either one Store test substring or a benchmark base.

```sh
gh workflow run store-linux.yml --ref main -f head="$HEAD_SHA" -f filter='a prefix seal is recorded only'
gh workflow run store-linux.yml --ref main -f head="$HEAD_SHA" -f base="$BASE_SHA"
```

The filtered check requires a passing live MySQL conformance case alongside SQLite. For a comparison, both ReleaseSafe builds finish before either runs. The workflow revision’s `loop_cost.py` measures both binaries with 8,000 calls on SQLite and again on durable MySQL with TLS. Download `store-results` for the revisions, raw measurements and comparisons. Compare only within a job. These diagnostics do not replace PR admission.

### Timed mixed workload

Add `-f workload=mixed -f mysql_added_rtt_ms=0.5` to a paired dispatch. The trusted driver configures 1,000 Sessions, staggers their first requests and keeps submitting turns. A seeded schedule varies response size, streaming duration, turn length and tool calls (Bash, skill and transcript reads). The same schedule with `workload=mixed-2x` halves generated delays to offer more than 100 calls per second before Host overhead. It uses generated data, not saved conversations. The initial history is empty. This does not simulate peer traffic, background jobs or context compaction.

Use `mixed-trace` or `mixed-2x-trace` to diagnose Bash turnaround at the corresponding pace. The Host emits extra phase events, so compare throughput against an untraced control. `bash_timing` reports preparation slot occupancy across the window, completed provider queue depths and phase durations by tool delay. Settlement to preparation includes scheduling. Parked time includes rescheduling after durability. Exit means the Host observed exit, not when the OS recorded it. The dedicated nonblocking observation channel rejects loss. Incomplete preparation, queue or Bash follow-up coverage invalidates timing. Only summaries enter the artifact.

`result_to_admission` ends at the next model admission. Its final Store write splits into time waiting for the queue, time in the admission callback (including SQL and Host work), and time until the caller resumes. `result_to_store_request` includes scheduling and any earlier preparation attempts. The callback timer is not server CPU or a durability measurement. Compare the sample count of each interval with its cohort before interpreting the split.

The `model` summary measures all admitted calls that start in the window, including answers. It splits admission through release of the shared preparation slot into setup, time outside preparation advances, Store page reads inside advances, other advance time and final handoff preparation. These are elapsed intervals, not CPU samples. Page reads include Store queueing. Authentication, if used, is part of final preparation. A parked provider launch waits after release and can overlap another preparation. Slot occupancy clips all observed intervals to the window, including warmup calls.

After 60 seconds of warmup, `window` counts synthetic model responses flushed in 90 seconds. `turnaround_ms` measures from a tool response flush until the next full model request arrives, including tool work and transport. A follow-up can reach another connection before the sending thread returns from its flush. `flush_overlaps` counts these by tool instead of including an invalid duration in the percentiles. Look at `bash` separately from `bash_wait`, which includes deliberate sleeps. Check `provider_late_ms` for a delayed load generator. At cutoff, outstanding tool follow-ups receive a final answer. The driver checks response IDs and outcomes against MySQL. CPU, SQL and commit counters include warmup and drain, not Session configuration. The workload varies with completion speed, so the comparison reports differences without applying fixed-work regression thresholds.

### MySQL latency diagnostic

For a MySQL-only comparison, add `-f mysql_added_rtt_ms=0`, `0.5` or `1` to the paired dispatch. Both revisions must support `-Dstore-metrics-prefix`. Use the same revision twice to check the setup. The default `off` keeps the ordinary two-engine comparison.

The diagnostic pins the Host and MySQL to disjoint logical CPU sets, enables stage timing on the disposable server and delays replies inside its network namespace. Zero means no added delay, not zero network latency. Keep the raw CPU assignments and added delay with each result.

- A round trip is one MySQL query message through its final response. Several statements can share one message. SQL bytes exclude packet headers. Protocol bytes come from MySQL and include framing.
- Calls per pass counts newly opened model calls per confirmed commit, including groups with zero calls. It does not count Host loop iterations. The run rejects mismatched call and commit totals or a group above 64 calls.
- Each confirmed commit gets one cause. When the Store considers keeping a group open, it reports the first barrier in this order: batching unavailable, fenced Store, observed write, waiting writer, isolated pass, pending announcement or byte cap. A forced close instead names the caller, such as a queue observer, launch handoff or pass end. The pass-end total includes redo, shutdown, no immediate progress, and the execution group limit, in that priority order. These count only closes that actually commit. A ticket requested outside the deferring thread first settles through queue observation. A parked ticket does not count as a commit. Inline delivery is a separate property, not another cause.
- Query gap is the Host's query time minus server statement time. It includes transport and client work. Time outside queries includes the benchmark's final quiet interval. Stage timings describe server work within statements, not extra elapsed time. The parse and optimize estimate includes setup in MySQL's `starting` stage.
- At 0.5 ms added RTT the comparison also models a 3 ms commit. It subtracts measured `COMMIT` statement time from elapsed time and adds 3 ms per commit. This estimate does not measure a deployment or simulate changes to batching.

## Self-hosted Mac runner

Selected checks decides once per run, promotion included, whether to send `macos_build` and `macos_suites` to `["self-hosted", "macOS", "ARM64", "rui-mac"]`.
Pull requests never run `mac_runner` (they select no native macOS work); manual dispatches by allowlisted actors are eligible.
The allowlist lives in [mac_runner.py](../../tests/ci/mac_runner.py).
Fork PRs, including NimishGolyan/rui, stay hosted.
A promotion dispatched by an allowlisted actor routes by the same rule, so hosted macOS capacity no longer gates a release; its Mac suite jobs then share the one runner, and their measurements are not comparable with hosted VMs.
A scheduled promotion passes the same runner-status token, but [mac_runner.py](../../tests/ci/mac_runner.py) admits only a dispatch or a same-repository pull request, so its Mac jobs stay hosted; the previous-release upgrade and cache-execution checks of a promotion, and the Release builds (cold, released bytes), keep their hosted runners.
The routing job reads `GET /repos/{repo}/actions/runners` with the repository secret `MAC_RUNNER_STATUS_TOKEN`, a fine-grained PAT limited to this repository with Administration: read; Promote passes only that secret to its Selected checks call.
An online `rui-mac` selects the Mac when idle or when its queued jobs are fewer than hosted queued jobs plus one if at least five hosted jobs are running; ties select `macos-15`. If queue data is unavailable, only an idle Mac is selected; unavailable runner status, an offline runner or `RUI_MAC_RUNNER=off` selects hosted macOS.
This is a snapshot, not a reservation: after choosing the Mac, jobs queue for its one runner process; a later disconnect does not reroute that run.
The Mac restores caches but never publishes them to GitHub.
Compilation and build-runner cache keys include the actual native-tool identity (including Xcode and SDK); compiler/package caches have their existing platform/dependency keys.

An administrator signed into `gh` as DivyanshGolyan runs `bash tests/ci/mac-runner/install.sh` on the Apple Silicon Mac with full Xcode selected.
The script checks native fixture tools, warns about a readable admin home (`--lock-home` sets mode 700), enables approval for all external fork contributors, and installs one runner under hidden standard user `ruici` with a LaunchDaemon at lowered priority.
Rerunning repairs or updates the installation.
One root-owned registration record retains the installed name and remote ID across hostname changes and interrupted setup/removal; repair and uninstall check that identity against a fresh API snapshot.
Conflicting remote identities, missing credentials or damaged configuration preserve local recovery state; an old removal marker never authorizes deleting a new registration.
`bash tests/ci/mac-runner/install.sh status-token` opens GitHub's fine-grained-token form; select only this repository, then supply the token on stdin to store the status secret.
The root-owned job-started hook, installed `mac_runner.py` policy and generated allowlist live outside the runner application under the protected `ruici` home.
Routing and the hook call the same pure admission predicate; the hook executes the exact protected installed source bytes, avoiding checkout, package and bytecode shadowing.
Before any job step, the hook rejects another repository, event, actor, triggering actor, fork head or non-allowlisted PR author, independently of workflow routing.
A nonzero hook exit alone still permits workflow steps using `always()`; on any hook failure, its Bash exit trap kills its direct parent job worker so those steps cannot run.
This relies on the direct worker-child process relationship checked in `actions/runner` v2.338.2; a rejection can appear in GitHub as a crashed-worker failure.
Never run `job-started.sh` directly: a rejected invocation kills its calling process.
The process-supervision test runs in a disposable subprocess; installation and native Actions behavior still need verification on the Mac.
It deletes the global Zig cache before a job when that cache exceeds 40 GiB.
After admission it also stops every other `ruici` process outside its own runner ancestry and empties `ruici`'s TMPDIR, because only one job runs at a time and a hosted VM would have discarded both; a leftover `rui host serve` otherwise shows up in a later job's Host discovery.
The separate account isolates local files; it still executes trusted PR code on a personal Mac.

Pause scheduling with `gh variable set RUI_MAC_RUNNER --repo DivyanshGolyan/rui --body off` (unset it or set `on` to resume).
Stop the local service with `sudo launchctl bootout system /Library/LaunchDaemons/com.rui.actions-runner.plist`; bootstrap the same plist to resume it.
Run `bash tests/ci/mac-runner/uninstall.sh` as the signed-in administrator to stop the daemon, deregister the runner and delete `ruici` and its home.

## Race sweep

[race-sweep.yml](../../.github/workflows/race-sweep.yml) shakes main for latent scheduling races: tests that pass only because one thread or process usually runs before another.
Promote's 18:45 UTC run starts it once a day as its own run, so its result and duration never become Promote's. It also runs by hand with a seed.
One Linux runner compiles the swept targets and runs two shakers through [race_sweep.py](../../tests/ci/race_sweep.py):

- **starve:** `test-native`, `pause-socket-test`, `request-wait-integration` and `human-cli-integration` run on two cores beside eight busy loops, so any wait that is really a deadline runs out.
- **stall:** two runs of `test-native` and `pause-socket-test`. Each run uses strace to stall one seeded syscall site (`sendmsg`, `write`, `futex` or `read`, on entry or exit, call 1 to 160 of each thread) by 250 ms.

These shakers were chosen by replaying five known races (#1815, #1892, #1784, #1721, #1706). Starvation found the deadline class every time. The stall sweep found the split-write class at 4 of 160 sites, and it also found PAU-13 (#1937). Single stalls missed a race that needs two coordinated delays (#1784), and one caused by the kernel reusing a device number (#1721).
A failure comments on the one open `race-sweep` issue, or opens it, apart from main's `ci-red` issues; the step summary gives each reproduction command.
strace slows every traced thread, so before calling a failure a race, confirm it on the fixed code and with a deterministic replay ([Test seam: named pause points](https://github.com/DivyanshGolyan/rui/issues/1733)).
The sweep gates nothing: Promote publishes without it.

## Listed flakes

[quarantine.json](../../tests/ci/quarantine.json) lists intermittent failures by their fixture-and-assertion signature, as [report_issue.py](../../tests/ci/report_issue.py) names them, with the file, an open `ci-red` issue, an owner and an expiry at most 14 days after the entry was added.
A listed test still runs and reports.
When every failure of a suite batch is a listed, unexpired signature, [run_selected.py](../../tests/ci/run_selected.py) reruns the batch once.
In PR admission a second failure that is again only listed signatures passes with a warning; promotion fails on it, so promotion blocks on two consecutive failures.
Any other failure in the batch, a failed step that names no listed fixture or an unparsed failure keeps it red, and a PR touching a [strict path](../../tests/ci/strict_paths.py) gets no quarantine.
Store, recovery and upgrade tests are never listed ([quarantine.py](../../tests/ci/quarantine.py) checks each entry, and `test_quarantine.py` runs in the policy job).
For a listed signature, and only for it, a fail-then-pass is green; every other fail-then-pass stays unexplained.
An expired entry blocks again: fix the race and remove the entry in the commit that says `Fixes #N`, or renew it in a reviewed PR with a new 14-day window.

## Product tenets

The [Review](../../CODING_STANDARDS.md#review) checks the change's completed caller flow against the following tenets.
This design review is not a landing gate.
Required behavior, recovery and resource proof remains in the canonical gates.

- **Simplicity:** explain the required behavior or demonstrated cost that justifies each added module, durable fact, cache or queue.
  Check for duplicate authority and caller-owned coordination that belongs inside an existing owner; compare a simpler approach where one could preserve the required behavior.
  Identify dependencies introduced or removed on another owner's representation, call order or lifetime, and justify each retained one by required behavior.
  Passing tests establish tested behavior, not design simplicity.
- **Explainability:** walk ordinary work, failure and recovery in plain language using the change's normal results and inspection.
  A reader can tell what happened, what remains uncertain and what can happen next.
  Explanations follow owning facts and do not treat optional diagnostics as recovery authority.
  Check this as each caller path appears, before final presentation work.
- **Memory footprint:** rerun comparable fixtures as resource owners are added, recording aggregate peak and retained-idle footprint, including native libraries and Rui helpers.
  At fixed capacity, vary payload and durable-history populations independently and exercise fill and drain with delayed cleanup or failure.
  Explain changes from the preceding measurement and resolve unexplained growth before dependent work builds on it.
  Use the [resource targets](../contracts/resources.md#resources-and-accepted-host-qualification-targets); stage checks do not replace qualification of the complete simultaneous workload or introduce per-module quotas.

Record these in the review's findings.
