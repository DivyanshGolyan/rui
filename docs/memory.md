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
  An open terminal UI added 9 to 12 MB on macOS on 26 November 2026 (rui 0.97.1), depending on window size.
- **Linux accounting.** macOS reports physical footprint, which also charges system libraries' writable data and relocated constants to the process.
  On 26 November 2026 (rui 0.97.1, Apple M1 Pro), Activity Monitor showed a Host with 100 waiting agents at about 6 MB, and an idle Host with a real Store and settings at about 7.6 MB.
- **Warm caches.** A Host that has done work keeps SQLite prepared statements and pages, up to fixed limits, so it settles above a fresh one.
  [#2813](https://github.com/DivyanshGolyan/rui/issues/2813) records a macOS Host at about 10 MiB after use.

## Comparison with other harnesses

[Rui: a hundred agents in 6 MB](https://divyanshgolyan.com/posts/hundred-agents/) compares 100 waiting agents across harnesses on one Mac on 26 November 2026, counting physical footprint at rui 0.97.1.
Rui's Host took 6 MB; the next lightest, Codex app-server, took 168 MB.
The post describes its method in full.
