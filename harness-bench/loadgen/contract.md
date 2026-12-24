# Loadgen v1 timing contract

## 3. Transport

The profile's `transport` decides what the generator offers.

| `tls` | `http2` | Offered | `url` in `listening` |
| --- | --- | --- | --- |
| true | true | `h2` and `http/1.1`, chosen by ALPN | `https://localhost:PORT/ROUTE` |
| true | false | `http/1.1` | `https://localhost:PORT/ROUTE` |
| false | false | plain HTTP/1.1 | `http://127.0.0.1:PORT/ROUTE` |

`max_streams` bounds the streams of one HTTP/2 connection. Without TLS, `ca_file` is empty.
Each call row's `http` is the protocol the harness used.
The Go runtime raises the open-file soft limit to the hard limit at start, so the hard limit bounds the connections.

## 4. Responses replies

A tool reply, final answer or cutoff ends at the successful provider flush
of `response.completed`. A write can contain several due events. It must
include all bytes through `response.completed` and its flush must succeed.
A cancellation, write error or flush error before that point loses the
reply and fails the run. The failed call has no `sent_ns` and cannot be timed.
A client may close the stream as soon as it has read the last of the reply. When it does so
while that last part is being written or flushed and the harness reports the end of each turn, the reply still counts
as sent: a client that had not read it all would not go on, and the missing tool result or turn end fails the run.

Keep the original event schedule. Count the trailing `data: [DONE]` in
`E`, the number of events. With zero-based indices, `due_ns` is the
scheduled time of `response.completed` at `E - 2`. `sent_ns` is the
monotonic time immediately after its flush returns successfully. `args_ns`
is the time just before the write containing the function call arguments.
Cutoff events are due together. A successful answer releases the next
eligible turn without waiting for the trailer.

Write `[DONE]` separately at `done_due_ns` (event `E - 1`). Record its
`done_outcome` independently of the reply.

| Outcome | Meaning |
| --- | --- |
| `flushed` | Both write and flush succeeded. Only this outcome has `done_flushed_ns`. |
| `none` | The wire has no trailer. There is no `done_due_ns`. |
| `skipped` | No attempt because the reply was lost or the runner stopped, or no time remained for the trailer. |
| `cancelled` | The request context was cancelled before the trailer write. |
| `failed` | The trailer write or flush returned an error. |

A version 2 plan sets `trailer` to `immediate`. For a reply with
`finish_ns`, `response.completed` is then due at `finish_ns`, the earlier
events are spread evenly from `first_ns` up to it, and `[DONE]` is due at
the same time, still as a separate write after it. In a tool reply the
function call item's added and done events are also due at `finish_ns`,
so a harness that starts a tool when the call arrives gets no head start.

The trailer must fit within the original request timeout and, for a timed
run or a stopped levels run, the drain deadline. A blocked trailer flush that times out is `failed`.
The trailer never moves `sent_ns` or revokes a sent reply. The generator
waits for trailer outcomes before reporting a successful drain. Client
completion is a separate observation. A provider flush cannot prove that
the client consumed the reply.

## 5. Messages and Chat Completions replies

A client that closes the stream once it has read the last of the reply is treated as in section 4.

With `wire` `anthropic-messages` the reply is the Messages API stream: `message_start`, a text block
(`content_block_start`, `ping`, `text_delta`s, `content_block_stop`), for a tool reply a `tool_use`
block (`content_block_start`, an empty and a whole `input_json_delta`, `content_block_stop`),
`message_delta` with `stop_reason` `tool_use` or `end_turn` and the usage, and `message_stop`.
The reply ends at the successful flush of `message_stop`, which `due_ns` and `sent_ns` time.
There is no trailer. Text deltas have the Responses byte pacing. In a version 2 plan the `tool_use`
block, `message_delta` and `message_stop` are due at `finish_ns`.
The ids are `msg_` and `toolu_` followed by the row's `response_id`.

With `wire` `openai-chat` the reply is `chat.completion.chunk` events: a role delta, content deltas,
for a tool reply a `tool_calls` delta naming the call with empty arguments and one with the whole
arguments, a chunk with `finish_reason` `tool_calls` or `stop`, a chunk with empty `choices` and the
usage if the request sets `stream_options.include_usage`, and `data: [DONE]`.
A chat client reads up to `[DONE]`, so the reply ends at its successful flush, which `due_ns` and
`sent_ns` time. There is no trailer. Text deltas have the Responses byte pacing. In a version 2 plan
the `tool_calls` deltas and everything after them are due at `finish_ns`.
The call id is the row's `response_id` followed by `-call`.

## 6. Finding the prompt

A request belongs to an owed turn when one of its user text blocks holds that turn's prompt
starting at the beginning of a line. Text a harness puts in other blocks, or on other lines of the same block,
is ignored, and so are trailing spaces and newlines of the prompt. Prompts have distinct first lines.
The tool results of a request are those after the first such block, so a result must be
`function_call_output` (Responses), a `tool_result` block with string or text-block content (Messages)
or a `tool` message with string or text-part content (Chat Completions), carrying the id the reply gave.

## 7. Call ledger and reduction

In `calls.ndjson`, use `begin_ns <= sent_ns < end_ns` for window membership.
Provider lateness is `sent_ns - due_ns`. A tool gap is the next request's
`received_ns - sent_ns` for that agent and turn, including follow-ups in
drain. Count negative gaps as flush overlaps and exclude them from the
percentiles. Subtract planned shell sleep once for Bash overhead. Missing
follow-ups fail reduction. Report the trailer outcomes separately. Never
use a failed run or invalid generator health for timing comparisons.

## 8. Auxiliary calls

A harness makes some calls on its own, such as titles, summaries or token counts. The profile's `aux`
declares them. Every request is matched against it before it can count as a model call.

| Key | Meaning |
| --- | --- |
| `name` | Unique. |
| `match.path` | The request path without its query. |
| `match.no_tools` | Optional. The body has no tools. |
| `match.system_contains` | Optional. The system prompt, or a system or developer message, holds this text. |
| `match.model` | Optional. The body's model is exactly this. |
| `reply_text` | Optional ASCII text of the reply. |
| `max_per_agent` | The run fails above this many calls of this name per joined agent. |

The first entry whose conditions all hold answers the call at once. A match on the model route needs a
body condition. The reply follows the request: `input_tokens` for a path ending `/count_tokens` or
`/input_tokens`; a model list, naming `reply_text`, for `GET` of a path ending `/models`; plain text for
any other method than `POST`; else a message on the profile's wire, streamed if the body says `stream`.
Aux calls go to `aux.ndjson` and are counted in `run.json` `aux_calls`, never in `calls.ndjson`.
Any other call fails the run. The reason gives the method, configured route, tool count, byte count and SHA-256 of the body.
Other paths are hashed and queries are omitted. For a request mismatch the generator also reports
the last exact plan prompt and known tool result it can identify by agent and turn, with current state.
