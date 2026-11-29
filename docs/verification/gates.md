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
| Runtime behavior | Subsystem mapping below on the PR head for Linux main acceptance; Mac mapping and full Debug recovery on the exact main SHA before stable promotion. A skip is not evidence |
| Build or dependency | Linux `check-full` and mapped checks before merge; `typecheck-macos` in the scheduled or manual promotion batch that holds the change; macOS `check-full` in promotion; manual empty-cache acceptance |
| Resource owner | Comparable measurements and lifecycle evidence on applicable runners |

The executable minimum is [select_tests.py](../../tests/ci/select_tests.py), using targets from [build.zig](../../build.zig) and its modules under `build/`.
An edit to `build.zig`, `build.zig.zon` or a hub module (`build/product.zig`, the Rui every target builds, and `build/ci.zig`, the CI artifact handoff) selects the full build gate; an edit to another module under `build/` selects only the targets its `BUILD_MODULES` entry names, which include every target it defines.
PR CI selects against the immutable merge candidate's first parent (`HEAD^1`), not a moving `origin/main` or the branch-head tree.
Run it locally only to diagnose a CI red.
[Evidence](../../CODING_STANDARDS.md#evidence) owns cheap local feedback, opt-in diagnostics and evidence reuse. Local receipts never establish hosted acceptance.
The selector reads the import graph of the tree it runs on: Zig `@import` and `@embedFile`, and the Python imports and `src/` reads of `tests/integration`.
A changed file selects each unit root that compiles it and each process fixture whose scripts use it or whose driven owners (`FIXTURES`) reach it, and the Host's dispatch into them.
A changed production `src/` file also selects fixtures whose Python or shell scripts contain a literal (including f-string constant parts) present in that file's quoted or Zig multiline string bodies at base or head, limited to at least 12 stripped characters containing a space and occurring in string bodies in fewer than three production `src/` files in the selector's working tree (counted only for prose found in changed files).
A functional core listed in `src/logic_tests.zig` selects only its unit roots and the fixtures that name it as an owner.
`RULES` add what no import names: C sources, generators, non-Zig consumers and fixtures that probe an owner from outside.
A selection that holds every case `check` runs becomes `check`. A path that neither the graph, a rule, a documented owner (documentation, CI policy, the diagnostic list) nor a fixture stem names is unclassified: it selects `check` and every PR unit root (`test-native`, `test-store`, `test-logic`, `test-h2`, `test-pg`), so a dependency no owner declared cannot hide from the PR tier. An unreached `src/` file keeps its existing reason, with the same full set.

A changed `build.zig.zon` dependency selects the targets that link it, read from [build/link_table.json](../../build/link_table.json): the table records, for each build target, the dependency packages its artifacts compile or link, walked from the build graph by [build/link_table.zig](../../build/link_table.zig). `zig build link-table` rewrites it on Linux with default options (a non-default `-D` option, such as `-Dci-artifacts` or `-Dtarget`, changes which steps the walk reaches, so it is not a regeneration input); `python3 tests/ci/link_table.py fingerprint` checks in policy that its recorded inputs match the build files, the staleness guard. A dependency change adds only the PR unit roots and the CI-runnable targets (`CI_RUNNABLE` in select_tests.py) that link the changed package. A changed package the table does not record, or an unreadable manifest, selects the full PR set.
Promotion runs every fixture, so an edge the graph misses surfaces there and is added to `FIXTURES` or `RULES`.
Long, churn, full Debug and H2 targets follow their mappings, not an unconditional per-PR gate.

### Two tiers

The selection above is the main tier: promotion runs it, as do manual dispatches.
A ready PR runs the PR tier, which `fast_tier` in [select_tests.py](../../tests/ci/select_tests.py) derives from the same selection and [ci_plan.py](../../tests/ci/ci_plan.py) applies to `pull_request` events only.
The PR tier holds exactly these kinds of target and nothing else:

- The unit roots `test-native`, `test-logic`, `test-store`, `test-h2` and `test-pg` that the diff reaches through the import graph, `RULES` or asserted text. A selected whole-suite gate (`check`, `check-full`, `test` or `test-full`, including the fallback `check` for a path the graph does not know) becomes `test-native` and `test-logic`, or only `test-logic` when build inputs alone selected it (a changed `build.zig.zon` dependency adds the PR roots that link that package, see above): `BOOTSTRAP_INPUTS` in select_tests.py, the files the build reads beyond the import graph (build scripts and their modules, dependency pins and fetch, the compiler and cache setup action, and the CI producer that writes the zig command). `test-logic` still compiles and runs through the changed setup and producer. `test-store` runs only when the diff touches `src/store.zig`, `src/store/` or the unit harness that runs it (`UNIT_HARNESS` in select_tests.py: the generated test runner, the shard launcher and the test metadata reader).
- An integration fixture only when the diff touches that fixture's own script, executable or `FIXTURES` owner, or a shared Python helper under `tests/integration` that the fixture imports, directly or transitively. The importers of all changed helpers together count against `BROAD_HELPER_IMPORTERS` (30): at 30 or more, the PR adds none of them, so a fixture the diff reaches only through a broad helper still surfaces first in Promote, not on the PR. A deleted helper keeps the fixtures that still import it. The selector computes the importers from its import graph; no list is kept by hand.
- `mysql-wire-integration` and `measurement-check` only when the diff touches their own files (`PR_OWN_FILE_TARGETS` in select_tests.py, read through `own_patterns`): the MySQL wire client's test script or `mysql_wire_test.zig`; a Go file or `go.mod`/`go.sum` under `tests/qualification/`. A file that reaches one through a rule or the import graph does not run it on the PR.
- `deep-modules` and `deep-modules-test` whenever the selection picks them (`PR_SELECTED_TARGETS`): `deep-modules` for any production `src/` file, `build.zig`, `build.zig.zon`, `build/deep_modules.zig`, the tool's sources under `tests/ci/deep_modules/` or its allow file (`tests/ci/deep_modules.allow`); `deep-modules-test` for the tool's own files. The lint is a Debug host build with no LLVM and reads no git history: it judges only new findings and stale entries against `tests/ci/deep_modules.allow`, so shallow checkouts such as promotion's Linux shards run it as is. Promotion runs `deep-modules` through `PROMOTION_EXTRA_TARGETS`, and `check` runs it outside PR CI. Growth of the allow file is a separate policy check, [deep_modules_allowance.py](../../tests/ci/deep_modules_allowance.py), in the CI policy job (full history), not in the lint.

Every PR target runs on SQLite alone, with one exception: a ready PR whose diff changes a Store migration step, a `migration_*` input, the live check's `mysql_dialect_check.zig`, `testing.zig` or `mysql_testing.zig`, any code in `schema.zig` or `catalog.zig` (`SCHEMA_SOURCES` in release_numbers.py; only comment and layout edits are exempt), or Zig code whose new text calls `forEachEngine` or imports `mysql_testing.zig` (`mysql_leg_tests` in [select_tests.py](../../tests/ci/select_tests.py)) starts MySQL 8.4 in its job and runs against it `test-store`'s live migration check, one conformance suite, each changed Store source's tests and the Store test files that import a changed source; the rest of `test-store` runs on SQLite. `mysql_test_modules` in select_tests.py picks those tests and `store_shards.py` splits the run (`pr_mysql_migration` in [ci_plan.py](../../tests/ci/ci_plan.py), decided by `touches_mysql_migration` in [release_numbers.py](../../tests/ci/release_numbers.py)), because a broken MySQL migration step or MySQL leg otherwise first runs in Promote, after merge. Every other PR provisions no MySQL 8.4 or Postgres server, so `forEachEngine` skips its MySQL and MySQL-rerun legs and `test-pg` runs only its offline tests; the live MySQL legs of unchanged tests still run only in Promote. `mysql-wire-integration` is the one other exception that reaches MySQL on a PR: it starts its own MySQL 8.4 container through Docker, so it needs no job-level server.

A ready PR runs as one job, `linux pr` in [check.yml](../../.github/workflows/check.yml), instead of the policy job, the producers and the shard matrix.
It sets up once and requires `zig fmt --check` to pass. Its compile step then runs the policy checks ([checks.sh](../../.github/actions/policy/checks.sh), at lower CPU priority) beside one compile of only what its targets need, through [beside.sh](../../.github/actions/policy/beside.sh). The compile exit and policy verdict are recorded separately. When both pass, [run_selected.py](../../tests/ci/run_selected.py) runs the targets.
The policy checks run concurrently and report each check’s log and failure. The Python policy suite runs tests across worker processes while keeping shared module and class fixtures together. The two Store launcher tests that assert real deadline timing run in the parent after all workers finish; any group sharing their module or class fixtures runs with them, once, in discovery order. Failures in either phase do not prevent the other phase from running. Every policy check runs even after another fails. A policy or format failure still lets compile and the targets run and report, since they can still change the answer; the job fails at its end.
A branch that merged main gets only what its candidate's own diff selects: the PR tier does not compile every unit partition for the merge (see [release.md](release.md#landing-cadence)).
A compile failure stops the targets, and the first failed target batch stops the later batches and names their targets as not run.

A green PR therefore no longer proves:

- the composed `check` and `check-full` driver runs, ReleaseSmall deliverables and the deadline witness in `test-full`;
- any integration fixture the diff reaches only through a broad helper's import, `RULES` or asserted text, rather than through the fixture's own script, executable, `FIXTURES` owner or a changed helper's import below the cap;
- the Store unit partition for a change outside `src/store.zig` and `src/store/`;
- that the Store-reaching binaries (`test-native`, `test-store`, the integration product) still compile and pass after a change to build inputs alone, such as build.zig, the setup action or `build_artifact.py`; only `test-logic` runs through the changed path. A dependency pin change in `build.zig.zon` runs the PR roots that link the changed package;
- that every unit partition still compiles after a branch merged main, when the candidate's own diff does not reach them: a semantic merge conflict that breaks only a unit partition reaches main, and Promote bisects it to the merge commit;
- unit and fixture behavior against a live MySQL or Postgres server: the PR job starts such a server only for a Store migration change (see [Two tiers](#two-tiers)), so every other live leg runs only in Promote;
- everything [Promote](../../.github/workflows/promote.yml) alone runs: macOS, the per-agent Host memory gate (`host-memory`, on the release archive, never on a PR), the installed-release upgrade and renderer contracts.

Promotion proves those on main HEAD and names a failure's suspect commits; the owner accepted on 18 Nov 2026 that such a break reaches main first.

| Subsystem | Main-tier minimum (a PR runs its [PR tier](#two-tiers)) | Exceptions and notes |
| --- | --- | --- |
| Portable turn, request encoding, answer rendering | `test-logic` | Value transitions do not change native adapters |
| Native unit aggregate (`src/tests.zig`) | `test` | It is no product code; each file it newly lists selects its own owner's checks |
| CLI, client, preferences, provider selection | The fixtures that reach them, `admission-debug-integration` | Usually every case `check` runs, so `check` |
| Frontend consent, departure and submission recovery | `test-logic`, `test`, `admission-debug-integration`, `terminal-restoration-integration`, `canonical-failure-integration` | The import graph owns the exact mapping; the human CLI fixture composes the PTY cases |
| Store SQL owners | `test`, the fixtures that reach the Store, `dispatch-debug-integration` on both systems | The Debug failure-correlation subset checks saved provider bytes through reopen |
| Activity fixture, typed read client | `activity-integration` on both systems | Runs in `check` and `check-full`; select separately only without a composed gate |
| Preference privacy fixture and native actor | `preference-policy-integration` on both systems | Runs in `check` and `check-full` |
| Server, protocol, shared execution and scratch | The fixtures that reach them on both systems, usually `check` | None |
| Server admission or capture owner, admission fixture | Also `admission-debug-integration` on both systems | The routine Debug smoke does not cover the recovery matrix |
| Bash | `test`, Bash owner, lifecycle, recovery and caller targets; `test-logic` for `src/BashLifecycle.zig` | No general sandbox or power-loss claim |
| HTTP/2 client (`src/h2/`) | `test-h2`; `test-logic` for its cores `src/h2/policy.zig`, `dial_policy.zig` and `liveness.zig` | Runs in `check` and the `check-full` execution part. Its peer tests run over loopback h2c and TLS in process. Linux system trust takes the host's certificate directory only when it holds a readable subject-hash entry, tested over hashed, bundle-only, absent and all-dangling directories; overrides replacing that probe are tested with a fixture CA the host does not know. System trust against real servers is manual, on each platform (macOS SecTrust above all), and not a gate: `RUI_H2_LIVE_URL=https://api.openai.com/v1/models zig build test-h2` and `RUI_H2_LIVE_NEGATIVE=1 zig build test-h2` |
| Postgres wire client (`src/store/wire/pg*.zig`, `scram.zig`, `tls.zig`) | `test-pg`, available in opt-in local diagnostics, for `src/tls_client/` (its OpenSSL settings and trust, shared with `test-h2`) | Runs in `check` and the `check-full` execution part. Decode tests use bytes captured from Postgres 16 and RFC 7677's SCRAM exchange. On Linux CI the live tests run against `postgres:15` over verified TLS with SCRAM-SHA-256-PLUS and fail if it is missing (`RUI_TEST_REQUIRE_ENGINES=postgres`); elsewhere they run only when `RUI_TEST_PG_PORT`, `RUI_TEST_PG_PASSWORD` and `RUI_TEST_PG_CA_FILE` name a server. A pipeline deeper than the socket buffers is the driver's concern and is not covered here |
| MySQL wire client (`src/store/wire/mysql.zig`) and the Store's blocking connection (`mysql_connection.zig`) | `test-logic` and `mysql-wire-integration` (a PR runs the latter when its own files change), available in opt-in local diagnostics; also `test` for those two files and `tests/integration/mysql_server.py` | `test-logic` runs `mysql.zig`'s own tests, and `test` replays its captures through the connection over a socket. `mysql-wire-integration` runs `mysql_wire_test.zig` through the connection against a MySQL 8.4 server in Docker, over its Unix socket, plaintext TCP and verified TLS, and fails, never skips, without Docker. `mysql_server.py` holds the one image pin; this harness and `check.yml`'s dialect-check server both start the image through it |
| Session focus, feed, welcome and list tabs | `test-native -Dtest-filter=SUI-4 -Dtest-filter=SUI-17 -Dtest-filter=SUI-19 -Dtest-filter=SUI-44 -Dtest-filter=SUI-45` | Screen-seam owners for focus and Settings, activity and message layout, welcome lifetime, and clipped tab rendering and hit targets |
| Skills discovery, capture and immutable catalog instructions | Focused `test -Dtest-filter='skills '`, `test -Dtest-filter='inline '` and `skills-integration` | Scanner/parser/delta/resource and Store/admission/history/`/name` binding and skill-entry owners plus isolated real Host wire; native malformed filename case may skip on macOS/APFS, which rejects creating the fixture |
| Model and transport | `test`, `dispatch-integration`, `transport-h2-integration`; `test-logic` for `src/transport_policy.zig` | Live provider remains opt-in |
| Codex credentials | `test`, Codex, credential and Codex H2 targets; `test-logic` for `src/codex_credential_policy.zig` and `src/codex_token_wire.zig` | No real account login required |
| Product defaults (`src/product_defaults.zig`, `tests/integration/product_defaults.py`) | `test-logic`, `check`, `admission-debug-integration` and the startup-capacity targets on both systems | Every omitted-value surface consumes the module. `host-launch-integration` reads the module instead of copying values. `test-logic` pins the approved values |
| Native launch or descriptor and startup capacity | `test`, `host-launch-integration`, `descriptor-capacity-integration`, `codex-h2-integration`, `transport-h2-integration` on both systems | Composed gates cover the first three only |
| Shared `check.sh` driver | Driver tests and `check-full` once | Driver tests require exact fixture membership, overlap, batch drainage and failure propagation; native fixtures need not run again through `check` |
| Dispatch scenarios | `dispatch-integration` and `dispatch-debug-integration` on both systems | `dispatch_integration.py` owns scenarios; shared helpers live in `model_fixture.py`. Neither composed gate runs the Debug `failure-correlation` mode |
| Shared control, model and Host-process fixture helpers | `check`, both H2 targets and affected standalone Current or reply-delivery targets | `model_fixture.py` keeps all shared consumers. H2 and standalone consumers are outside the composed driver |
| Standalone Current, reply-delivery and login-signal oracles | Owning integration target; login signal on Linux only | Neither composed gate runs them. Changes to their helpers keep these targets |
| Canonical-failure oracle | `canonical-failure-integration` on both systems | Skip it when a composed gate is selected; the human CLI fixture runs all cases |
| Build, dependencies, bootstrap or the CI artifact producer | `check-full`, full Debug admission, long timeout and churn witnesses, relevant H2 and standalone targets, manual empty-cache evidence | Transport build, dependency pins and bootstrap select both H2 targets. The PR tier runs only `test-logic` for these, plus the PR roots that link a changed `build.zig.zon` package ([Two tiers](#two-tiers)) |
| Main admission, every ready PR | Successful plan and Linux aggregate on the immutable merge candidate, which on a pull request `admission` checks itself (`require_linux_parts.sh`; the `linux` job runs it for other events and is skipped on pull requests): Linux compilation and format and the [PR tier](#two-tiers) of the selected Linux unit roots and integration targets, on SQLite only, plus the live MySQL migration check when a Store migration step changed (the PR job starts MySQL 8.4 for it; it starts no Postgres server; `mysql-wire-integration` starts its own container). Normal changes also require policy. The PR tier runs nothing else: native Mac, `typecheck-macos`, the [upgrade check](../../.github/workflows/previous-release-upgrade.yml), [renderer contracts](#renderer-contracts), the cache-execution proof and the Linux-memory collector checks belong to promotion, which the plan in [ci_plan.py](../../tests/ci/ci_plan.py) routes them to. The owner accepted on 18 Nov 2026 that a Mac, upgrade or renderer defect now surfaces at promotion rather than on the PR | The conservative documentation lane requires explicit empty product selections and skipped policy, native and cache jobs. Admission requires the PR tier's Mac and cache-execution jobs to be skipped. Required admission runs before main |
| Scheduled promotion, every three hours | [Promote](../../.github/workflows/promote.yml) on main HEAD with empty inputs, when `stable` lacks it: a green record's archives are published, a red HEAD is skipped and the run fails naming its red run, otherwise the promotion tier below over the batch since `stable` | A failing job names each failed step's suspect commits in that batch from the selector's reach, without replaying, and files one `main-red` issue per cause listing them. The verdict and its run become HEAD's `main-qualified` commit status; a green HEAD is published as a release ([Scheduled promotion](release.md#scheduled-promotion)) |
| Promotion, scheduled or manual | [Promote](../../.github/workflows/promote.yml) publishes a commit whose green `main-qualified` record still holds its release archives, from those archives; otherwise it qualifies main HEAD: Linux and macOS `check-full`, `test-logic` and `admission-debug-integration` with the batch's selected targets, Linux `mysql-wire-integration`, the upgrade check on both systems, [renderer contracts](#renderer-contracts) and the per-agent Host memory gate (`host-memory`) on the linux-x86_64 release archive, which runs in the qualification tier and never on a PR; its table goes to the release notes. Cold release builds run first, beside the suites; the upgrade check and renderer contracts test those executables, and publication ships those exact archives | A failing job names each failed step's suspect commits over the batch since `stable`, without replaying, and files one `promotion-red` issue per cause (`main-red` when scheduled). A manual bisect (Promote's `bisect-step` dispatch) replays one named step across a range under a 90-minute budget and stops starting new replays when it runs out; a running replay finishes. A red `main-qualified` record refuses a manual promotion; when scheduled it is skipped, and the run fails naming the red run. Only a green qualification publishes a release and advances `stable` |
| Caller error coverage (`cli.zig`, `cli_args.zig`, `client.zig`, `preferences.zig` and root `caller_*.zig` under `src/`) | `python3 tests/ci/caller_errors.py`, the prepush driver and CI policy | Caller-facing CLI modules cannot use raw `@errorName`; every literal production error reference or declaration in that inventory needs a catalog mapping or an existing pending entry. The trusted `origin/main` pending set only shrinks; first rollout bootstraps from the same trusted CLI-owned sources and the exact pinned Zig standard library. Closed inferred sets also fail compilation through `caller_error.of`; unmapped errors widened from other owners remain `internal_unexpected`, exit 1 (unclassified), without extending the CLI inventory. |
| CI policy | Selector tests, workflow validation and `test-logic` on both runner architectures | Exercise actual CI bootstrap. The policy job (on a ready PR, the same [policy action](../../.github/actions/policy/action.yml) inside `linux pr`) runs every `tests/ci` test except the self-checks in `POLICY_SELF_CHECKS` ([select_tests.py](../../tests/ci/select_tests.py)), each of which runs only when the diff changes a file it reads. Only a pull request skips a self-check: a scheduled run, Promote and a manual run run every module. A module is declared only when every repo file it reads is named by a path in its own test file; `test_repo_paths_read_by_each_module_match_its_inputs` in [test_selection.py](../../tests/ci/test_selection.py) checks the declared modules' path literals against their inputs, and a module that reads through a helper always runs |
| Client locality (Zig client production import closure and named client sources, and `clients/ts/src` excluding generated `wire.ts`) | `python3 tests/ci/client_locality.py`, prepush and CI policy; `test_client_locality.py` tests the scan and ratchet | Production source scans reject named Host rule owners outside the existing allowlist. Exceptions only shrink against trusted `origin/main`; the first rollout accepts the initial list when no baseline exists. |
| Deep-module allowance growth (`tests/ci/deep_modules.allow`) | `python3 tests/ci/deep_modules_allowance.py`, prepush and CI policy; `test_deep_modules_allowance.py` tests the ratchet | For `field-leak` and `shallow-module` the entry count may not exceed trusted `origin/main`'s; for the circle lints (`module-cycle`, `tangle`) the total member count may not, so splitting a circle passes. Renames and file moves keep the counts and pass. A lint that the merge base's `tests/ci/deep_modules/Diagnostic.zig` does not have yet is new, and its first entries are a baseline, not growth. The check bootstraps when the file is absent at the merge base. |
| Provider locality (any Zig under `src/`) | `tests/ci` unit tests, which run [test_provider_locality.py](../../tests/ci/test_provider_locality.py) | Core production code imports no sign-in file, names no ChatGPT header, ChatGPT endpoint or OpenAI error code, and names no provider by its tag (`Provider.codex`, `.openai =>`); tests and comments are blanked first. The owners are listed in the script. Its `ALLOWED` set holds two exceptions: `provider.zig` names the ChatGPT account and FedRAMP headers in the transport's own Host field list, and `store/sqlite_tests.zig` switches on a provider. `test_every_allowance_is_still_needed` fails when an exception no longer matches its file. Text checks: a renamed header or a code spelled another way passes |

`test-logic` compiles `src/logic_tests.zig`, which includes answer-rendering tests absent from `src/tests.zig`.
Neither composed gate covers that root, so run it with a selected composed gate.

The verify-rui feature map is policy input: `test_verify_rui_map.py` checks that every named frame belongs to one linked feature recipe with the required sections.
Changes under `.claude/skills/verify-rui/features/` use the normal policy lane so documentation classification cannot skip this check; local feedback also selects it for those files and `scripts/frames.json`.

The compiler and dependency setup action is bootstrap, not CI policy.
An unavailable selection base is an error.
PR selection uses its recorded base and immutable merge candidate.
Ready normal changes retain policy and the Linux aggregate even for a narrow diff. A pull request runs the plan, `admission` and, for a ready normal change, `linux pr`; it never runs `mac_runner`, the Mac jobs or the `linux` job, since its plan selects no native target and `admission` checks the Linux parts itself.
Only an explicit documentation classification or draft plan can omit policy; an empty target list alone cannot.
The Linux aggregate always checks the plan's selected parts or exact skips.

Qualification Go changes select `measurement-check`, and a ready PR runs it when its own Go files change ([Two tiers](#two-tiers)).
Changes to the CLI configuration surface (CLI grammar and client, creation defaults, the wire protocol and `openapi.json`, and Host configuration admission) select it too: its configure contract runs the measurement runners' `session configure` call and a replay of its saved record against the current Rui, so drift fails in the PR that causes it rather than in the next campaign.
Linux-memory Python or C changes also run the collector unittests and compile the diagnostic probe on Linux in promotion.
Other qualification changes state manual syntax or compilation requirements.
Stored historical results select no product suites.
Syntax checks, probe compilation and unrelated product tests do not qualify a resource claim.

## Composed gates

`check` runs formatting, ReleaseSafe native tests and process integrations, a Debug artifact and recovery smoke, ReleaseSmall deliverables; on Linux it also runs `rsql-table`; promotion does not, since [statement-table.yml](../../.github/workflows/statement-table.yml) regenerates the table daily (a stale table costs compile time, never a release).
Required functional assertions stay required when their fixture changes.
Native, Store and process suites run concurrently, except short-deadline Host-startup and Debug smoke cases, which follow the parallel batch.
The native and Store unit roots each compile once and run as four concurrent processes through [the shared shard launcher](../../tests/ci/store_shards.py); each process retains its own 1200-second deadline.
Store shard zero first runs the seven tests that change MySQL server-global settings, the two long admission-history fixtures and the exact session Handler-read comparisons under an exclusive socket lease, then releases the other shards. The history fixtures retain their 300-second test deadline and avoid competing MySQL clients during setup/replay. The Handler tests read the Store connection's session counters; their exclusive window also excludes peer DDL that could add internal dictionary reads through shared metadata caches. The existing obligation comparison keeps its warm-up and strict equality. Native and live MySQL process fixtures share the ordinary phase.
[Native unit roots](../../tests/ci/unit-roots.md) owns timing-based assignment, MySQL isolation and record aggregation.
Explicit `-Dtest-filter` runs retain one filtered aggregate process.
The Debug smoke covers streamed-capture failure and recovery, Store-lease exclusion, committed-but-lost Message replies, changed-source capture preservation and same-key configuration and Message replay after a Host crash.

Human CLI caller, renderer, terminal-restoration and canonical-failure cases run as separate parallel peers in `check` and the `callers` partition.
The driver waits for every peer before isolated cases and fails if any peer fails.
The unsplit serial gate retains its original case order and assertions.

`zig build check-full` runs the native/Store unit group before its serial process integrations, after formatting and production builds.
Within that group the four native shard processes and the four Store shard processes overlap (eight processes), with the same per-process deadlines and MySQL isolation as `test` and `check`.
Selected CI runs it on Linux for build or dependency changes. Promotion and Selected checks native diagnostics run both partitions in one macOS job; manual qualification runs the unsplit gate on request.
Run the unsplit default locally for release qualification and isolated process-latency claims.
It is not an every-edit gate.
Serial execution reduces unrelated load but does not establish scheduler order; use owner-visible outcomes or handshakes for ordering claims.

Linux Selected CI runs the full gate as `-Dcheck-part=execution` and `-Dcheck-part=callers` on two isolated runners at the same revision. Promotion and Selected checks native diagnostics run those partitions sequentially in one macOS job.
Both must pass.
The execution partition overlaps the native/Store unit group with its serial process fixtures; the unsplit gate finishes the group before starting those fixtures.
Their disjoint fixtures cover the full gate once; callers run Host-process, allocator, launch and Debug smoke cases serially after the parallel batch.
[qualification.py](../../tests/ci/qualification.py) packs other Linux targets so a Selected run never exceeds ten shards.
A long gate (`check`, `check-full`, `test`) runs alone, and beside one the short targets share three shards: they end inside the gate's run, so more shards would only repeat setup.
Only non-promotion manually dispatched runs whose diff touches no strict path rerun a failed batch once and report both results; a pass after the rerun is a flake to fix.
Ready PRs, promotions and the documentation lane never rerun, except a batch that failed only on [listed flakes](#listed-flakes).
Qualification keeps one job per target, except macOS: all native work runs in one hosted or Mac job (`check-full` whole, with the remaining targets and `test-logic`), so a macOS run pays one queue, setup and artifact restore.
Composed gates, long witnesses, launch, Debug admission, reply delivery, H2 and UID-wide Upgrade stay isolated from other target batches.
Within the macOS job, independent acceptance commands overlap through Zig's existing DAG scheduler, and its isolated batches run one after another.
The shared build CI owner checks their exit status and keeps execution fresh while buffering combined output on stderr; inherited terminal I/O would hold Zig's global stderr lock.
Compilation, generated outputs, explicit I/O checks and Zig test protocols keep their existing owners.
The compiler-backed acceptance regression runs explicitly in the existing compiler-equipped `cache_execution` job alongside the warm-cache execution proof; its explicit `ACCEPTANCE_INPUTS` also select that job and focused local feedback, while it stays outside the five-minute Python policy suite.
A Selected checks dispatch can supply a JSON `linux_targets` array to replay specific Linux targets, for example `gh workflow run check.yml --ref BRANCH -f base=BASE_SHA -f 'linux_targets=["overview-integration"]'`.
The named targets use the existing producer, matrix and acceptance owners. The focused Linux dispatch skips diff-selected cache execution, Mac typecheck and Linux memory checks.
To specify native macOS targets, supply a JSON `native_targets` array. The two inputs can be combined. Either input disables retries and quarantine.
The `linux` and `macos` statuses fail if any selected job fails or is cancelled; on a pull request `linux` is skipped and `admission` runs the same requirement.
A failing aggregate names each failed job of its run and whether infrastructure or a check failed it ([failure_cause.py](../../tests/ci/failure_cause.py)), so a red never reads only as an exit code.
Use unsplit `zig build check-full` for single-machine isolated-latency or release evidence.

Driver `fixture passed: exit=0 elapsed=1.234s` records (`failed` on nonzero exit) attribute fixture cost, not CPU time, isolated latency or speedup.

Use explicit gates, not hold durations, for race ordering.
Artificial shared setup or pair deadlines and prelaunch fit reserves are not routine prerequisites.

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
Shards configure and save the build runner after verified artifact restoration, before acceptance; tests still execute normally.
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
Promotion, release and default local builds retain Zig's default backend.

Each platform builds its target closure once with `ci-build -Dci-targets=...`.
A ready PR's single `linux pr` job instead compiles its closure in place with `build_artifact.py compile` and transfers no artifact. It restores, read-only, the Linux `compiled` snapshot that main's `linux_build` producer publishes (setup's `cache-part`), keeping the package sources setup restored.
Linux x86_64 producers use eight Zig async job slots so subprocess waits do not serialize independent compiles; this also applies to promotion's LLVM builds, while `-Dpr-ci` remains exclusive to pull requests.
Changes to the shared artifact producer select the full Linux build gate and Debug admission, which promotion runs with native macOS; a PR runs `test-logic` through the changed producer ([Two tiers](#two-tiers)).
On Linux, when the selection compiles the single-threaded unit test binary alongside other gates, one producer builds only that binary (`-Dci-part=unit`) and another builds the rest (`-Dci-part=rest`); build.zig refuses a split whose selection never reaches the unit compile. macOS never splits: one producer builds every part (`-Dci-part=all`).
[build_artifact.py](../../tests/ci/build_artifact.py) transfers the executables and pinned package sources through immutable same-run artifacts that expire after one day.
Workers accept either one whole part or exactly the unit and rest parts, with disjoint executable inventories that together match the extracted tree, and verify each exact artifact ID, archive digest, run, source and tree, an attempt no later than their own (a rerun of failed jobs keeps its passed producer's artifact), platform selection, OS, architecture, compiler digest and executable hashes before use; runner image versions are logged, not compared.
Extraction rejects traversal, special files, hardlinks and symlinks.
On any mismatch or rejection the worker discards the artifact, fetches pinned packages and compiles its own checkout with `ci-build`, stating why; a failed local fetch or compile stops the worker with its exit status.
The receipt records compilation, never a test result.
Gates then execute through the existing driver with `-Dci-artifacts=.zig-cache/o/ci-compiled`.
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

[Cache maintenance](../../.github/workflows/cache-maintenance.yml) warms production compilation (`baseline`), the Linux split producer partitions (`compiled` and `compiled-unit`) and macOS's single producer (`compiled`, all parts) after trusted main pushes that change build, dependency or maintenance inputs.
The producer warmers run the same `build_artifact.py build` command as Selected checks and Promote, using `rest` and `unit` respectively with the full promotion core (`check-full`, `test-logic`, `admission-debug-integration`).
The warmers retain their 120-minute job budget and have a derived 92-minute compile step. Baseline stays at 30 minutes, runner maintenance at 15, previous release at 45, Linux unit/typecheck at 15, cache proof/codegen at 20, ordinary Linux shards at 35 and Renderer contracts at 45. A job that absorbs others may take a budget up to the sum of the budgets it replaces, and no other existing budget rises. The macOS producer absorbs `macos_build_unit`, so it rises from 60 to 90 minutes (120 is the sum), and its compile step from 32 to 62 minutes (the same 28-minute setup and save allowance). macOS suites absorb the three former suite rows, so the job rises from 35 to 60 minutes (105 is their sum) and its native step to 45 minutes. Only the measured, sufficiently long jobs receive derived work-step deadlines.
A build partition restores its own newest snapshot, for the current dependencies first and then across a dependency repin; a partition with neither, such as one only pull requests run, starts from that baseline for the current dependencies, and no partition restores another's snapshot.
It also compiles the build runner on six Linux slots and one Mac, so test shards on the CPU models those slots drew restore it from main.
Cleanup keeps main's newest complete snapshot per platform, partition and native-tool identity, per build-runner CPU model, of each platform's compiler and of the package set, and removes every PR cache; these are targets, not a quota. It separately keeps at most the newest partial compilation snapshot per platform/partition/identity or runner CPU prefix, so a partial cannot evict the retained complete snapshot.
Warm compilation snapshots are not test acceptance. Cleanup waits for all maintenance publishers, including the previous-release warmer.
Maintenance also builds the pinned previous release per platform for the read-only upgrade check.
The API-only cleanup job runs trusted main code with cache-deletion permission and consumes no producer code, caches or artifacts.

CI uses standard `ubuntu-24.04` and Apple Silicon `macos-15` runners, plus `ubuntu-24.04-arm` for the Linux arm64 release build and the optional [self-hosted Mac runner](#self-hosted-mac-runner) for eligible Selected checks, including promotion's, with no paid host or storage expansion.
Free eligibility does not prove capacity; report the actual runner outcome and do not raise paid spend silently.
Apart from the shard rerun above and a [listed flake](#listed-flakes)'s rerun, test execution has no automatic retry.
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
