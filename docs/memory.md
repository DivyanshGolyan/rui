# Memory

The README says 4,500 durable agents run at once in 30 MB.
This page says what that measures and what it leaves out.

## How 4,500 was measured

On 22 December 2026 one Host on SQLite ran on 2 cores of a desktop machine (Ryzen 9950X, NVMe disk) with default settings, on `main` at 9d8de351.
The agents work the whole time.
Each one runs turn after turn: it streams an answer from a fake model, then runs a Bash command, reads its history or invokes a skill, and calls the model again.
The run adds agents in steps and holds each step for 40 seconds.
Rui keeps up with a step when it completes at least 95% of the model calls the agents ask for and adds less than 1 second to 99 of 100 Bash commands.

Rui kept up with 4,500 and 4,750 agents in both runs, and with 5,000 in one of them.
At 4,500 agents it added less than 50 ms to the median Bash command and less than 0.3 seconds to 99 of 100, counted from the end of the model's answer.
The Host's memory peaked at 27.4 and 27.9 MB.
That peak covers the whole run, which went on to 5,750 agents.

Durable means a crash or power loss loses no saved work that a client, the model or a command has seen.
[Store](contracts/store.md) has the exact guarantee.

## What every release measures

The [Host memory gate](../tests/ci/host_memory.py) checks the Linux x86-64 release executable on a GitHub-hosted runner.
It reads `Private_Dirty` from `/proc/PID/smaps_rollup`. This counts dirty pages private to the Host in KiB (1,024 bytes).
Publication requires all three [memory limits](../src/memory_budget.zig) to hold.

The gate starts a fresh Host for each of five waiting runs.
It measures that Host with 100 agents waiting on the model, then with 1,000.
At least three runs must complete.
With four complete runs, the gate takes the higher of the two middle values for each median.

- The median Host memory at 1,000 waiting agents must be less than 8,500,000 bytes.
- For each run, subtract the reading at 100 agents from the reading at 1,000.
  The median of those increases divided by the 900 added agents must be less than 4,096 bytes per agent.
  The gate checks the exact value and rounds down to whole bytes for display.

On the [mixed workload with model listings](../tests/ci/mixed_workload.py), 1,000 agents stream answers from a fake model.
The model chooses Bash commands, transcript reads and model listings with weights of 8:1:1.
The Host's peak must be at most 13,000,000 bytes.
The gate samples once a second through warmup, the 90-second work window and the time it takes to finish outstanding work.
It takes a final reading when sampling ends.
A missing peak or failed sample blocks publication.

Release notes include the **Host memory** table. The other rows are diagnostic.

Rui 0.177.8 peaked at 11.2 MB on the earlier mixed workload, which invoked skills instead of listing models.
It used 8.3 MB for 1,000 waiting agents, 5.9 MB for 100 and 2.7 MB with none.
Compare the 11.2 MB peak only with runs of that earlier workload.

## Fewer agents, and MySQL

On 20 December 2026 one desktop machine (Ryzen 9950X) ran the earlier mixed workload with skill calls on `main` at a776720.

| Store | Agents | Peak Host memory | Tool overhead, p99 |
| --- | ---: | ---: | ---: |
| SQLite | 1,000 | 12.0 MB | 40 ms |
| SQLite | 2,000 | 15.7 MB | 88 ms |
| MySQL | 1,000 | 9.1 MB | 74 ms |
| MySQL | 1,500 | 11.0 MB | 180 ms |

Every call the workload owed was made and checked against the Store.
Tool overhead is the time the Host adds to a tool call beyond the tool's own run time.
On SQLite, 1,000 more agents cost about 4 MB.
The Host takes less memory with MySQL because the page cache lives in the MySQL server.
On MySQL over one connection, Rui keeps up with 1,500 agents and falls just behind at 1,750.
In those runs, MySQL 8.4 ran on 4 cores with a 6 GB buffer pool, durable commits and 0.15 ms of added network delay each way.

On 25 December 2026, over the default four connections, Rui kept up with 3,500 agents in four of four runs and with 4,000 in three of four. It fell behind at 4,500 in both runs that went that far.
Peak Host memory was 22 MB up to 4,000 agents. MySQL ran on 3 cores of the same machine with an 8 GB buffer pool, durable commits and 0.15 ms of added network delay per round trip. Rui's temporary files were in memory.
With them on MySQL's disk, every run kept up with 2,000 agents, but pauses in disk writes stopped some at 2,500.

## What the number leaves out

- **Other processes.** Bash commands, MCP servers, the MySQL server and the terminal UI are separate processes.
  An open terminal UI added 9 to 12 MB on macOS on 26 November 2026 (rui 0.97.1), depending on window size.
- **Other workloads.** The fake model's answers are up to 2 KB and Bash output up to 16 KB.
  Listing models or MCP tools holds 2 to 4 MB more while the list loads.
- **macOS.** macOS reports physical footprint, which also counts system libraries' writable data.
  On 26 November 2026 (rui 0.97.1, Apple M1 Pro), Activity Monitor showed a Host with 100 waiting agents at about 6 MB.

## Comparison with other harnesses

The comparisons hold agents waiting on the model, the state every harness here can be put in.
[The hundred-agents post](https://divyanshgolyan.com/posts/hundred-agents/) compares 100 waiting agents across harnesses on one Mac on 26 November 2026, counting physical footprint at rui 0.97.1.
Rui's Host took 6 MB; the next lightest, Codex app-server, took 168 MB.
The post describes its method in full.

## Comparison on Linux

On 3 December 2026 one 4-core Linux cloud machine ran each harness against a fake model that accepts every request and never answers.
Values are private memory (`Private_Dirty`) in MB, summed over every process the harness starts, median of 3 rounds.

| Harness | 0 waiting agents | 1 | 10 | 100 |
| --- | ---: | ---: | ---: | ---: |
| Rui 0.105.8 | 2.5 | 4.6 | 5.0 | 5.2 |
| pi SDK 1.7.0, all agents in one Node process | 58.5 | 61.6 | 69.2 | 111.7 |
| Codex app-server 0.173.0 | 14.2 | 24.2 | 47.6 | 164.5 |
| OpenCode 1.19.6 | 175.7 | 927.3 | 961.8 | 1,300.2 |

Rui talks to the model over TLS and HTTP/2 and the others over plain HTTP.
Rui's requests carry one tool, Bash; the others carry their default tools, so part of their memory pays for features Rui lacks.
pi's 100-agent rounds ranged from 79.9 to 112.5 MB, and OpenCode's 1-agent rounds from 816.8 to 1,001.1 MB.
fx was not measured in this run.
Rui reads 5.2 MB here against 5.03 MB on the release runner, because each machine reads its own values.
