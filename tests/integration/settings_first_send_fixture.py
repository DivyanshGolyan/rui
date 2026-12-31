import json
import os

import host_process
from human_cli_fixture import open_new_chat


def first_chat_message(master, invoke, store, records):
    def sessions():
        return {row["reference"] for row in invoke("session", "list", "--store", store)["sessions"]}

    before = set(records.glob("*.json"))
    existing = sessions()
    open_new_chat(master)
    assert set(records.glob("*.json")) == before, "opening New chat created a request"
    assert sessions() == existing, "opening New chat created a Session"

    text = "Settings defaults witness"
    os.write(master, text.encode() + b"\r")
    created = host_process.wait_for(lambda: sessions() - existing, "TUI first message admission")
    captured = set(records.glob("*.json")) - before
    assert len(captured) == 1, captured
    request = json.loads(captured.pop().read_text())
    assert request["kind"] == "message" and request["session"] == "" and request["require_model"] is True, request
    assert "workspace" not in request["configuration"], request
    assert request["text"] == {"state": "value", "value": text}, request
    receipt = invoke("request", "recover", request["key"])
    assert receipt["answer"]["replayed"] is True, receipt
    session = receipt["context"]["session"]
    assert created == {session} and sessions() == existing | {session}, receipt
    return request["configuration"], session
