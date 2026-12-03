# Memory

The README promises that 1,000 agents run in 8 MB.
This page says what that number measures and what it leaves out.

## What every release measures

Each release's notes carry a **Host memory** table, measured on the released Linux x86-64 executable on a GitHub-hosted Ubuntu runner by [the memory gate](../tests/ci/host_memory.py).
A release is not published if 1,000 agents waiting on the model take more than 8,000,000 bytes, or if each waiting agent costs more than 4,096 bytes.
Memory is Linux private memory (`Private_Dirty` in `/proc/PID/smaps_rollup`): pages only this Host holds, without shared program code.
Rui 0.105.8 measured 7.45 MB for 1,000 waiting agents, 5.03 MB for 100, and 2.53 MB for an empty Host; each added agent cost about 2,700 bytes.

The table also shows 100 agents waiting after five turns of Bash work, a Host whose caches are warm.

## What the number leaves out

- **Waiting, not working.** The agents are waiting on a model's answer.
  A running Bash command, a streaming answer, a model or MCP listing and other work in flight hold more memory while they run.
- **One Host only.** Bash commands, MCP servers and the terminal UI are separate processes.
  The terminal UI took 9 to 11 MB on its own on macOS on 26 November 2026 (rui 0.97.1), depending on window size.
- **Linux accounting.** macOS reports physical footprint, which also charges system libraries' writable data and relocated constants to the process.
  On 26 November 2026 (rui 0.97.1, Apple M1 Pro), Activity Monitor showed a Host with 100 waiting agents at about 6 MB, and an idle Host with a real Store and settings at about 7.6 MB.
- **Warm caches.** A Host that has done work keeps SQLite prepared statements and pages, up to fixed limits, so it settles above a fresh one.
  [#2813](https://github.com/DivyanshGolyan/rui/issues/2813) records a macOS Host at about 10 MiB after use.

## The October 2026 comparison

The chart below is from [Rui: a hundred agents in 2.5 MB](https://divyanshgolyan.com/posts/hundred-agents/), measured on 30 October 2026 at an earlier Rui revision.
Current releases measure more for the same 100 agents; see above.

![Private memory at 0, 1, 10, and 100 agents for Rui, pi, fx, Codex app-server, and OpenCode, from the 30 October 2026 Linux benchmark.](assets/waiting-agent-memory.svg)

### Reported measurements

The values are private memory in MB, summed across all processes each harness starts.
Each value is the median of three runs.
These are not RSS measurements.
RSS counts shared program code in each process, which can inflate comparisons with harnesses that start one process per agent.

| Harness | 0 waiting agents | 1 | 10 | 100 |
| --- | ---: | ---: | ---: | ---: |
| Rui | 1.7 | 2.2 | 2.2 | 2.5 |
| pi | 85.6 | 93.6 | 97.5 | 112.4 |
| fx | 0 | 1.3 | 12.7 | 127.2 |
| Codex app-server | 14.7 | 25.5 | 49.6 | 206.5 |
| OpenCode | 174.2 | 529.8 | 556.7 | 650.7 |

fx starts no process at zero agents.
The chart plots these four measured populations on linear axes.
Connecting lines join measurements and do not add measurements between them.

### Reported method and versions

The article reports measurements on a 4-core Linux cloud machine on 30 October 2026.
A fake model accepts requests and never answers, so each agent waits with an open model request.
Rui uses TLS and HTTP/2 in this test.
The other harnesses use plain HTTP.
Rui's requests carry one Bash tool, while the others carry 4 to 15 tools.
The feature sets are unequal.

The article identifies these builds:

| Harness | Revision or version |
| --- | --- |
| Rui | [50149807908283e044e3573f1b251d6a2f21e854](https://github.com/DivyanshGolyan/rui/commit/50149807908283e044e3573f1b251d6a2f21e854) |
| pi | SDK 1.4.0, all agents in one Node process |
| fx | 0.0.14, release-style build |
| Codex app-server | 0.164.0 |
| OpenCode | 1.19.4 |

### Scope and limitations

The measurements describe waiting for this fake model on that machine at those versions.
They do not establish memory costs for other models, providers, commands, or arbitrary active workloads.
Bash processes, real model output, request contents, and other workload differences can change memory use.
The results do not imply zero memory growth or a fixed few-KB cost for every agent.

The article's 10,000-agent estimate is a projection, not a measurement.
The chart omits it.
The article does not link raw datasets or reproduction scripts, and this documentation does not claim to reproduce the benchmark.
The published article and pinned Rui revision above are the sources for this report.
