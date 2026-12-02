# Canonical verification gates

[Verification](../../VERIFICATION.md) owns shared evidence rules and the subsystem index.

## Canonical gates

Integration fixtures require Python 3.11 or newer on PATH, with the packages pinned in [tests/integration/requirements.txt](../../tests/integration/requirements.txt) (python-h2 serves every loopback fixture over h2c); the composed driver rejects older interpreters and records the one selected.
PTY fixtures read the screen through libghostty-vt, from the test-only package in [screen-emulator](../../screen-emulator/build.zig.zon); build.zig builds it with a child `zig build` for the steps that run the observer and names it in `RUI_TEST_GHOSTTY_VT`.
The first such step fetches its pinned release tarball and packages into `screen-emulator/zig-pkg` and takes a few minutes; installs never fetch it.
On macOS, do not use `/usr/bin/python3`.
Diagnose interpreter failures apart from product assertions.

Run fixtures as a non-root user.
Root bypasses the file and socket permission denials that fixtures assert, so a root run fails them or proves nothing.
Every fixture entry enters the boundary in [host_process.py](../../tests/integration/host_process.py) before it starts anything.
A Python fixture calls `host_process.enter()` first in its main block.
Anything else runs through `python3 tests/integration/host_process.py exec COMMAND...`, which enters and then executes the command: `admission_integration.sh` re-enters itself this way, `check.sh` runs its native test binary this way, and build.zig runs every Go `measure-*` step this way.
`check.sh` also enters once before any case starts.
Entering stops a root process with that instruction, whether a build step or a person launched it.
It also replaces the process environment with the variables `INHERITED` names there (PATH, HOME, TMPDIR, locale and named fixture inputs, each with its reason) plus `TERM=xterm-256color`, so a caller's `RUI_*`, TLS trust or proxy settings cannot change what a fixture proves.
A fixture sets its own variables after entering, and its children inherit only those.
`host_process.py exec-mysql COMMAND...` additionally holds the shared MySQL socket lease across exec; the TypeScript process tests use it to exclude the Store shard-zero prelude of server-global tests, two long history fixtures and the exact session Handler-read comparisons.
Importing host_process changes nothing, so tests/ci and fixture libraries can use it freely.
`FixtureEntryTest` in [test_harness_contracts.py](../../tests/ci/test_harness_contracts.py) finds every fixture entry (each shell script, and each Python module with a main block), runs it with root simulated and requires that refusal.
It also requires that every `measure-*` step goes through the exec entry.
Where the shell is root, as in many containers, run the command through `.agents/as-fixture-user LANE [--ref REF] -- COMMAND...`, for example `.agents/as-fixture-user pr4 -- python3 tests/integration/host_process_test.py`.
On first use it creates the ordinary account `rui-LANE`, which owns its home, its checkout of the committed REF (HEAD by default), its Zig cache and its Python 3.12 environment from the pinned requirements; later runs reuse them, and `.agents/as-fixture-user --remove LANE` deletes them.
Each lane has its own account, so concurrent lanes never share a checkout, a Host or a Store.
Neither `run_selected.py` nor `prepush.py` sweeps Host sockets: the census and Host start remove dead endpoints (a free directory lock) in `src/host_endpoint.zig`, so a run under one uid never needs a harness pass for them.
The account reads nothing of root's in place: root exports REF, `origin/main` and the `v*` tags into a repository only that account's group reads, copies the files and directories the caller's trust variables name beside it (each entry of an `SSL_CERT_DIR` list separately), and copies any Python 3.12, Zig or Go whose binary lies outside `/usr`, `/bin` and `/sbin`, with the trees the tool reports reading (`sys.base_prefix`, `zig env`'s lib directory, `go env GOROOT`), made readable by every user, all under `/var/lib/rui-fixture`, so the source checkout and toolchains may stay root-private.
COMMAND starts from an empty environment with the caller's proxy and trust variables, each trust variable the caller set pointing at the copy of what it named and no other set; [network_variables.py](../../tests/integration/network_variables.py) names the proxy and OpenSSL ones, which `host_process.py` still withholds from fixtures, and [fixture_user.py](../../tests/ci/fixture_user.py) names the tools' own and everything else the run keeps.
Every process the account runs gets its values through its environment, never its command line, which other accounts can read.

A fixture starts every process on a PTY through `spawn` in [terminal_process.py](../../tests/integration/terminal_process.py), never `subprocess.Popen`.
`spawn` runs the process as the foreground job of a session leader that owns the PTY ([terminal_leader.py](../../tests/integration/terminal_leader.py)), as a terminal's shell runs a program: `/dev/tty` is that PTY, and the PTY keeps the job's termios after it exits.
The process is never a session leader itself, because on macOS a session leader's exit revokes its terminal and resets the termios that restoration checks compare.
Closing the master hangs up the job, and so does the fixture's exit.
`spawn` takes Popen's arguments except `preexec_fn`; pass `default_signals=` and `rlimits=` instead.
An ignored signal stays ignored in the job, as in a Popen child, so a case that sends ^C passes `default_signals=(signal.SIGINT,)`.
The screen observer is the only terminal that answers the process's queries (DA1, DECRQM, OSC 11 and the rest libghostty-vt answers); `answers_to` in terminal_process.py sends each answer to the PTY the process reads.
A capture made with no `reply` is a silent terminal, for a fixture that answers that terminal itself.

| Change class | Required gate or evidence |
| --- | --- |
| Documentation | Review references and consistency. The plan runs `git diff --check` on the committed candidate diff. Only nonempty, exclusively allowlisted regular nonexecutable documentation and asset changes qualify for the [documentation lane](../../tests/ci/docs_only.py); executable, unknown and mixed changes keep normal verification. Source sentence layout remains optional |
| Runtime behavior | Selected Linux checks on the PR candidate. macOS and full Debug recovery on the exact main SHA before stable promotion. A skip is not evidence |
| Build or dependency | Linux `check-full` and mapped checks before merge; `typecheck-macos` in the scheduled or manual promotion batch that holds the change; macOS `check-full` in promotion; manual empty-cache acceptance |
| Resource owner | Comparable measurements and lifecycle evidence on applicable runners |

The executable minimum is [select_tests.py](../../tests/ci/select_tests.py), using targets from [build.zig](../../build.zig) and its modules under `build/`.
[Evidence](../../CODING_STANDARDS.md#evidence) owns cheap local feedback, opt-in diagnostics and evidence reuse. Local receipts never establish hosted acceptance.

### Two tiers

The [selector](../../tests/ci/select_tests.py) owns target and path selection.
[Check](../../.github/workflows/check.yml) owns PR job order and failure handling.
A manual Selected checks run uses the PR target selection and single Linux job for its chosen diff. Set `full_selection=true` to run the broader Linux selection, or pass `linux_targets` and `native_targets` to name the cases to replay.
[Promote](../../.github/workflows/promote.yml) runs broader qualification on main; see [landing cadence](release.md#landing-cadence) for what must pass before release.

Read the affected subsystem’s [required evidence](../../VERIFICATION.md#contract-index) for behavior the selected checks must demonstrate.
Build or dependency changes need manual empty-cache evidence.
Live provider checks require opt-in.

The verify-rui feature map is policy input: `test_verify_rui_map.py` checks that every named frame belongs to one linked feature recipe with the required sections.
Changes under `.claude/skills/verify-rui/features/` use the normal policy lane so documentation classification cannot skip this check; local feedback also selects it for those files and `scripts/frames.json`.

Syntax checks, probe compilation and unrelated product tests do not qualify a resource claim.

## Composed gates

[Build targets](../../build.zig), the [composed fixture driver](../../tests/integration/check.sh) and the workflows define what runs.
Required functional assertions stay required when their fixture changes.
Run the unsplit `zig build check-full` for single-machine isolated latency or release evidence.
In Promote, the required installed-release upgrade job owns the fresh detached-startup check on the qualified Linux and macOS executables. The Linux check uses the same macOS-shaped temporary path as the caller suite. Standalone checks still run their own startup fixture.
Serial execution reduces unrelated load but does not establish scheduler order. Use owner-visible outcomes or handshakes for ordering claims.
Fixture elapsed-time logs measure fixture cost. Isolated latency, CPU time and speedup require their own measurements.

## Renderer contracts

[Renderer contracts](../../.github/workflows/renderer-contracts.yml) run build targets in every promotion and on manual dispatch, never on pull requests: `renderer-contracts-selftest`, the synthetic `direct-pty` key matrix and Ghostty vectors, `direct-pty-controls` and `input-equivalence`.
No gate root imports their sources, and neither Selected checks nor merging requires them; a red result is a defect to fix, not a waiver.
Every promotion requires them, and a failing contract's suspects come from the batch.
Manual dispatch adds the [renderer mutation runner](../../tests/ci/renderer_mutation.py) for `test` and `test-logic`.
Only a promotion files issues.
Its anchors are checked per change: [`renderer_mutation_test.py`](../../tests/ci/renderer_mutation_test.py), run by the Selected `policy` job, requires each mutation's anchor exactly once in current source, so moving a protection re-anchors its mutation in the same change.

Injected PTYs are not physical keyboard, terminal-emulator or display qualification.

## Long witnesses

Long witnesses are explicit qualification steps outside `check` and `check-full`.
Run them apart from load-generating suites.
Changes to their build wiring or fixtures need both routine and long-step evidence.

| Witness | Required cadence | Retained or deferred evidence |
| --- | --- | --- |
| `zig build test-full` | Client response-wait, inactivity or timeout-default changes, relevant toolchain or platform changes, release qualification | The 61-second witness checks the production 60-second setting in real time. Routine runs report this one skip |

`check-full` alone does not claim exact-duration evidence.
Release evidence requires `check-full`, the long step and applicable platform and resource gates.
On a hosted promotion worker that selects both `test-full` and `server-delivery-integration`, the two real-clock witnesses run together from verified compiled inputs. Both full-duration assertions must pass.

Optional `cross-check-linux` and `cross-check-macos` compile supported and experimental architectures.
They are not native evidence or a support promise.
The Mac cross-build requires an Apple SDK.

## CI artifacts and caches

[Selected CI](../../.github/workflows/check.yml) cancels superseded PR checks per branch.
The release publisher is serialized and never treats cancelled acceptance as a pass.
Build caches hold compilation inputs and outputs, not acceptance.
All Zig unit Run steps bypass Zig acceptance caching, and Go tests use `-count=1`.
Cache-policy changes run [the fixed-seed execution regression](../../tests/ci/cache_execution.py) in promotion when the batch changed cache policy, never on pull requests.
Cache policy is the proof, the prune script and the cache publication policy module themselves, and changed non-comment lines that name a Zig build cache or `has_side_effects` in the build, the workflows and the setup action, whose caches are all build caches; any change to the `cache_execution` job counts too.
The plan never selects it for a pull request, so `admission` requires it skipped there.
Build-cache keys separate native tools, Apple SDK, architecture, dependency pins, scripts, source inputs and shard.
The native-tool identity names only tools whose output Zig's own cache cannot see. On Linux that is the OS release, architecture, glibc version, make and perl (`src/build_transport.sh` runs perl Configure and make, compiling with `zig cc`), never Ubuntu package revisions, so runner images that GitHub rolls out side by side share snapshots; macOS also names Apple clang, Xcode and the SDK, which that script compiles with.
Only `main` saves caches; PR jobs restore main's snapshots and save none, so PR caches never feed a privileged workflow or evict main's.
Setup restores caches and captures missing exact keys; an explicit `save-only` invocation of the same cache composite runs under `always()` after compilation, before long failure diagnostics.
The cache owner's `save-keys.cjs` derives publication keys from the setup and bounded work outcomes; it never overwrites an exact hit.
Only completed work is published under an exact key. The compiler download may save after later failure, but only after installation and version verification finish.
Except for the compacted Linux `compiled` snapshot, build and build-runner compilation that fails or step-times-out after successful setup saves under `<exact>-partial-<run_id>-<run_attempt>`, never under the exact key; failed setup/fetch publishes no compilation snapshot.
These partial keys match the existing prefix restore keys, report a non-exact hit, and therefore still run dependency fetch and the full build before publishing a complete exact key.
The same final publication owner sends every build candidate to [cache_snapshot.py](../../tests/ci/cache_snapshot.py). A missing exact Linux x86_64 `compiled` snapshot receives a save key only after successful compaction; partial candidates from failed or cancelled compilation receive no key, because they lack an authoritative current output set. Other platforms and partitions retain their partial-save policy. Compaction may remove superseded native CLI output directories. The same-run producer receipt must describe successful main LLVM compilation of the full gate, with the three current production CLI products installed; unit, partial, failed, narrower and PR producers skip compaction. Current executable content, every manifest input and all unknown output classes are retained. Optional upgrade/PR CLI classes are retained in full unless their current version is installed too. Only the five named CLI layouts and their exact `_zcu.o` companion are eligible, and their proven local owning manifests are invalidated before removing outputs. Global objects, C libraries, generated sources, test binaries and packages are preserved. Unrecognized state declines this build publication, while verified compiler and other eligible cache saves continue.
With the mark, compaction keeps only the linked outputs the publisher's own compilation read, so PRs restore about one generation, not every revision main built. Setup marks each restored local manifest unread (a fixed 1970 access time) after restat and before compilation, but only on main's Linux `compiled` publisher, and only when a probe shows that reads move access times. Zig reads a manifest whenever its step checks for a hit. Publication reads the access times before anything else reads manifests. A directory holding only native executables or shared libraries, their `_zcu.o` objects and in-directory aliases is removed with its owners when every owner is local and unread and no manifest input references it. C objects, archives, generated sources, global objects, packages, unowned and unknown outputs stay. If the mark missed a current installed CLI, publication is declined. Without a usable mark, only the five-CLI rule above applies.
Zero-length h files are Zig's never-finalized cache misses. Compaction retains and reports them, excludes them from owner/input/output provenance, and checks that they remain unchanged during the audit. Complete zero-input manifests still decode normally; any nonempty malformed manifest skips the entire compaction.

Linux `compiled` uses a v4 publication key and restores only v4 snapshots of its own dependencies and sources, then the v2 baseline seed; macOS `compiled` uses a v3 key, so its first combined build starts fresh rather than exact-hitting the rest-only snapshot. Maintenance retains the newest complete and partial snapshot per platform, partition and native-tool identity, and deletes PR caches and the rest. Maintenance logs deleted key identities and retained bytes per main cache group, so compiler-cache disappearance can be distinguished from scripted deletion.
The opt-in `cache_profile` workflow dispatch records the restored inventory and filesystem accesses, then compares the original and compacted main cache with unchanged and edited LLVM and PR producers. Each arm starts from the same main-only checkpoint and compares named compilation/cache statuses and verbose C/link invocations. It also streams before/after tar+zstd byte counts. Diagnostics disable publication; those profiles never enter main's saved LLVM snapshot. This experiment is compilation evidence, never test acceptance.
Package, previous-release and actionlint caches remain save-on-success, with the previous-release build and linter install required to finish first.
Shards configure and save the build runner after verified artifact restoration, before acceptance; tests still execute normally. On Linux Promote, ordinary caller groups without a live engine share a worker and restore once. Each group's original command, time limit and failure diagnostics still run. The execution partition, live engine groups and dedicated measurements have their own workers.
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
For the five-target PR batch covering human CLI, model picker, overview, portable logic and native units, with that same compile scope and no live MySQL requirement, one Zig graph compiles and executes the selected targets. Each target waits for its own prerequisites. The job requires both the policy verdict and fresh acceptance, and finishes the pinned dependency fetch before admission.
Linux x86_64 producers use eight Zig async job slots so subprocess waits do not serialize independent compiles. `-Dpr-ci` still selects the PR integration products.
Changes to the shared artifact producer select the full Linux build gate and Debug admission, which promotion runs with native macOS; a PR runs `test-logic` through the changed producer ([Two tiers](#two-tiers)).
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

[Cache maintenance](../../.github/workflows/cache-maintenance.yml) warms pinned native libraries for the CI baseline CPU (`baseline`), the Linux split producer partitions (`compiled` and `compiled-unit`) and macOS's single producer (`compiled`, all parts) after trusted main pushes that change dependency pins, native build scripts or cache setup. The workflow can also be run manually on `main` to fill caches after a build graph change.
The producer warmers run the same `build_artifact.py build` command as Selected checks and Promote, using `rest` and `unit` respectively with the full promotion core (`check-full`, `test-logic`, `admission-debug-integration`).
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
Required behavior, recovery and resource proof remains in the [canonical gates](#canonical-gates).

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
