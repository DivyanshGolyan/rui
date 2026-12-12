# Native unit roots

`test` compiles two ReleaseSafe roots in parallel from the canonical
`src/tests.zig` aggregate:

* **native**: all non-`store.` tests;
* **store**: every `store.` test, including migration/dialect acceptance.

`test-native` and `test-store` run their respective roots independently;
`test-native` also runs the renderer-allocation actor and signal-stack probe
that `test` runs. With `-Dtest-filter`, either runs the single filtered
aggregate. Selection follows each root's import closure, conservatively using
the entire aggregate for native. When both are reached, selection emits `test`
instead of the pair.
Native tests that call the Store's engine-conformance seam also keep `test`
for native-only changes in their import closure, so their MySQL pass runs in
Linux CI. Drafts run the roots a change reaches on Linux too, as review does;
shared Store inputs select both roots, as `test`, in either phase.
The Store root supplies the verified live MySQL dialect record in Linux CI.

The value-only `url` module owns URL parsing and host bounds. Native, logic
and semantic-check roots import the same module instance as their HTTP/2 and
TLS modules, so URL types are never compiled into two modules in one binary.
The import-architecture test lists this named value module among its module
roots; path-only traversal cannot follow its shared named import.

Module ownership preserves each module's process globals. Native and Store
execute concurrently. The Store root compiles once; `test-store`, `test`, `check`
and the `check-full` execution part run that binary as concurrent shards through
[store_shards.py](store_shards.py). Its single default shard-count constant is
four. `check` enters `host_process.py` before the launcher for each root. The
launcher gives the native process and each Store shard its own **1200-second
deadline**; `run_selected.py` retains its existing per-process `--test-timeout`.
Each peer reports its result, and a failure still waits for the other peers.
Failures use the stock Zig per-test envelope with the actual binary command,
so `report_issue.py` remains the failure-attribution owner and prepush can rerun
the named test in its registered root. Assertions retain their error, signals
retain their signal, and test and process deadlines are distinct. Captured
terminal diagnostics are indented once to prevent duplicate causes; cancelling
a peer does not blame the test it happened to be running. A failure before any
test starts is reported as a unit-root gate failure.

Each successful shard logs its five slowest completed tests using the launcher's observed start and end markers. These timings include scheduling and can undercount tests whose markers arrive in the same read; they identify candidates for controlled measurement, not standalone benchmarks.

The generated runner embeds the committed per-test seconds from
[unit_test_times.json](unit_test_times.json). The partition owner in
`src/unit_test_partition.zig` assigns the complete owned name list at runtime,
using longest-processing-time-first greedy assignment with deterministic ties.
The exclusive prelude delays every shard equally, so its durations do not count
against shard zero's ordinary-work load; all four processes share the work after
that prefix. Tests absent from the timing file use a stable hash shard and the median
recorded duration as their weight; removed tests contribute no work. Metadata
and test execution use the same selection. The native root uses the same launcher
and the same owner, with its own entries in the same file (`store.` names are the
Store root; every other name is native). Tests that the owner has no timing for
are hash-placed and charged the median of that root's own entries, so one new test adds at most
its own weight to any shard's imbalance before LPT rebalances the known tests.
Without `RUI_UNIT_SHARD=i/K`, the
binary exposes its complete root, preserving unsharded measurements and
inventory comparisons. Explicit `-Dtest-filter` runs retain one process.

Seven MySQL tests change server-global admission settings or packet limits.
The partition owner also isolates the native obligation and creator rollup read comparisons. The
obligation test requires equal reads separately on `turn` and `admission`,
the tables it grows. It observes the private schema through `performance_schema`
on a separate fixture connection and calibrates each counter with a primary-index
scan. The creator rollup test
uses `SHOW SESSION STATUS` on the Store connection. Its counters include
internal data-dictionary reads, which peer fixture DDL can induce through shared
metadata-cache churn. The owner pins these nine tests to shard zero and places them first
in that process. The launcher holds an exclusive lease on the shared MySQL socket
until the stock runner starts shard zero's first ordinary test, after the settings
are restored and the Handler comparisons return. It then starts the other three shards and
downgrades to a shared lease. Native, the TypeScript settings process tests and the live settings/Host-status fixtures
also hold that shared lease, so they can overlap all ordinary Store tests.
A source-domain test checks that every server-global mutator belongs to this
prelude. The compiled inventory checks both Handler comparisons run first, and
balances the two pooled history fixtures with ordinary work for K=1..8.
The read tests compare the small and large populations with strict equality
after a warm-up. No extra Store test process or binary is needed.

The launcher's process-specific MySQL namespaces isolate dialect-check schemas
between native and every Store shard. The fixed-name MySQL session tests stay together on Store shard zero; dialect and migration tests use the process namespace and participate in balancing;
conformance accounts are named per process too. The existing MySQL test
allocator uses server-side locks to prevent different processes from leasing
the same conformance database. Each Store shard writes its own dialect record;
the launcher merges their counters into `RUI_TEST_MYSQL_RECORD.accepted`
(`live_engines.accepted`) after all shards pass, and only that file decides
`live_engine_step.py verify mysql`. Any other process that inherits the variable
writes `RUI_TEST_MYSQL_RECORD` itself, which verify ignores.
Each native shard writes `RUI_TEST_MYSQL_RECORD.native-<i>`, which is informational
only: a shard that never opens MySQL writes none, so the launcher does not merge native records
into the acceptance record and cannot let them replace Store evidence.
Filtered aggregate runs keep the original record path and a unique namespace, so
they write no accepted record.

Compiler filters reduce sema/codegen, but Zig always includes anonymous tests
and matches filter substrings anywhere in a name. A generated adaptation of the
**installed stock runner** exposes only its root's exact owned subset, both in
terminal mode and in the build runner's metadata/index protocol. No runner is
vendored. `module.test.` compiler filters avoid the especially costly `tests.`
substring collision with `store.tests.`. Nested container tests use a safe
literal-name superset; runner ownership resolves overlap. Source enumeration
tracks file contents and directory additions. Discovery imports must be eager
in the aggregate: a module imported only inside an excluded named test body is
not discovered merely because its compiler filter exists.

For local edits, `zig build test-logic-dev -Dtest-filter='only tui_keys binds keys to actions'`
runs the matching tests in `src/logic_tests.zig` in Debug mode. Repeat
`-Dtest-filter` to select several names in one build. The target requires
nonempty filters and fails if none match a named test. It skips the separate
`unit-http1` and `unit-url` suites. Use `test-logic-only` for ReleaseSafe
verification with both suites.

For native and Store edits, `zig build test-native-dev -Dtest-filter='input capture retains exact ordered ranges'`
runs the filtered `src/tests.zig` aggregate in Debug with ReleaseSafe SQLite.
It skips the separate renderer, signal, and OS checks. Use `test-native` or
`test-store` for verification. When you repeat a filter on either Debug target,
one named match is enough for the whole run. Run each filter separately if you
need to confirm that each selects a test.

Explicit `-Dtest-filter` invocations retain the original single `test` binary,
full debug info, filter behavior and globals. This also preserves
renderer-mutation reproduction and cache-execution probes. Their `test`,
`test-logic` and `test-full` runners are the stock runner adapted to fail when
the filter leaves no named test: anonymous discovery tests always compile, and
a module imported only by excluded tests contributes none of its own, so an
empty run would otherwise pass. Each step checks alone, so a filtered `check`
fails unless the filter names a test in both `test` and `test-logic`: filter
the step that owns the test, such as `zig build test-logic -Dtest-filter=X`. `test-full` retains
its separate aggregate/default witness and `RUI_TEST_EXACT_INACTIVITY=1`; normal
unit/check runs force `0`. The complete aggregate also remains the macOS
semantic/type-check root.

Unfiltered **Mac unit roots** omit DWARF. The native CI producer compiles these
two Zig unit roots in Debug with runtime safety checks. Both link the ReleaseSafe
SQLite library for the Store fixtures. Local and
filtered runs retain ReleaseSafe, and filtered reproduction includes DWARF.
The ReleaseSafe product actors still run the native process and release suites.
Stack trace/codegen probes, logic tests and the deadline witness keep their
existing modes and symbols.
The existing separate macOS
unit producer and all PR/stable/qualification target names remain unchanged.
Artifact receipts validate both independently named executables.

## Verification and measurements

Refresh the timing file against CI's MySQL 8.4 service, with its required-engine,
socket, password and record environment, as a non-root fixture user. Each root is
measured separately; `measure` replaces only that root's entries and keeps the
other root's, so a removed test drops out of its own root only:

```sh
python3 tests/ci/store_shards.py measure PATH/TO/unit-store-store_tests \
  --timeout 1800 --output tests/ci/unit_test_times.json
python3 tests/ci/store_shards.py measure PATH/TO/unit-native \
  --timeout 1800 --output tests/ci/unit_test_times.json
```

The measurement command runs the complete Store root in terminal mode. Its larger
measurement budget allows a complete baseline when the unsharded root exceeds
1200 seconds; normal shard execution retains its 1200-second deadline. Existing
split-compilation measurements below predate runtime sharding and do not
establish its speedup; compare unsharded and concurrent Store wall times on the
same machine with the same engine settings.

Measurements were run as non-root `tester`, Zig 0.17.0, Linux x86_64, four
2.10 GHz Xeon cores, 15 GiB RAM, no swap. LLVM is a Linux stand-in for the Mac
configuration, **not** a measured native Mac result. Packages were already
available; cold runs emptied both local and global compiler caches. Linux
self-hosted retains DWARF; LLVM-after uses the Mac unit-only DWARF policy.

The two-root choice trades a small wall-time difference for substantial memory
headroom: an exploratory three-root LLVM split took 397 s / 7.02 GiB aggregate
peak RSS, versus two roots' 425 s / 5.48 GiB. Those exploratory layouts exposed
lazy-discovery omissions; the final canonical imports fix those omissions.
They are performance-selection measurements, not the final coverage proof.
Three concurrent LLVM optimizers leave insufficient room on a 7 GiB runner.
The two-root split does **not** establish the desired less-than-half Mac job
time; a native Mac measurement is still needed, and repeated common Zig helper
compilation limits the speedup. Do not infer a native Mac time from Linux.

The completed cold benchmark (November 6, 2026):

| Configuration | Before producer wall | After producer wall | Before/after unit compile window | Before/after aggregate peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Linux self-hosted, DWARF retained | 468.8 s | 426.5 s | 199.7 / 178.5 s | 2.13 / 3.36 GiB |
| Linux LLVM | 976.4 s | not run after scope cut | 695.5 s / — | 5.79 GiB / — |

The cold baseline is the original stacked `b8382a1a` tree (1,906 tests); the
completed after measurement is `a8647bcf` plus this split (1,908 tests, including
two added upstream startup tests). Fresh shared transport/translation/C
builds and build-runner bootstrap are included in producer wall time; unit
window starts at the unit compiler invocation. Peaks sum descendant RSS sampled
at 0.5-second intervals; maximum single-process `ru_maxrss` was 2.16 / 1.90 GiB
for the self-hosted before/after builds. Both final roots compiled concurrently
in 163.4 and 178.5 seconds. This is an 11% unit-window reduction (9% producer).

For context only, the later `a8647bcf` monolith's cold unit compile with cached
C/shared dependencies took 658.7 s using LLVM (659.7 s producer, 5.69 GiB
aggregate peak), versus the earlier two-root **exploratory** 425.3 s / 5.48 GiB
layout with the Mac DWARF policy. That layout lacked five lazily discovered
word-search tests; its coverage is not the final proof. No further LLVM timing
was started after the user's scope cut. The next performance measurement is the
combined macOS producer (`macos_build` in check.yml), which now compiles both
partitions in one job.

After fetching/rebasing onto `50f450cb` (which includes newer wire changes),
baseline and split are rebuilt for correctness only, without new timing runs.
The final metadata comparison is **1,930 = 1,370 native + 560 Store**, with
identical complete name counters (no dropped, extra or duplicate occurrences).
SHA-256 of the sorted names joined with `\n` (no trailing newline):
`0e840ca23af9f583ccc9d8d184d694567f162b220f5d2a36e4e5da8c0abb380c`.
The earlier `a8647bcf` comparison independently matched all 1,908 names.

The split runtime at that revision used CI's pinned MySQL server with a tmpfs datadir and
`--innodb-stats-persistent=OFF`, required `sqlite,mysql`, the unchanged engine
credentials/record environment, non-root `tester`, and the actual check native
helper's then-shared 1200-second deadline. The local account needed its soft file
descriptor limit raised from 1,024 to its available 20,000; an earlier attempt
exhausted the lower fixture budget. No test assertions or skips were changed.
The CI Python harness suite at that revision passed 353 tests, with only the
explicitly opt-in compiler probe skipped (the initial probe was also exercised
during development). Generator, metadata, serial execution/shared-deadline and
multipart executable integrity regressions were included. `zig fmt --check
--ast-check`, shell syntax and `git diff --check` passed. The rebased full run **passed in 434.3 seconds**: native 1,368 passed plus
its two existing skips (macOS-only `path_helper` and the separate real-time
inactivity witness), Store all 560 passed; **1,928 passed, 2 unchanged skips,
0 failures**. CI's MySQL verification passed with `ddl=118`, `prepares=448`,
`probes=4`, `migrations=2`, `conformance=184`, and zero DDL/PREPARE refusals.
No new skip was introduced. Logs, exact JSON name lists and benchmark process
samples are retained locally in `/home/tester/unit-split-bench/`.

Recheck full inventories (including anonymous/nested names and multiplicities):

```sh
python3 -B tests/ci/unit_test_names.py BEFORE/test-tests \
  AFTER/unit-native-tests AFTER/unit-store-store_tests
```

`--dump` exports raw names. The comparison uses counters, rejecting drops,
additions and duplicate occurrences. The opt-in compiler/protocol fixture also
covers anonymous discovery, nested containers/directories, overlapping filter
text and an import previously reachable only from a named test body:

```sh
RUI_TEST_ZIG_METADATA_PROBE=1 python3 -B -m unittest discover \
  -s tests/ci -p test_unit_test_names.py -v
python3 -B -m unittest discover -s tests/ci
```
