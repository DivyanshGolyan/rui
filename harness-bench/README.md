# harness-bench

How many coding agents can one small server run before they wait on the harness instead of the model?
[RULES.md](RULES.md) says what is measured and when a level passes.
[PROTOCOL.md](PROTOCOL.md) says how a harness is connected.

## Run it

Needs Linux, Python 3.12 or later and Go 1.24 or later.
Run from this directory.

The score is the most agents a harness keeps up with for 15 minutes.
Get it with one command:

    python3 -m bench climb --harness rui --box slurm --out /data/rui

`climb` is many runs.
A hold takes about 20 minutes, plus loading the agents' history first.
`find` and `hold` also run alone, so they can be separate jobs:

    python3 -m bench find --harness rui --box slurm --out /data/rui
    python3 -m bench hold --harness rui --box slurm --out /data/rui
    python3 -m bench score /data/rui

`find` uses seed `round-1-find` and adds agents in one run with short levels.
By default it grows by half from `--start` (100) to `--max` (5000).
For a repeat run, give `find` or `climb` the previous `score` and `broke_at` for the same harness and memory size in place of `--start`.
Use a fresh output directory.

    python3 -m bench climb --harness rui --box slurm --out /data/rui-next --previous 100 110

Both counts must be positive, increasing, at most `--max` and within 10% or one agent of each other.
The short search starts one step below the old score, then tries the old score and the count that failed.
If both pass, it tries 50% above the old score and one more step above that.
A step is about 10% or one agent at small counts. The search stops at the first failure or `--max`.
For example, `--previous 100 110` plans 91, 100, 110, 150 and 165.
This can save holds when capacity stays close to the last score.
If every short level passes or every level fails, holds continue beyond the short search as needed.
A stale estimate can cost extra holds.
Only fresh holds confirm counts. Run `hold` and `score` without `--previous`.

`hold` does the next hold, one per call: one run at one agent count, measured for 15 minutes.
Call it until it says `nothing left to hold`, which means there is a score.
If holds of one count were invalid too often, it says so instead and there is no score.
The holds use seeds `round-1-a`, `round-1-b` and `round-1-c`.
A count is held when two seeds pass there, and failed when two seeds fail there.
The first hold is at the count `find` last passed, or three quarters of the count it failed at if it passed none.
Seed `round-1-a` tries the neighboring count from the current short run if it is within 10% or one agent in the direction needed.
Otherwise it steps up or down by a factor of 1.2.
Once it has a pass and a failure above it, it narrows the gap to 10% or one agent.
Seed `round-1-b` then holds the best count, and then the failed count above it.
Seed `round-1-c` holds a count only when the first two disagree there.
If a count turns out the other way, the search goes on from it.
If you pass `--max`, pass the same value to `find`, `hold` and `score`.

A finished run is read from `--out` and not run again, so the same command resumes after an interruption.
A run that ends invalid is run again, up to three more times.
An adapter that exits before it is ready makes the run invalid and ends the command at once, unless memory killed it.

To run chosen levels once:

    python3 -m bench run --harness rui --levels 100,150,225 --box slurm --out /data/rui-once

Add `--hold` to measure each level for 15 minutes.

`run` exits 0 when every level passes, 1 when one fails, 3 when the run is invalid and 2 on a usage error.
`find` and `hold` exit 0 when their run finished, pass or fail, and 3 when it has not.
`hold` also exits 0 when nothing is left to hold, and 3 when it gave up on invalid holds.
`climb` exits 0 when it has a score and 3 when it has none.

`--set key=value` names a harness's programs, for example `--set rui=/opt/rui/bin/rui`,
or `--set codex=/opt/codex --set catalog=/opt/models.json`.
`--bin-dir` is where the load generator and adapters are built; a program already there is used as it is.
A load generator that writes another ledger version is refused; delete it so that it is rebuilt.
`--state-root` holds each run's harness data and agent files. An official run refuses btrfs and tmpfs.

## Harnesses

| Harness | Program to give it |
| --- | --- |
| `rui` | `--set rui=` a Rui release |
| `codex` | `--set codex=` a Codex release, and `--set catalog=` its `models.json` |
| `fx` | Node 22 with npm; the adapter installs the locked packages, fx's library `libfx` |
| `opencode` | `--set opencode=` an OpenCode release |
| `pi-durable` | Node 22 with npm; the adapter installs the locked packages |
| `claude-agent-sdk` | Node 22 with npm; the adapter installs the locked packages, Claude Code included |
| `null` | none; it answers at once, and shows what the bench itself costs |

## The box

The main table uses the default server with 4 vCPUs (two physical cores), 8 GiB of memory and no swap.
A separate 32 GiB table uses the same CPUs and rules for every harness, including Rui.
Use a separate `--out` and pass `--memory-gib 32` on every command for that table, including `score`.

| `--box` | Limit |
| --- | --- |
| `slurm` | The adapter is its own job step with the server's CPUs and memory. |
| `systemd` | The adapter is a transient scope with the same limits. Needs root. |
| `none` | No limit. The result is marked unofficial. |

For a limited run the benchmark checks the adapter's cgroup for the requested memory limit, no swap and both threads of each of two physical cores.
It refuses a run if any cgroup around the adapter limits memory further.
The load generator and runner use the remaining CPUs outside the adapter's cgroup.
At 5,000 agents they need two more physical cores and about 7 GiB, so ask Slurm for `-c 8 --mem=15G` for the main table or `-c 8 --mem=39G` for the larger server.

## What a run leaves

Each run has its own directory, `<seed>-<number>`, under `--out`, and `score.json` sits beside them.
`run` writes into `--out` itself.

- `result.json`: `format` and `size` (both must match to score or resume), `hold`, `passed`, `broke_at`, `broke_rule` and the reasons, and for each level the verdict, sensitivity, calls
  against the plan, delay of all steps and of tool calls, messages and finished turns apart, CPU per model call, memory, disk writes and pressure. It also records the measured limits,
  host and commit. If cleanup fails, `cleanup_errors` lists each failure. The run summary shows them separately from the verdict.
  [Rule 3](RULES.md#when-a-harness-breaks) says when a level fails on memory.
- `ledger/`: every model call and turn, and each level's rows, from the load generator.
- `samples.ndjson`: memory, CPU and pressure once a second.
- `adapter.log` and `loadgen.log`.

Each level line shows the agent count, the share of ideal model calls, the seconds measured (`measured=900s` for a hold), the delay of its steps, then average CPU use and peak memory of the harness, the agents' commands and the client that sends it messages, each on its own.
An `embedded` harness, such as the library Pi Durable, runs inside that client, so its line shows the two as `harness+client`.
`counter_interval_s` is the time between counter samples. It can exceed the model call window (`window_s`) because the generator writes the ledger before the last sample.
`vcpus_used`, `vcpus_by_group` and `disk_write_bytes_per_s` divide CPU seconds and bytes written by `counter_interval_s`.
`cpu_ms_per_call` divides CPU milliseconds per second by `calls_per_s`, the number of completed calls divided by `window_s`.
With no completed calls, CPU use still appears and CPU time per call is `null`.
`memory.harness_bytes` excludes the adapter, agent commands and the file cache. For an `embedded` harness it includes the adapter.
When the cgroup has no `io.stat`, disk writes are `null` and the line omits the rate.

A level that fails ends the run. A generator that was late has the level measured once more.
After the last level the harness drains and the edited files are checked. Wrong files fail the whole run.
A harness that cannot drain is recorded with `files_checked` false.
If no level had failed, the last one fails.

A run deletes its state, agent files and plan unless `--keep` is given, it was invalid or it failed correctness.

## Add a harness

Make `harnesses/<name>/` with:

1. An adapter that follows [PROTOCOL.md](PROTOCOL.md).
2. `harness.json`: the tool names and argument forms the fake model uses for this harness, and what a successful tool result contains. Copy [harnesses/rui/harness.json](harnesses/rui/harness.json).
   In arguments, `${agent_dir}` expands to the absolute agent directory as a JSON string. Use `${agent_dir|raw}` inside a quoted path.
   The Rui manifest passes `--shell` to offer the shell tool. Without this flag the adapter offers no tools.
   For agents whose actions use `${shell_id}`, the model calls `shell` with `operation: open` in the first history turn.
   The plan resolves symlinks in the agent directory before asking Rui to open it. The model checks the returned directory against that path and uses the returned ID for that agent's commands, reads, and edits.
   The ledger records these calls as `shell_open`. They fall outside the scored windows and leave planned edit positions unchanged.
   `wire` is `openai-responses`, `anthropic-messages` or `openai-chat`. `route` is the path of the model call, by default
   `/responses`, `/v1/messages` or `/chat/completions`; a query string is allowed. `model_url` ends with the route.
   `aux` lists calls the harness makes on its own ([timing contract](loadgen/contract.md#8-auxiliary-calls)), for example
   `{"name": "title", "match": {"path": "/v1/messages", "no_tools": true}, "reply_text": "A task", "max_per_agent": 1}`.
   `transport` is what the harness's HTTP client can use: `{"tls": true, "http2": true, "max_streams": 100}` offers HTTP/2 and HTTP/1.1,
   and `"tls": false, "http2": false` serves plain HTTP/1.1 for a client that cannot take a private CA ([timing contract](loadgen/contract.md#3-transport)).
3. `manifest.json`:

| Key | Value |
| --- | --- |
| `name` | The harness name. |
| `embedded` | `true` if the harness runs inside the adapter's process, `false` if it runs in its own. It decides which memory is the harness's. |
| `version_command` | Command that prints the harness's version. |
| `adapter` | Command that starts the adapter. `--config FILE` is added to it. |
| `build` | `[command, directory]` that builds the adapter into `{adapter}`, or `null`. |
| `defaults` | Values for placeholders that `--set` overrides. |
| `harness_programs` | Optional. Executable paths or basenames whose processes always count as harness memory and CPU, however late they start. |
| `persistence` | How the harness saves conversations. |
| `settings` | `{"setting": ..., "why": ...}` for every setting that differs from the default. |
| `profile` | Path to the tool file, if it is not `harness.json`. |

`{adapter}`, `{loadgen}`, `{harness}` (this directory) and any `--set` key are filled into the commands and `harness_programs`.
`harnesses/null` is the load generator's own stand-in and checks the benchmark itself.

## Test the benchmark

    python3 -m unittest discover -s bench -t .
    cd loadgen && go test ./...
