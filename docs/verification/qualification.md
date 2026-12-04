# Native qualification and demonstrations

## Hosted qualification

[Linux qualification](../../.github/workflows/qualify-linux.yml) runs full native gates on demand in isolated jobs.
[Scheduled promotion](release.md#scheduled-promotion) is CI's only scheduled run.
Full native and resource campaigns run through manual qualification on both platforms.

A later green run alone does not prove a recurring defect fixed; retain the counterexample and name the fixing commit.
Manual qualification reports only the requested SHA, not intermediate merges, and files no issues.
A failed, cancelled or skipped attempt is never a pass.
Missing evidence is not a pass.

[On-demand Mac qualification](../../.github/workflows/qualify-macos.yml) runs existing targets on `macos-15` VMs: `gh workflow run qualify-macos.yml -f ref=<revision> -f suite=<suite>`.
Gates execute fresh.
Replay a named case on one Apple Silicon worker with `gh workflow run qualify-macos.yml -f ref=<revision> -f witness=configure-current`. Use `configure-receipt` for the Configure receipt case.
With `-f promotion_run=<run-id>`, the replay checks the exact revision and verifies the release executable and observer from that main Promote run. Omit the run ID to build only the human CLI fixture inputs on the replay worker.
The job records the checkout and runner, executes the original case and retains available failure evidence.
Use the full suite to confirm the repair across the native gates.
A ref lacking the setup action, handoff tooling or targets fails rather than substituting checks.
Requested-ref qualification cannot publish shared caches (`cache-mode: read`); `contents: read` alone does not stop that. Enforced by tests/ci/test_selection.py.
Pinned actionlint 1.7.7 predates the policy key, so validation ignores only its top-level-key diagnostic for the workflows that declare it.

Hosted counters describe that VM, not a physical Mac; physical comparisons and desktop UI need hardware.
Live-provider checks need authorized credentials.
Hosted runs establish no power-loss durability, mixed-workload qualification or aggregate memory from Host-only evidence.

Resource campaigns run on request on both platforms, not per candidate.
Linux cannot qualify the macOS footprint counter and shared-runner pacing is unqualified, so the campaign is not candidate acceptance.
Its nonzero exits remain failures.

Empty-cache serial full acceptance is manual on both platforms; no automatic cold-build backstop remains.
Routine orb work is incremental rebuilding, the affected mapping and reproducing one failure; full, churn, long, credential and measurement campaigns belong in hosted qualification.
Keep timing-sensitive measurements on an isolated native machine when shared-runner evidence is invalid.

Stock Zig 0.17 no-save fetch ignores `--pkg-dir`, so [fetch_dependencies.sh](../../src/fetch_dependencies.sh) imports pinned archives in save mode. Use it on both platforms.
To reproduce a cold build from a clean source export without `zig-pkg`:

```sh
(
set -eu
test ! -e zig-pkg
export ZIG_LOCAL_CACHE_DIR="$(mktemp -d)"
export ZIG_GLOBAL_CACHE_DIR="$(mktemp -d)"
export ZIG_LOCAL_PKG_DIR="$PWD/zig-pkg"
mkdir -p "$ZIG_LOCAL_CACHE_DIR/tmp" "$ZIG_GLOBAL_CACHE_DIR/tmp"
bash src/fetch_dependencies.sh
zig build -Doptimize=ReleaseSafe -j2 --summary all
)
```

## Measurement and release evidence

Go is measurement-only; its version and modules are pinned in `tests/qualification/go.mod` and `go.sum`.
Before `zig build measure-*`, run `GOTOOLCHAIN=local go -C tests/qualification mod download`, then `zig build measurement-check`.
Classify unused, conditional and test declarations and remove obsolete interfaces.
Never label interrupted or unrun checks passed.

## Platform qualification

Run affected behavior and process-crash recovery checks natively on Linux x86-64 before main and macOS Apple Silicon before stable promotion.
Run resource comparisons when the resource owner or claim changes.
Record actual architecture, toolchain, platform skips and unavailable counters.
OS-crash, power-loss and general sandbox guarantees are outside scope; keep exact internal limits and best-effort external runaway and cleanup tests.
A known incompatibility needs an explicit response, not a hidden fallback.
Credential backend, account-preserving refresh and failed atomic save never fall back to plaintext or inherit credentials.
Same-user authorized Bash can access credential files.
Installer and startup checks use disposable HOME and checkouts; personal installations, Stores and credentials are not fixtures.

Call `canonical_fixture_root` from [host_process.py](../../tests/integration/host_process.py) once, right after creating a fixture-private temporary root and before deriving Store, Workspace or HOME. macOS `/var` and `/private/var` name one directory but differ under exact wire identity; keep intentional alias and security negatives raw.

Native PTY capture keeps the parent's slave open through output collection, caller reap and terminal-restoration checks, because Darwin can discard unread output when the last slave closes. Child exit alone is not completed capture; only intentional hangup and EOF controls release the slave before collection. These fixture lifetimes do not change product deadlines.

`python3 tests/integration/host_allocator_test.py /path/to/rui` runs in both composed gates.
Run workload correctness with allocator defaults enabled and disabled, and measure the uninstrumented binary separately: constructor probes prove startup order, not memory savings.
Record the macOS version and caller overrides; untested OS releases are not covered.

Run the provider fuzz campaign with `zig build test -Dtest-filter='fuzz provider' --fuzz=1K --summary all -j2`.
Native Mac live C-linked fuzzing fails at link with the stock Zig 0.17 compiler (missing `__sanitizer_cov_trace_*` hooks); seeded corpus and allocation passes on Mac are not a live-fuzz pass.

## Qualification workload and measurement boundary

These rules define the workload behind the [Host targets](../contracts/resources.md#resources-and-accepted-host-qualification-targets):

- **Capacity:** 100 model Operations live at once, each completing its original result and releasing scratch and custody, in two fill and drain rounds on one Host. Keep 1, 8 and 16 capacity baselines with independent payload, item, history-growth and failure checks. A 1,000-capacity model, Bash, Edit and mixed proof belongs to finished-product qualification.
- **Repeated work:** `zig build measure-repeat-work` runs 20 six-second waves on one Host across 100 stable Sessions. The 25,000,000-byte target applies to every wave. Snapshots (`heap --noContent -s`, `vmmap -summary`) after each drain are diagnostics, not additive counters; a missing tool is reported as unavailable, not zero. Retained-idle deltas need attribution before a stable-churn claim. Obsolete request encodings do not qualify.
- **Pacing:** 260-byte SSE records at nominally 30 events per second per stream (100 at capacity 100) across 60 seconds: exactly 1,800 or 6,000 events per stream, none dropped, delivery after all streams are ready. Delivery duration, achieved rate and gaps are diagnostics; a run with jitter qualifies only the observed workload. The 120-second collection bound is a test timeout, not a throughput promise.
- **CPU:** exclude the provider fixture from Rui totals but record it; its populations must drive representative transport allocations inside Rui. The first Host CPU read is no earlier than second 10 and the second no earlier than second 50. Divide by the interval from the first read's finish to the second read's start (at least 40 seconds), and finish the second read before any stream completes. Report both read brackets and the delivery duration; missing overlap evidence leaves average CPU unqualified. Measure complete-work CPU from admission through result audit and release without an idle tail; report tool or mixed CPU separately.
- **Controls:** keep 100 live model Operations before each control sample and replace cancelled work. Include exact interruption and Session stop, inspect saved outcomes and verify cleanup; keep inspection and import-contention checks. Report physical cleanup apart from acknowledgement, and retry discovery apart from dispatch.

Model-output runners keep JSON evidence and exit nonzero for failed, incomplete or target-miss verdicts. A miss needs an implementation or product decision; adding pools or rerunning until green does not satisfy it. Measure the Rui CLI and helpers separately from the Host target.

## Release demonstrations

`upgrade-integration` builds `rui-upgrade-release-fixture` from the current production sources; download failures are injected through a PATH-local curl without changing DNS settings.
Only the fixture's build identity differs; installation eligibility, publication, Host lifecycle and terminal code are the production owners.
`zig build upgrade-fixture` exposes the same native actor for focused terminal evidence without a network download or a stale tagged binary.
Run the restart-all suite alone with `python3 tests/integration/upgrade_integration.py REAL_RUI restart-all` as an isolated non-root user.
Discovery grants no absence without a verified free directory lock; a live unreadable socket is an operational failure.
A Host on another wire is observed through its own executable's `host status` and paused with `host pause --instance`; no per-wire Host-info decoder exists, and ordinary readiness stays current-wire only.
Staged installer commands delegate publication and PATH facts to the built executable, never to a second writer or an on-demand compiler (tests/ci/test_installer_boundary.py).

Fixture recreation under the [Store format policy](../contracts/store.md#store-format-and-upgrades) does not authorize changing user Stores; state packaging, state-path and credential-identifier obligations explicitly before release.
Independent native or Cloudflare walkthroughs add no embedding or cloud release requirement.
Keep evidence attached to the real owners and label remaining gaps before claiming release readiness.
