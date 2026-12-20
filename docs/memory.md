# Memory

The README promises that 1,000 agents run in 8.5 MB.
This page says what that number measures and what it leaves out.

## What every release measures

Each release's notes carry a **Host memory** table, measured on the released Linux x86-64 executable on a GitHub-hosted Ubuntu runner by [the memory gate](../tests/ci/host_memory.py).
A release is not published if 1,000 agents waiting on the model take more than 8,500,000 bytes, or if each waiting agent costs more than 4,096 bytes.
It is also not published if the Host's private memory peaks above 12,000,000 bytes while 1,000 agents run the mixed workload (model replies, Bash, history reads and skills) of the performance bench.
Memory is Linux private memory (`Private_Dirty` in `/proc/PID/smaps_rollup`): pages only this Host holds, without shared program code.
Rui 0.105.8 measured 7.45 MB for 1,000 waiting agents, 5.03 MB for 100, and 2.53 MB for an empty Host; each added agent cost about 2,700 bytes.

## What the number leaves out

- **Waiting, not working.** The agents are waiting on a model's answer.
  A running Bash command, a streaming answer, a model or MCP listing and other work in flight hold more memory while they run.
- **One Host only.** Bash commands, MCP servers and the terminal UI are separate processes.
  An open terminal UI added 9 to 12 MB on macOS on 26 November 2026 (rui 0.97.1), depending on window size.
- **Linux accounting.** macOS reports physical footprint, which also charges system libraries' writable data and relocated constants to the process.
  On 26 November 2026 (rui 0.97.1, Apple M1 Pro), Activity Monitor showed a Host with 100 waiting agents at about 6 MB, and an idle Host with a real Store and settings at about 7.6 MB.
- **Warm caches.** A Host that has done work keeps SQLite prepared statements and pages, up to fixed limits, so it settles above a fresh one.
  [#2813](https://github.com/DivyanshGolyan/rui/issues/2813) records a macOS Host at about 10 MiB after use.

## Comparison with other harnesses

[Rui: a hundred agents in 6 MB](https://divyanshgolyan.com/posts/hundred-agents/) compares 100 waiting agents across harnesses on one Mac on 26 November 2026, counting physical footprint at rui 0.97.1.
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
