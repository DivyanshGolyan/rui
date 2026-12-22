# harness-bench

How many coding agents can one small server run before they wait on the harness instead of the model?
[RULES.md](RULES.md) says what is measured and when a level passes.
[PROTOCOL.md](PROTOCOL.md) says how a harness is connected.

## Run it

Needs Linux, Python 3.12 or later and Go 1.24 or later.
Run from this directory.

One run keeps adding agents and stops at the first level that fails.
Find the breaking point, confirm it with each of the three seeds, and get the score:

    python3 -m bench climb --harness rui --box slurm --out /data/rui

`climb` is four runs. Each also has its own command, so that each fits a one-hour job:

    python3 -m bench find --harness rui --box slurm --out /data/rui
    python3 -m bench confirm --seed round-1-a --harness rui --box slurm --out /data/rui
    python3 -m bench confirm --seed round-1-b --harness rui --box slurm --out /data/rui
    python3 -m bench confirm --seed round-1-c --harness rui --box slurm --out /data/rui
    python3 -m bench score /data/rui

`find` uses seed `round-1-find` and grows by half from `--start` (100) to `--max` (5000).
`confirm` starts at 90% of the count `find` last passed and grows by 5% until past the count it failed at.
The score is the lowest count the three confirm runs passed.

`--vcpus 4` runs `run`, `find`, `confirm` or `climb` on a second size, 4 vCPUs and 8 GiB of memory.
The default, `--vcpus 2` with 4 GiB, is the main score.
Memory is 2 GiB per vCPU and cannot be set on its own.
Give each size its own `--out`; results of another size are refused.

A finished run is read from `--out` and not run again, so the same command resumes after an interruption.
When a confirm run fails its first level, the same `confirm` command runs that seed again from 25% lower.
A run that ends invalid is run again, up to three more times.
An adapter that exits before it is ready makes the run invalid and ends the command at once, unless memory killed it.

To run chosen levels once:

    python3 -m bench run --harness rui --levels 100,150,225 --box slurm --out /data/rui-once

`run` exits 0 when every level passes, 1 when one fails, 3 when the run is invalid and 2 on a usage error.
`find`, `confirm` and `climb` exit 0 when their runs finished, pass or fail, and 3 when one has not.

`--set key=value` names a harness's programs, for example `--set rui=/opt/rui/bin/rui`,
or `--set codex=/opt/codex --set catalog=/opt/models.json`.
`--bin-dir` is where the load generator and adapters are built; a program already there is used as it is.
`--state-root` holds each run's harness data and agent files. An official run refuses btrfs and tmpfs.

## Harnesses

| Harness | Program to give it |
| --- | --- |
| `rui` | `--set rui=` a Rui release |
| `codex` | `--set codex=` a Codex release, and `--set catalog=` its `models.json` |
| `opencode` | `--set opencode=` an OpenCode release |
| `pi-durable` | Node 22 with npm; the adapter installs the locked packages |
| `claude-agent-sdk` | Node 22 with npm; the adapter installs the locked packages, Claude Code included |
| `null` | none; it answers at once, and shows what the bench itself costs |

OpenCode opens one project directory per agent by default (`opencode`).
Add `--set shared_project=1` to run separate sessions in one project (`opencode-shared`).
Each session still reads, edits and runs commands in its own `agent-N` folder.
Give each setup its own `--out` and use the same setting for `find` and every `confirm`.

## The box

| `--box` | Limit |
| --- | --- |
| `slurm` | The adapter is its own job step with the size's CPUs and memory. |
| `systemd` | The adapter is a transient scope with the same limits. Needs root. |
| `none` | No limit. The result is marked unofficial. |

A run is refused unless the cgroup around the adapter has the size's memory, no swap and both threads of each of its cores, and no cgroup there limits memory further.
The load generator and the runner stay on the other CPUs, and need two physical cores to keep the generator within its limits at 5,000 agents.
With `slurm`, the job must hold the adapter's step, those two cores and about 7 GiB for the runner and generator at 5,000 agents:

| `--vcpus` | Adapter | Ask Slurm for |
| --- | --- | --- |
| `2` | 1 core (2 CPUs), 4 GiB | `-c 6 --mem=11G` |
| `4` | 2 cores (4 CPUs), 8 GiB | `-c 8 --mem=15G` |

## What a run leaves

Each run has its own directory, `<seed>-<number>`, under `--out`, and `score.json` sits beside them.
`run` writes into `--out` itself.

- `result.json`: `format` (results of another format are refused), `size`, `passed`, `broke_at`, `broke_rule` and the reasons, and for each level the verdict, sensitivity, calls
  against the plan, delay, settle delay, CPU per model call, memory, disk writes and pressure; then the measured limits,
  host and commit.
  [Rule 4](RULES.md#when-a-harness-breaks) says when a level fails on memory.
- `ledger/`: every model call and turn, and each level's rows, from the load generator.
- `samples.ndjson`: memory, CPU and pressure once a second.
- `adapter.log` and `loadgen.log`.

A level that fails ends the run. A generator that was late has the level measured once more.
After the last level the harness drains and the edited files are checked. Wrong files fail the whole run.
A harness that cannot drain is recorded with `files_checked` false.
If no level had failed, the last one fails.

A run deletes its state, agent files and plan unless `--keep` is given, it was invalid or it failed correctness.

## Add a harness

Make `harnesses/<name>/` with:

1. An adapter that follows [PROTOCOL.md](PROTOCOL.md).
2. `harness.json`: the tool names and argument forms the fake model uses for this harness, and what a successful tool result contains. Copy [harnesses/rui/harness.json](harnesses/rui/harness.json).
   `wire` is `openai-responses` or `anthropic-messages`. `route` is the path of the model call, by default
   `/responses` or `/v1/messages`; a query string is allowed. `model_url` ends with the route.
   `aux` lists calls the harness makes on its own ([timing contract](loadgen/contract.md#8-auxiliary-calls)), for example
   `{"name": "title", "match": {"path": "/v1/messages", "no_tools": true}, "reply_text": "A task", "max_per_agent": 1}`.
   `transport` is what the harness's HTTP client can use: `{"tls": true, "http2": true, "max_streams": 100}` offers HTTP/2 and HTTP/1.1,
   and `"tls": false, "http2": false` serves plain HTTP/1.1 for a client that cannot take a private CA ([timing contract](loadgen/contract.md#3-transport)).
3. `manifest.json`:

| Key | Value |
| --- | --- |
| `name` | The harness name. |
| `version_command` | Command that prints the harness's version. |
| `adapter` | Command that starts the adapter. `--config FILE` is added to it. |
| `build` | `[command, directory]` that builds the adapter into `{adapter}`, or `null`. |
| `defaults` | Values for placeholders that `--set` overrides. |
| `harness_programs` | Optional. Executable paths or basenames whose processes always count as harness memory and CPU, however late they start. |
| `persistence` | How the harness saves conversations. |
| `settings` | `{"setting": ..., "why": ...}` for every setting that differs from the default. |
| `profile` | Path to the tool file, if it is not `harness.json`. |
| `shared_project` | Optional argument templates by tool kind for an adapter that accepts `--shared-project`. `${agent_dir}` expands to the absolute agent directory as a JSON string. Use `${agent_dir|raw}` inside a quoted path. |

`{adapter}`, `{loadgen}`, `{harness}` (this directory) and any `--set` key are filled into the commands and `harness_programs`.
`harnesses/null` is the load generator's own stand-in and checks the benchmark itself.

## Test the benchmark

    python3 -m unittest discover -s bench -t .
    cd loadgen && go test ./...
