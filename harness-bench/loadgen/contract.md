# Loadgen v1 timing contract

## 4. Responses replies

A tool reply, final answer or cutoff ends at the successful provider flush
of `response.completed`. A write can contain several due events. It must
include all bytes through `response.completed` and its flush must succeed.
A cancellation, write error or flush error before that point loses the
reply and fails the run. The failed call has no `sent_ns` and cannot be timed.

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

## 7. Call ledger and reduction

In `calls.ndjson`, use `begin_ns <= sent_ns < end_ns` for window membership.
Provider lateness is `sent_ns - due_ns`. A tool gap is the next request's
`received_ns - sent_ns` for that agent and turn, including follow-ups in
drain. Count negative gaps as flush overlaps and exclude them from the
percentiles. Subtract planned shell sleep once for Bash overhead. Missing
follow-ups fail reduction. Report the trailer outcomes separately. Never
use a failed run or invalid generator health for timing comparisons.
