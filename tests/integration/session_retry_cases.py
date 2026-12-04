import json
import os
import threading
from collections import deque

import model_fixture as fixture
from human_cli_fixture import admit, terminal_capture
from session_chrome_cases import Chrome, composing, private_chrome_command

RETRY_HINT = "ctrl+r retries"
RETRY_ANSWER = "Saved conversation resumed"
TOOL_RESULT = "retry-journey-saved-result"
DRAFT = "Keep this draft"


class Replies:
    def __init__(self, chrome):
        self.endpoint = chrome.endpoint
        self.scripts = {}
        self.endpoint.responses_by_input = self

    def script(self, latest_message, *responses):
        with self.endpoint.lock:
            self.scripts[latest_message] = deque(responses)

    def __getitem__(self, _last_part):
        request = json.loads(self.endpoint.requests[-1])
        latest_message = fixture_inputs(request, self.scripts)[-1]
        return self.scripts[latest_message].popleft()

    def requests(self, message):
        with self.endpoint.lock:
            requests = [json.loads(raw) for raw in self.endpoint.requests]
        return [request for request in requests if fixture_inputs(request, [message])]


def user_texts(request):
    return [part["text"] for item in request["input"]
            if item.get("role") == "user" and isinstance(item.get("content"), list)
            for part in item["content"] if "text" in part]


def fixture_inputs(request, messages):
    return [message for text in user_texts(request) for message in messages for _ in range(text.count(message))]


def answer(name, text):
    return fixture.sse_answer(name, name + "-reason", name + "-message", text)[0]


def tool_call(name, tool, args):
    return fixture.sse_tool_calls(name, [(tool, name + "-call", json.dumps(args))])


def rejected_reply():
    return fixture.ResponseSpec(b'{"error":{"message":"fixture rejection"}}', {}, 422)


def session_report(chrome, session, *flags):
    return fixture.command("session", "inspect", "--store", chrome.store, "--session", session, *flags)


def wait_for_failure(chrome, session):
    return fixture.wait_for(lambda: (report := session_report(chrome, session))["work"]["state"]["kind"] == "failed"
                            and report, "saved model failure")


def message_rows(chrome, session):
    return session_report(chrome, session, "--profile", "full")["full"]["messages"]


def retry_saved_conversation(chrome, replies, session, failed, inputs, release, *, next_model=None, tool_result=None):
    original_messages = message_rows(chrome, session)
    assert len(original_messages) == len(inputs), original_messages
    original_key = original_messages[-1]["command_key"]
    original = fixture.observe(chrome.store, original_key)
    assert original["state"] == "failed" and original["result"]["code"] == "provider_http_422", original
    before_retry = replies.requests(inputs[-1])
    if next_model is not None:
        configured = json.loads(private_chrome_command(chrome, "session", "configure", "--store", chrome.store,
                                                        "--session", session, "--model", next_model))
        assert configured["answer"]["status"] == "accepted", configured
    master, caller, _ = chrome.open(session, lambda frame: RETRY_HINT in frame)
    draft = chrome.frame(master, DRAFT.encode(), lambda frame: composing(frame, DRAFT))
    assert RETRY_HINT in draft, draft

    records = chrome.home / ".config/rui/requests"
    existing_records = set(records.glob("*.json"))
    try:
        capture = terminal_capture(master)
        os.write(master, b"\x12")
        fixture.wait_for(lambda: len(replies.requests(inputs[-1])) > len(before_retry)
                         or "Retry unavailable" in capture.completed, "Ctrl-R submitted a fresh model request")
        requests = replies.requests(inputs[-1])
        assert len(requests) == len(before_retry) + 1, ("Ctrl-R must send one model request", capture.completed, len(requests))
        retried = requests[-1]
        seen = fixture_inputs(retried, inputs + [DRAFT])
        assert seen == inputs, ("Ctrl-R copied a Message or sent the draft", seen)
        if tool_result is not None:
            outputs = [item for item in retried["input"] if item.get("type") == "function_call_output"]
            assert any(tool_result in json.dumps(item) for item in outputs), outputs
        assert before_retry[-1]["model"] == "gpt-6-sol", before_retry[-1]["model"]
        assert retried["model"] == (next_model or "gpt-6-sol"), retried["model"]
        frame = chrome.frame(master, b"", lambda screen: RETRY_HINT not in screen)
        assert composing(frame, DRAFT), frame

        processing = session_report(chrome, session)
        work = processing["work"]
        assert work["state"]["kind"] == "working" and work["actions"]["retry_offer"] is None, work
        assert work["turn"] != original["binding"]["turn"], work
        assert processing["pending_messages"] == "0", processing["pending_messages"]
        assert fixture.observe(chrome.store, original_key) == original
        waited = fixture.command("request", "wait", "--store", chrome.store, "--key", original_key)
        assert waited["observation"] == original, waited

        new_records = set(records.glob("*.json")) - existing_records
        assert len(new_records) == 1, new_records
        submitted = json.loads(new_records.pop().read_text())
        offer = failed["work"]["actions"]["retry_offer"]
        assert isinstance(offer, str) and offer.isascii() and offer.isdecimal(), failed
        assert (submitted["kind"], submitted["session"], submitted["retry_offer"]) == (
            "session_retry", session, offer), submitted
        retry_key = submitted["key"]
        assert retry_key != original_key, submitted
        receipt = fixture.observe(chrome.store, retry_key)
        assert (receipt["status"], receipt["kind"], receipt["target"], receipt["retry_offer"]) == (
            "accepted", "session_retry", session, offer), receipt
    finally:
        release.set()

    finished = chrome.frame(master, b"", lambda frame: RETRY_ANSWER in frame)
    assert composing(finished, DRAFT) and RETRY_HINT not in finished, finished
    assert fixture.observe(chrome.store, original_key) == original
    assert message_rows(chrome, session) == original_messages
    assert replies.requests(inputs[-1]) == requests
    chrome.leave(master, caller)


def agent_task_retry_uses_saved_tool_result():
    parent_input = "retry-journey-parent-task"
    child_input = "retry-journey-child-task"
    release = threading.Event()
    with Chrome("rui-retry-agent.", []) as chrome:
        replies = Replies(chrome)
        replies.script(parent_input, tool_call("retry-spawn", "start_agent", {
            "task": child_input, "attached": False, "spec": {"model": "gpt-6-sol"},
        }), answer("retry-parent-success", "Parent done"))
        replies.script(child_input, tool_call("retry-bash", "bash", {
            "cmd": f"printf 'run\\n' >> retry-tool-runs && printf '%s' {TOOL_RESULT}",
            "description": "Save a fixture effect and return its value", "timeout_ms": None,
        }), rejected_reply(), (answer("retry-child-success", RETRY_ANSWER), release))
        parent = chrome.session()
        admit(chrome.home, "session", "send", "--store", chrome.store, "--session", parent, input=parent_input)

        def failed_child():
            listing = fixture.command("session", "list", "--all", "--store", chrome.store)
            return next((item["reference"] for item in listing["sessions"]
                         if item["creator"] == parent and item["work"]["state"]["kind"] == "failed"), None)

        child = fixture.wait_for(failed_child, "failed child after tool result")
        effect = chrome.workspace / "retry-tool-runs"
        assert effect.read_text() == "run\n"
        assert len(replies.requests(child_input)) == 2
        retry_saved_conversation(chrome, replies, child, wait_for_failure(chrome, child), [child_input], release,
                                 next_model="gpt-5.5", tool_result=TOOL_RESULT)
        assert effect.read_text() == "run\n", "Ctrl-R repeated the saved Bash effect"


def peer_message_retry_keeps_earlier_person_message_once():
    earlier = "earlier person input"
    newer = "newer peer input"
    sender_input = "deliver test input"
    release = threading.Event()
    with Chrome("rui-retry-peer.", []) as chrome:
        replies = Replies(chrome)
        target = chrome.session()
        sender = chrome.session()
        recovered = (answer("retry-peer-success", RETRY_ANSWER), release)
        replies.script(earlier, answer("retry-earlier", "Earlier input accepted"), recovered)
        replies.script(newer, rejected_reply(), recovered)
        replies.script(sender_input, tool_call("retry-deliver", "message_agent", {"id": target, "text": newer}),
                       answer("retry-sender-success", "Sender done"))
        earlier_key = admit(chrome.home, "session", "send", "--store", chrome.store,
                            "--session", target, input=earlier)["request"]
        fixture.wait_for(lambda: fixture.command("request", "inspect", "--store", chrome.store,
                                                 "--key", earlier_key)["observation"]["state"] == "completed",
                         "earlier person Message completed")
        admit(chrome.home, "session", "send", "--store", chrome.store, "--session", sender, input=sender_input)
        retry_saved_conversation(chrome, replies, target, wait_for_failure(chrome, target), [earlier, newer], release)


def main():
    agent_task_retry_uses_saved_tool_result()
    peer_message_retry_keeps_earlier_person_message_once()
    print("session retry: Ctrl-R preserves saved Messages, tool effects, the original outcome and the draft", flush=True)
