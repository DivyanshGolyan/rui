# Rules, round one

How many coding agents can one small server run before they start waiting on the harness instead of the model?

Every harness is measured with the same rules, and results made with different rules are never compared.

This benchmark is written and run by the author of [Rui](https://github.com/DivyanshGolyan/rui), one of the harnesses in it.
That is why the rules, code, settings and raw results are all public, and why every maintainer sees their results before they are published.

## The server

Results on a server with 4 vCPUs (two physical cores), 8 GB of memory and no swap decide the main table.
A separate table shows how every harness, including Rui, does with 32 GB of memory.
Only the memory limit changes. Both tables use the same rules.
The operating system enforces both limits.

Everything a harness needs runs within those limits, including its server or library, the small adapter that sends it messages, its database, and the commands its agents run.
The load generator runs outside, on its own cores.
Adapters are counted for every harness, whether it is a library or a server, because a real application needs that code too.
Results list the adapter's share separately.

## The work

A fake model answers every request, so no result depends on a provider's speed.
Every harness gets the same plan: the same agents, messages, replies, tool calls and pauses, generated from a published seed.

- **Pace.** Model reply times, turn lengths and pauses follow the pattern of the author's own coding sessions. Each agent makes about 0.08 model calls a second.
- **History.** Before an agent is measured, it has a conversation of 2 to 16 short turns, 16 to 128 KB of text. Those turns run through the harness, so it stores them its own way.
- **Tools.** Eight in ten tool calls run a shell command, one reads a file and one edits a file. Each harness uses the tools it ships; one that ships none gets plain shell, read and edit tools from the benchmark. Every agent has its own files.
- **Proof.** Every shell and read result must carry a value that only a real run of that tool would return. The generator checks for it in the next model request, and the edited files are checked after the run.

Commands run on the same server without a sandbox. Each harness runs with its maintainers' recommended settings for a server, and saves conversations to local disk.
A library whose own storage falls behind, but which lets the application supply it, writes to a plain append-only file from the benchmark instead. Its manifest says so.

## When a harness breaks

Short levels only find where to start.
One run keeps adding agents until a level fails.
At each level the new agents get their history, everything settles for 20 seconds, and then measuring lasts at least 40 seconds and until 500 model calls, for at most 300 seconds.
The load never stops between levels.

Then a harness must keep up for 15 minutes.
A hold is one run at one agent count, measured for 15 minutes after the same 20 seconds of settling.
Some harnesses keep up for a minute and then slow down or run out of memory, and work that runs all day must not do that.
Measuring stops early once so many finished steps are late that the level or hold can no longer pass rule 2.

A level passes when all of these hold:

1. Every model call, tool call and turn completes correctly.
2. At least 99 in 100 steps start less than one second late. A step is a tool result sent back, a new message picked up, or a finished turn reported. A tool result's delay runs from the end of the model's reply to the arrival of the next request, minus the tool's planned pause. A message's delay runs from when it is due to the arrival of its first model request. A finished turn's delay runs from the end of its last model reply to the harness's report that the turn is done. A step still waiting at the end counts with the delay it has so far.
3. Memory stays within the limit. A level fails on memory when the kernel kills a process for memory, or when the processes' own memory, the agents' commands included, passes the limit.

The generator must stay on time too. If more than 1 in 100 of its replies ran over 50 milliseconds late, the level is measured once more, and then the run ends as a generator failure, never as a harness break.
50 milliseconds is small beside replies that last seconds, and added delay is timed from when a reply was really sent.
Claims about delays of a few milliseconds use only levels where the generator stayed within 5 milliseconds.
Late levels are published with the rest, marked as late.

A level or hold passes or fails on everything measured in it.
The score is the most agents held for 15 minutes in at least two of three runs with different seeds, found to within 10%.
The third run happens only when the first two disagree.
A run with wrong files scores zero.

99 in 100 and one second are choices, not facts about users.
Results therefore show every level, and say whether the order changes at half a second or two seconds.
A level that was stopped early has no result for two seconds.
We also publish the share of model calls a harness made, out of those the plan allows when a harness adds no delay at all.

## What is published

For every harness we publish its score, the first rule it broke, version, settings and how it saves conversations.
For each agent count we publish the raw records, added delay for tool results, messages and finished turns, the share of ideal model calls, CPU time per model call, memory per agent and the following measures of server use.

- Average CPU use of the harness alone, then of the agents' commands and of our adapter, out of 4 vCPUs.
- Peak memory of the harness alone, then of the commands and of our adapter, out of the server's memory limit. The files Linux caches are left out, and a page that several processes share is counted once.
- A harness that is a library runs inside our adapter, so its numbers include the adapter and say so.
- The model stand-in runs on other CPUs with its own memory, so none of these numbers include it.
- Disk writes in bytes per second when the operating system reports them for the harness's cgroup.

Crash and power-loss safety are described from each harness's documentation and marked as not tested.

## Taking part

Add or change a harness with a pull request to `harnesses/`.
Maintainers choose their own settings, as long as conversations are saved to disk and a user could run the same setup.
