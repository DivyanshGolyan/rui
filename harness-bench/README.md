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

A finished run is read from `--out` and not run again, so the same command resumes after an interruption.
When a confirm run fails its first level, the same `confirm` command runs that seed again from 25% lower.
A run that ends invalid is run again, up to three more times.

To run chosen levels once:

    python3 -m bench run --harness rui --levels 100,150,225 --box slurm --out /data/rui-once

`run` exits 0 when every level passes, 1 when one fails, 3 when the run is invalid and 2 on a usage error.
`find`, `confirm` and `climb` exit 0 when their runs finished, pass or fail, and 3 when one has not.

`--set key=value` names a harness's programs, for example `--set rui=/opt/rui/bin/rui`,
or `--set codex=/opt/codex --set catalog=/opt/models.json`.
`--bin-dir` is where the load generator and adapters are built; a program already there is used as it is.
`--state-root` holds each run's harness data and agent files. An official run refuses btrfs and tmpfs.

## The box

| `--box` | Limit |
| --- | --- |
| `slurm` | The adapter is its own job step with one core (2 threads) and 4096 MiB. Run the command inside an allocation that has more of both. |
| `systemd` | The adapter is a transient scope with the same limits. Needs root. |
| `none` | No limit. The result is marked unofficial. |

A run is refused unless the cgroup around the adapter has 4 GiB of memory, no swap and both threads of one core.
The load generator and the runner stay on the other CPUs.

## What a run leaves

Each run has its own directory, `<seed>-<number>`, under `--out`, and `score.json` sits beside them.
`run` writes into `--out` itself.

- `result.json`: `passed`, `broke_at`, `broke_rule` and the reasons, and for each level the verdict, sensitivity, calls
  against the plan, delay, settle delay, CPU per model call, memory, disk writes and pressure; then the measured limits,
  host and commit.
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
3. `manifest.json`:

| Key | Value |
| --- | --- |
| `name` | The harness name. |
| `version_command` | Command that prints the harness's version. |
| `adapter` | Command that starts the adapter. `--config FILE` is added to it. |
| `build` | `[command, directory]` that builds the adapter into `{adapter}`, or `null`. |
| `defaults` | Values for placeholders that `--set` overrides. |
| `persistence` | How the harness saves conversations. |
| `settings` | `{"setting": ..., "why": ...}` for every setting that differs from the default. |
| `profile` | Path to the tool file, if it is not `harness.json`. |

`{adapter}`, `{loadgen}`, `{harness}` (this directory) and any `--set` key are filled into the commands.
`harnesses/null` is the load generator's own stand-in and checks the benchmark itself.

## Test the benchmark

    python3 -m unittest discover -s bench -t .
    cd loadgen && go test ./...
