import json
import pathlib

import model_fixture as fixture
from host_process import wait_for
from overview_fixture import world
from product_defaults import compaction_trigger, start_effort

PEER_PREFIX = (pathlib.Path(__file__).resolve().parents[2] / "src" / "peer_message.txt").read_text().split("{}", 1)[0]


class Replies(dict):

    def __getitem__(self, text):
        key = "peer" if text.startswith(PEER_PREFIX) else text
        replies = dict.__getitem__(self, key)
        return replies.pop(0) if len(replies) > 1 else replies[0]


def answer(text):
    return fixture.sse_answer(f"answer-{len(text)}", "reason", "message", text)[0]


def send(w, session, text):
    w.run("session", "send", "--store", w.store, "--session", session, input=text)


def wait_state(w, session, kind):
    fixture.wait_for(lambda: w.inspect(session)["work"]["state"]["kind"] == kind, f"{session} {kind}", timeout=15)


def cases():
    """SUI-121 a listing delta re-sends a creator whose descendant count changed, counting archived ones only on request."""
    model = "gpt-6-luna"
    middle_task, leaf_task, sibling_task = "Middle branch", "Leaf behind middle", "Visible sibling"

    def start(task, call):
        spec = {"model": model, "effort": start_effort(model), "compactAt": compaction_trigger("codex", model),
                "permissionMode": "bypass", "tools": ["start_agent"]}
        return "start_agent", call, json.dumps({"task": task, "attached": False, "spec": spec})

    replies = Replies({
        "create middle": [fixture.sse_tool_calls("middle", [start(middle_task, "middle")]), answer("Middle started")],
        "create sibling": [fixture.sse_tool_calls("sibling", [start(sibling_task, "sibling")]), answer("Sibling started")],
        middle_task: [answer("Middle ready")],
        "grow middle": [fixture.sse_tool_calls("leaf", [start(leaf_task, "leaf")]), answer("Leaf started")],
        leaf_task: [answer("Leaf complete")],
        sibling_task: [answer("Sibling complete")],
        "peer": [answer("Completion received")],
        "restore middle": [answer("Middle restored")],
    })
    with world("tree-counts", replies, call_ceiling=4) as w:
        root = w.session("--label", "Rollup parent", "--permission-mode", "bypass", "--tools", "start_agent")
        send(w, root, "create middle")
        wait_state(w, root, "finished")

        def listing(*args):
            return json.loads(w.run("session", "list", "--store", w.store, "--all", *args))

        def tree():
            return listing()["sessions"]

        first_tree = wait_for(tree, "the middle child", ready=lambda rows: len(rows) == 2)
        middle, = [entry["reference"] for entry in first_tree if entry["creator"] == root]
        wait_state(w, middle, "finished")
        send(w, middle, "grow middle")
        wait_for(tree, "the grandchild", ready=lambda rows: any(entry["creator"] == middle for entry in rows))
        send(w, root, "create sibling")
        rows = wait_for(tree, "the root, two children and grandchild", ready=lambda rows: len(rows) == 4)
        for entry in rows:
            wait_state(w, entry["reference"], "finished")
        listed, = [entry for entry in listing()["sessions"] if entry["reference"] == root]
        assert listed["descendant_count"] == "3", listed

        before = listing()["since"]
        w.run("session", "archive", "--store", w.store, "--session", middle)
        wait_for(lambda: w.inspect(middle)["archive_state"] == "archived", "middle archived")
        for options, count in (((), "1"), (("--include-archived",), "3")):
            delta = listing("--since", before, *options)
            assert delta["delta"] == "changed", delta
            rerendered, = [entry for entry in delta["sessions"] if entry["reference"] == root]
            removed, = [entry for entry in delta["sessions"] if entry["reference"] == middle]
            assert rerendered["descendant_count"] == count and removed["archive_state"] == "archived", delta
        archived = listing()["since"]
        send(w, middle, "restore middle")
        wait_for(lambda: listing("--since", archived)["sessions"], "the restore re-sends the creator",
                 ready=lambda rows: any(entry["reference"] == root and entry["descendant_count"] == "3" for entry in rows))
    print("overview tree counts: an archive re-sends the creator with its active and archived descendant counts, and a restore re-sends it whole", flush=True)
