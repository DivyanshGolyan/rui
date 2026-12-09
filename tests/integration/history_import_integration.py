#!/usr/bin/env python3
"""Imports one foreign conversation into a fresh Session over the Host's three import doors (#2081).

Drives /v1/history-import-begin, /v1/history-import-item and /v1/history-import-seal against a real
Host and canonical Store: an instructions item, a user item, an assistant item whose two calls the
source recorded as one result and one loss, a final assistant answer, then the seal. Re-sends a
landed item to show what a reader finds after a crash, and reads the Conversation back to show the
history the import wrote.
"""

import json
import shutil
import tempfile
import threading

from control_fixture import StreamingEndpoint, configure, message, raw_request, start_host
import host_process
from host_process import canonical_fixture_root, dispose_all
from host_fixture import conversation_rows, dispose_endpoint, request, row_kind


LOST_RESULT = "The source of this imported history stopped before this call returned. Rui did not run it."
SOURCE = {"system": "pi-durable", "version": "pi-durable-1.6.0", "id": "maps/conversation-1"}

INSTRUCTIONS_ITEM = json.dumps({"kind": "instructions", "text": "be brief"})
USER_ITEM = json.dumps({"kind": "user", "parts": [{"kind": "text", "text": "read notes.md and plan.md"}]})
CALLS_ITEM = json.dumps({
    "kind": "assistant",
    "dialect": "openai_responses",
    "model": "gpt-6-sol",
    "replies": [
        {"kind": "reasoning", "bag": json.dumps({"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "opaque"})},
        {"kind": "text", "text": "Reading both."},
        {"kind": "call", "call_id": "call-1", "name": "read_file", "arguments": json.dumps({"path": "notes.md"}),
         "result": {"outcome": "succeeded", "parts": [{"kind": "text", "text": "the notes"}]}},
        {"kind": "call", "call_id": "call-2", "name": "read_file", "arguments": json.dumps({"path": "plan.md"}),
         "result": {"outcome": "lost", "parts": []}},
    ],
})
PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
PICTURED_RESULT = {"outcome": "succeeded", "parts": [{"kind": "image", "media_type": "image/png", "data": PIXEL_PNG}]}
PICTURED_USER = json.dumps({"kind": "user", "parts": [
    {"kind": "text", "text": "what is this?"},
    {"kind": "image", "media_type": "image/png", "data": PIXEL_PNG},
]})


def calls_item(second_result):
    """The two-call item with another result for its second call, which lands after the first."""
    item = json.loads(CALLS_ITEM)
    item["replies"][3]["result"] = second_result
    return json.dumps(item)


# Another provider wrote this item's reasoning, so the Host drops it and says how many it dropped.
ANSWER_ITEM = json.dumps({
    "kind": "assistant",
    "dialect": "anthropic_messages",
    "model": "gpt-6-sol",
    "replies": [
        {"kind": "reasoning", "bag": json.dumps({"type": "thinking", "thinking": "plan", "signature": "sig"})},
        {"kind": "text", "text": "Here is the plan."},
    ],
})


def post(socket_path, store, route, kind, **fields):
    body = json.dumps({"version": host_process.WIRE_VERSION, "kind": kind, "store": str(store), **fields}).encode()
    head, reply = raw_request(socket_path, route, body)
    status = int(head.split(b" ", 2)[1])
    return status, json.loads(reply)


def begin(socket_path, store, session, source=SOURCE, transcript_version="1"):
    return post(socket_path, store, "/v1/history-import-begin", "history_import_begin",
                session=session, source=source, transcript_version=transcript_version)


def land(socket_path, store, session, import_id, ordinal, item):
    return post(socket_path, store, "/v1/history-import-item", "history_import_item",
                session=session, import_id=import_id, ordinal=str(ordinal), value=item)


def seal(socket_path, store, import_id, item_count):
    return post(socket_path, store, "/v1/history-import-seal", "history_import_seal",
                import_id=import_id, item_count=str(item_count))


def refusal(answer):
    status, reply = answer
    assert status == 409 and reply["type"] == "invocation_error", answer
    return reply["code"]


def landed(answer, dropped_reasoning):
    status, reply = answer
    assert status == 200, answer
    assert reply == {"landed": True, "dropped_reasoning": str(dropped_reasoning)}, reply


def content(socket_path, store, session, row):
    head, body = request(socket_path, store, "/v1/activity-content", "activity_content", session,
                         position=row["position"], ordinal=row["ordinal"])
    assert head.startswith(b"HTTP/1.1 200 "), (head, body)
    return body.decode()


def main():
    state = canonical_fixture_root(tempfile.mkdtemp(prefix="rui-history-import-"))
    store = state / "store"
    store.mkdir(mode=0o700)
    endpoint = StreamingEndpoint()
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    process = None
    try:
        thread.start()
        process, fields = start_host(store, f"http://127.0.0.1:{endpoint.server_address[1]}/responses")
        socket_path = fields["socket"]
        session = configure(state, store, "import-config")

        # A fresh Session binds to the source once, and says where the import stands.
        status, begun = begin(socket_path, store, session)
        assert status == 200, begun
        import_id = begun["import_id"]
        assert begun == {"import_id": import_id, "next_ordinal": "0", "sealed": False}, begun
        assert begin(socket_path, store, session)[1] == begun, "a repeated begin answers the same import"

        # What this Host does not read or cannot land is refused by name, and nothing lands.
        assert refusal(begin(socket_path, store, session, transcript_version="2")) == "unsupported_transcript_version"
        assert refusal(begin(socket_path, store, session, source={**SOURCE, "system": ""})) == "invalid_source"
        # A head summarises input, so one with nothing before it has nothing to summarise.
        assert refusal(land(socket_path, store, session, import_id, 0, '{"kind":"head","first_kept":0}')) == "head_before_input"
        assert refusal(land(socket_path, store, session, import_id, 0, '{"kind":"user"')) == "malformed"
        assert refusal(land(socket_path, store, session, import_id, 0,
                            '{"kind":"user","parts":[{"kind":"image","media_type":"image/gif","data":"R0lG"}]}')) == "unsupported_image"
        assert refusal(land(socket_path, store, session, import_id, 1, USER_ITEM)) == "session_importing"
        assert refusal(seal(socket_path, store, str(int(import_id) + 1), 0)) == "import_not_found"

        # One item per request, in order: the source's system prompt, a Message, then an assistant
        # item over several commits.
        landed(land(socket_path, store, session, import_id, 0, INSTRUCTIONS_ITEM), 0)
        landed(land(socket_path, store, session, import_id, 1, USER_ITEM), 0)
        landed(land(socket_path, store, session, import_id, 2, CALLS_ITEM), 0)
        landed(land(socket_path, store, session, import_id, 3, ANSWER_ITEM), 1)

        # What a reader finds after a crash: an item that fully landed is no longer next, and a
        # user or instructions item it re-sends replays the commit its step already keyed.
        assert refusal(land(socket_path, store, session, import_id, 2, CALLS_ITEM)) == "not_next"
        landed(land(socket_path, store, session, import_id, 1, USER_ITEM), 0)
        landed(land(socket_path, store, session, import_id, 0, INSTRUCTIONS_ITEM), 0)

        # A count that is not what landed leaves the import open and says how much landed.
        assert seal(socket_path, store, import_id, 3) == (200, {"sealed": False, "landed": "4"}), "a short count seals nothing"
        assert seal(socket_path, store, import_id, 4) == (200, {"sealed": True, "landed": "4"})
        assert seal(socket_path, store, import_id, 4) == (200, {"sealed": True, "landed": "4"}), "sealing twice is sealed"
        assert begin(socket_path, store, session)[1] == {"import_id": import_id, "next_ordinal": "4", "sealed": True}
        assert refusal(land(socket_path, store, session, import_id, 4, USER_ITEM)) == "session_importing"

        # The imported conversation reads back as the Session's own history.
        rows = conversation_rows(socket_path, store, session)
        assert [row_kind(row) for row in rows] == [
            "user", "assistant", "tool_result", "tool_result", "assistant",
        ], [row_kind(row) for row in rows]
        texts = [content(socket_path, store, session, row) for row in rows]
        assert texts == ["read notes.md and plan.md", "Reading both.", "the notes", LOST_RESULT, "Here is the plan."], texts
        assert rows[0]["value"]["user"]["key"] == f"rui.core/import/{import_id}/1", rows[0]
        assert [row["value"]["tool_result"]["presentation"]["code"] for row in rows[2:4]] == ["succeeded", "indeterminate"], rows
        assert rows[-1]["value"]["assistant"]["final"], rows[-1]

        # The imported system prompt is the Session's own instructions, read where its model read them.
        instructions = conversation_rows(socket_path, store, session, kinds=("instruction",))
        assert [content(socket_path, store, session, row) for row in instructions] == ["be brief"], instructions

        # An image the source recorded lands with the user Message or the result that holds it, so
        # that input is the Session's own part list and its text is not read as one value.
        resumed = configure(state, store, "import-resume-config")
        resume_source = {**SOURCE, "id": "maps/conversation-resume"}
        resume_id = begin(socket_path, store, resumed, source=resume_source)[1]["import_id"]
        landed(land(socket_path, store, resumed, resume_id, 0, PICTURED_USER), 0)
        landed(land(socket_path, store, resumed, resume_id, 1, calls_item(PICTURED_RESULT)), 0)
        # Its results were its item's last, so the item counted: sent again it is no longer next.
        # An item stopped between its own commits resumes in the Store's tests, which own that rule.
        assert refusal(land(socket_path, store, resumed, resume_id, 1, calls_item(PICTURED_RESULT))) == "not_next"
        landed(land(socket_path, store, resumed, resume_id, 2, ANSWER_ITEM), 1)
        assert seal(socket_path, store, resume_id, 3) == (200, {"sealed": True, "landed": "3"})
        resumed_rows = conversation_rows(socket_path, store, resumed)
        assert [row_kind(row) for row in resumed_rows] == [
            "user", "assistant", "tool_result", "tool_result", "assistant",
        ], [row_kind(row) for row in resumed_rows]
        assert content(socket_path, store, resumed, resumed_rows[2]) == "the notes", resumed_rows
        assert resumed_rows[0]["value"]["user"]["content"]["type"] == "parts", resumed_rows[0]
        pictured = resumed_rows[3]["value"]["tool_result"]
        assert pictured["presentation"]["code"] == "succeeded", pictured
        assert pictured["content"]["type"] == "parts", pictured

        # Counted before the message below, which is the one request that does reach the provider.
        assert endpoint.counts()[0] == 0, "an import asks no provider for anything"

        # A Session the import did not bind refuses one: imported history comes first or not at all.
        used = configure(state, store, "import-used-config")
        message(state, store, "import-used-message", used, "hello")
        assert refusal(begin(socket_path, store, used, source={**SOURCE, "id": "maps/conversation-2"})) == "session_not_fresh"
        assert refusal(begin(socket_path, store, used)) == "source_in_other_session"
    finally:
        dispose_all(endpoint.release.set,
                    lambda: dispose_endpoint(process, endpoint, thread, 3),
                    lambda: shutil.rmtree(state))


if __name__ == "__main__":
    host_process.enter()
    main()
