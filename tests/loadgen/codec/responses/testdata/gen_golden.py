#!/usr/bin/env python3
"""Write the golden SSE replies that events_test.go compares Events against.

Run from tests/ci:
    cd /home/user/rui/tests/ci && python3 /home/user/rui/tests/loadgen/codec/responses/testdata/gen_golden.py

For each case it writes <name>.sse (the concatenated events, as sse_events returns them) and
<name>.json (the reply inputs, the arguments text, the event lengths and the arguments event index).
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, "/home/user/rui/tests/ci")

import loop_cost  # noqa: E402
import mixed_workload  # noqa: E402

OUT = Path(__file__).resolve().parent

CASES = {
    "answer-128": ("r7", False, loop_cost.Profile(1, 128, 0), None),
    "bash-430": ("r8", True, loop_cost.Profile(1, 430, 0),
                 mixed_workload.Call(1, 3, 430, "bash", 5.0, 16384)),
    "skill-256": ("r9", True, loop_cost.Profile(1, 256, 0),
                  mixed_workload.Call(1, 3, 256, "skill", 0, 1024)),
}

for name, (response_id, with_tool, profile, call) in CASES.items():
    events = loop_cost.sse_events(response_id, with_tool, profile, call)
    # The function call's output_item.done event carries the arguments; response.completed repeats them too.
    call_done = b'data: {"type":"response.output_item.done","output_index":1,'
    with_arguments = [i for i, event in enumerate(events) if event.startswith(call_done)]
    assert len(with_arguments) == (1 if with_tool else 0), name
    arguments = json.dumps(call.arguments, separators=(",", ":")) if call else ""
    golden = {
        "response_id": response_id,
        "reply_line": loop_cost.mixed_workload.REPLY_LINE,
        "reply_bytes": profile.reply_bytes,
        "tool_name": call.tool if call else "",
        "arguments": arguments,
        "args_index": with_arguments[0] if with_arguments else -1,
        "event_lengths": [len(event) for event in events],
    }
    (OUT / f"{name}.sse").write_bytes(b"".join(events))
    (OUT / f"{name}.json").write_text(json.dumps(golden, indent=2) + "\n")
    print(name, "events", len(events), "args_index", golden["args_index"], "bytes", sum(golden["event_lengths"]))
