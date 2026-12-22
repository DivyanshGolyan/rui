# Adapter protocol

An adapter is a program that connects one harness to the benchmark.
The runner starts it inside the harness's server limits:

    <adapter command> --config FILE

`FILE` is JSON: `model_url`, `ca_file`, `model`, `work_dir`, `state_dir`, `socket` and `agents`.
The adapter starts the harness, points it at `model_url`, listens on the unix socket `socket`, and prints `{"type":"ready"}` on stdout.
`work_dir/agent-N` is agent N's working directory and already holds its files.
`state_dir` is on local disk for the harness's own data.
`ca_file` is empty when the model server is plain HTTP.
Diagnostics go to stderr. A nonzero exit fails the level.

The generator connects once to the socket. Each message is one line of JSON, and different agents' messages can interleave.

| From the generator | From the adapter |
| --- | --- |
| `{"type":"open","agent":0}` | `{"type":"opened","agent":0}` |
| `{"type":"submit","agent":0,"turn":0,"text":"..."}` | `{"type":"accepted","agent":0,"turn":0}`, or `{"type":"error","agent":0,"turn":0,"reason":"..."}` |
| | `{"type":"settled","agent":0,"turn":0,"status":"done"}` or `"status":"failed","reason":"..."` |
| `{"type":"close","agent":0}` | |

`accepted` means the harness has taken the message. `settled` means the harness itself reports the turn finished, and comes after `accepted`.
The generator sends an agent's next turn only after the previous one has settled.
A failed or missing settlement fails the level.
Lines can be 1 MB long.
After the last `close` the adapter stops the harness and exits 0.
