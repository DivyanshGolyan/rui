# Memory

The README says 1,000 agents run in 13 MB.
This page says what that measures and what it leaves out.

## What every release measures

Each release runs 1,000 agents for 90 seconds on a GitHub-hosted Linux runner and samples the Host's memory once a second.
The agents work the whole time.
Each one runs turn after turn: it streams an answer from a fake model, then runs a Bash command, reads its history or invokes a skill, and calls the model again.
If the peak is above 13,000,000 bytes, the release is not published.
Rui 0.177.8 peaked at 11.2 MB.

The same gate also holds 1,000 agents waiting on the model.
They must take less than 8,500,000 bytes, and each one less than 4,096 bytes.
Rui 0.177.8 took 8.3 MB for 1,000 waiting agents, 5.9 MB for 100, and 2.7 MB with none.

Memory is `Private_Dirty` from `/proc/PID/smaps_rollup`: the pages only the Host process holds.
[host_memory.py](../tests/ci/host_memory.py) is the gate and [mixed_workload.py](../tests/ci/mixed_workload.py) is the workload.
Each release's notes carry the **Host memory** table.

## More agents, and MySQL

On 20 December 2026 one desktop machine (Ryzen 9950X) ran the same workload on `main` at a776720.

| Store | Agents | Peak Host memory | Tool overhead, p99 |
| --- | ---: | ---: | ---: |
| SQLite | 1,000 | 11.4 MB | 40 ms |
| SQLite | 2,000 | 15.0 MB | 88 ms |
| MySQL | 1,000 | 8.6 MB | 74 ms |
| MySQL | 1,500 | 10.5 MB | 180 ms |

Every call the workload owed was made and checked against the Store.
Tool overhead is the time the Host adds to a tool call beyond the tool's own run time.
On SQLite, 1,000 more agents cost about 4 MB.
The Host takes less memory with MySQL because the page cache lives in the MySQL server.
One Host stops gaining throughput near 230 model calls a second on SQLite, between 2,000 and 3,000 of these agents.
On MySQL over one connection it stops near 150 calls a second, about 1,800 agents.
The MySQL row at 1,500 agents is a single run.
MySQL 8.4 ran on 4 cores with a 6 GB buffer pool, durable commits and 0.15 ms of added network delay each way.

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
