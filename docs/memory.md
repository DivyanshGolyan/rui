# Memory

The README promises that 1,000 agents run in 13 MB.
This page says what that number measures and what it leaves out.

## What every release measures

Each release's notes carry a **Host memory** table, measured on the released Linux x86-64 executable on a GitHub-hosted Ubuntu runner by [the memory gate](../tests/ci/host_memory.py).
The 1,000 agents run [the mixed workload](../tests/ci/mixed_workload.py) of the performance bench for 90 seconds.
Every agent runs one turn after another on a fixed script.
A turn makes 1 to 64 model calls, each answer streams for 4 to 29 seconds, and between calls the agent runs a Bash command, reads its history or invokes a skill.
A release is not published if the Host's private memory peaks above 13,000,000 bytes during that run.
It is also not published if 1,000 agents waiting on the model take more than 8,500,000 bytes, or if each waiting agent costs more than 4,096 bytes.
Memory is Linux private memory (`Private_Dirty` in `/proc/PID/smaps_rollup`): pages only this Host holds, without shared program code.
Rui 0.177.8 peaked at 11.2 MB during that run.
With every agent waiting on the model it measured 8.3 MB for 1,000 agents, 5.9 MB for 100, and 2.7 MB for an empty Host; each added agent cost about 2,700 bytes.

## Past 1,000 agents

On 20 December 2026 one desktop machine (Ryzen 9950X, 32 threads) ran the same workload at 1,000, 2,000 and 3,000 agents on `main` at a776720.
Values are medians of 3 runs, and of 7 at 3,000 agents on SQLite.
Bash overhead is the time Rui adds to a Bash command beyond the command's own run time; 99 of 100 commands waited less than the value shown.

| Store | Agents | Peak Host memory | Model calls per second, of those asked for | Bash overhead |
| --- | ---: | ---: | ---: | ---: |
| SQLite | 1,000 | 11.8 MB | 79 of 79 | 61 ms |
| SQLite | 2,000 | 15.7 MB | 159 of 158 | 120 ms |
| SQLite | 3,000 | 20.6 MB | 164 of 238 | 10 s |
| MySQL | 1,000 | 8.9 MB | 79 of 79 | 91 ms |
| MySQL | 2,000 | 12.7 MB | 148 of 158 | 2.1 s |
| MySQL | 3,000 | 13.7 MB | 149 of 238 | 9.5 s |

On SQLite one Host keeps 2,000 agents on schedule, and each added 1,000 costs about 4 MB.
At 3,000 it falls behind on this machine while its main thread is busy about a third of the time; the cause is not yet known.
On MySQL one Host keeps 1,000 agents on schedule and completes at most about 148 model calls per second, the pace of about 1,850 agents.
Past that the Host waits on MySQL with fewer calls in flight, so its memory stops growing.
The MySQL Host holds less memory because the database's page cache lives in the MySQL server.

The SQLite runs gave the Host half of the machine's threads and the load generator the other half.
MySQL 8.4 ran in a container on 4 cores with a 6 GB buffer pool and durable commits, behind 0.15 ms of added network delay each way to stand in for a database in the same availability zone.
Memory was sampled once a second.

## What the number leaves out

- **One Host only.** Bash commands, MCP servers, the MySQL server and the terminal UI are separate processes.
  An open terminal UI added 9 to 12 MB on macOS on 26 November 2026 (rui 0.97.1), depending on window size.
- **This workload.** Answers here are up to 2 KB and Bash output up to 16 KB.
  A model or MCP tool listing holds 2 to 4 MB more while it loads; each release's table has both rows.
- **Linux accounting.** macOS reports physical footprint, which also charges system libraries' writable data and relocated constants to the process.
  On 26 November 2026 (rui 0.97.1, Apple M1 Pro), Activity Monitor showed a Host with 100 waiting agents at about 6 MB, and an idle Host with a real Store and settings at about 7.6 MB.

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
