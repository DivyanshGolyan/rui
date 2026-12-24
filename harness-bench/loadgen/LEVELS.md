# Level runs

A version 2 plan has `"mode": "levels"`, or `"fixed"` for a run of the whole plan. It has no `"timed"` mode.
Every row after the history needs `finish_ns`.
A levels `plan.json` drops `warmup_ns` and has:

| Key | Meaning |
| --- | --- |
| `levels` | Increasing agent counts. The last equals `agents`. |
| `settle_ns` | Time between the last new agent's history and the start of measuring. |
| `window_ns`, `min_calls` | Measuring ends when both are reached. |
| `max_window_ns` | Measuring ends here even without `min_calls`. |
| `delay_limit_ns` | Optional. The delay that makes a step late. |

The generator's first line is `listening`. Its `version` is the version of the ledger rows the generator writes, the same number as `version` in `run.json`. The runner starts no harness when it is missing or is not the one it reads.

The runner and generator exchange these lines after `attach` and `prepared`. `prepared` opens no agent.

| Runner | Generator |
| --- | --- |
| `{"type":"go"}` | `{"type":"level","level":0,"agents":100}` when it starts opening the level's new agents and playing their history |
| | `{"type":"measuring","level":0,"begin_ns":1}` |
| | `{"type":"measured","level":0,"agents":100,"begin_ns":1,"end_ns":2,"calls":510,"ideal_calls":512,"rows":"levels/0-0.ndjson","health":{}}` |
| `{"type":"next"}` | the next level, or `failed` when there is none |
| `{"type":"repeat"}` | measures the same agents again after another settle time. `rows` becomes `levels/0-1.ndjson` |
| `{"type":"stop"}` | no new turns; open turns get a short final answer; then `drained` |
| `{"type":"seal"}` | `finished` |

`measuring` is sent once the window has opened, so `begin_ns` has passed.
`agents` counts every agent that has joined, and `calls` the replies sent in the window.
`next`, `repeat` and `stop` are valid only after `measured`.
`end_ns` is `begin_ns + window_ns` if `min_calls` replies were sent by then, else just after the reply that reaches `min_calls`, and at most `begin_ns + max_window_ns`.
The generator closes the window within about 0.1 s of `end_ns`.
With `delay_limit_ns` in the plan, the window also ends, with `end_ns` at that moment, once the completed late steps are more than 1 in 100 of the most steps a full window could hold. Its `measured` line then has `"stopped_early": true`; other `measured` lines omit the key.

Agents keep working while the generator waits for `next`, `repeat` or `stop`.
A new agent's offset counts from the moment every new agent's history has settled.
`failed` can come at any time and names the level.

`rows` is a path under the output directory. It holds the ledger rows of every call that was open or owed a follow-up at `begin_ns`, and of every call received or sent from `begin_ns` to before `end_ns`.
Every call has a follow-up, and `next_ns` is when the harness made it. After a tool call it is the arrival of the turn's next request. After a final answer, the call with a null `kind`, it is the harness's report that the turn settled.
It also holds a row with `kind` `message` and `sleep_ns` 0 for every user message after the history that was waiting for its first model request at `begin_ns` or was sent from `begin_ns` to before `end_ns`.
Its `sent_ns` is the message's `due_ns`, and its `next_ns` is when the turn's first request arrived.
A tool call without `next_ns` by `end_ns` has `owed` `request`, and a final answer without it has `owed` `settled`. A call whose reply was not sent by `end_ns` has no `sent_ns` and `owed` `reply`.
`run.json` lists every `measured` line in `levels`. Its own `health` covers the whole run, joins included, so judge a level by its own.

`ideal_calls` counts the replies that would have ended inside the window if the harness had added no delay from `begin_ns` on.
Each agent starts from its state at `begin_ns`. A reply in flight ends when it is due. An owed request arrives when the tool's pause ends, or at `begin_ns` if that has passed.
Settlement is immediate, so a turn's first request arrives when the previous final answer ends.
