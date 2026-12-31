import json
import pathlib
import threading

import model_fixture as fixture
import h2_fixture
import overview_fixture
from host_process import READY_TRANSPORT, start_ready_process
from host_process import wait_for
from tool_profile_fixture import profile_worlds
from product_defaults import CATALOG, DEFAULTS, EFFORTS, compaction_trigger, start_effort


PEER_PREFIX = (pathlib.Path(__file__).resolve().parents[2] / "src" / "peer_message.txt").read_text().split("{}")[0]


def answer(name):
    return fixture.sse_answer(name, name + "-reason", name + "-message", name + " answered")[0]


def profile(w, session, allowed, loaded, permission=None):
    saved = w.inspect(session)["session"]
    assert "workspace" not in saved, saved
    assert saved["tools"] == sorted(allowed), saved
    assert saved["loaded_tools"] == sorted(loaded), saved
    if permission is not None:
        assert saved["permission_mode"] == permission, saved
    return saved


def declarations(request):
    tools = list(request.get("tools", []))
    for item in request["input"]:
        if item.get("type") == "additional_tools":
            tools.extend(item["tools"])
    names = []
    for tool in tools:
        if tool["type"] == "function":
            names.append(tool["name"])
        else:
            assert tool["type"] == "web_search", tool
            names.append("web_search")
    assert len(names) == len(set(names)), ("duplicate declarations", names)
    return set(names)


def requests_for(w, session):
    with w.endpoint.lock:
        bodies = [json.loads(body) for body in w.endpoint.requests]
    return [body for body in bodies if fixture.instructions_session(fixture.request_system_prompt(body)) == session]


def finished(w, session):
    report = wait_for(lambda: w.inspect(session), "tool-profile Message completes",
                      ready=lambda report: report["work"]["state"]["kind"] == "finished")
    assert report["recent_messages"][-1]["outcome"] == "completed", report
    return report


def first_request(w, session, loaded):
    finished(w, session)
    request, = requests_for(w, session)
    assert declarations(request) == set(loaded), request
    return request


def references(w):
    return {row["reference"] for row in json.loads(w.run("session", "list", "--store", w.store))["sessions"]}


def fresh_callers(world, engine):
    allowed = DEFAULTS.tools.split(",")
    loaded = allowed
    replies = {name: answer(name) for name in ("configured", "started")}
    with world("fresh-tool-profile", replies) as w:
        configured = w.session()
        profile(w, configured, allowed, loaded)
        assert requests_for(w, configured) == []
        w.run("session", "send", "--session", configured, input="configured")
        first_request(w, configured, loaded)

        started = json.loads(w.run("session", "start", input="started"))
        session = started["context"]["session"]
        profile(w, session, allowed, loaded)
        first_request(w, session, loaded)
    print(f"tool profiles ({engine}): fresh CLI configure and start save allowed/loaded sets and offer only loaded tools", flush=True)


def model_discovery(world, engine):
    with world("list-models") as w:
        def configure(*args):
            reply = json.loads(w.run("session", "configure", "--store", w.store,
                                     "--connection", "codex", "--model", "gpt-6.2-sol", *args))
            return reply["answer"]["session"]

        w.endpoint.responses_by_input = None
        w.endpoint.responses.extend([
            fixture.sse_tool_calls("model-discovery", [
                ("list_models", "calling-connection", "{}"),
                ("list_models", "named-model", json.dumps({"model": "gpt-6.2-sol"})),
                ("start_agent", "unknown-preset", json.dumps({"task": "probe", "attached": True, "preset": "missing"})),
            ]),
            answer("lists-models"),
        ])
        parent = configure()
        w.run("session", "send", "--session", parent, input="discover models")
        finished(w, parent)
        first, *continuations = requests_for(w, parent)
        assert "list_models" in declarations(first), first
        outputs = {item["call_id"]: item["output"] for request in continuations for item in request["input"]
                   if item.get("type") == "function_call_output"}
        caller = json.loads(outputs["calling-connection"])
        assert caller["configured_connections"] == ["codex"] and caller["presets"] == [], caller
        assert [row["connection"] for row in caller["connections"]] == ["codex"], caller
        matches = json.loads(outputs["named-model"])
        candidate, = matches["connections"]
        assert candidate["connection"] == "codex" and candidate["source"] == "catalog", matches
        assert not candidate["confirmed"], matches
        assert "unknown preset" in outputs["unknown-preset"] and "list_models" in outputs["unknown-preset"], outputs
        for name, tools, loaded in (
            ("saved-default", [tool for tool in DEFAULTS.tools.split(",") if tool != "list_models"], None),
            ("saved-restricted", ["shell", "find_tools", "start_agent"], ["find_tools", "start_agent"]),
        ):
            initial = tools if loaded is None else loaded
            session = configure("--tools", ",".join(tools), "--loaded-tools", ",".join(initial),
                                "--permission-mode", "ask")
            saved = profile(w, session, tools, initial, "ask")
            w.endpoint.responses.append(answer(name + "-before"))
            w.run("session", "send", "--session", session, input=name + " before opt-in")
            first_request(w, session, initial)

            allowed_with_discovery = saved["tools"] + ["list_models"]
            loaded_with_discovery = saved["loaded_tools"] + ["list_models"]
            w.run("session", "configure", "--session", session,
                  "--tools", ",".join(allowed_with_discovery), "--loaded-tools", ",".join(loaded_with_discovery))
            profile(w, session, allowed_with_discovery, loaded_with_discovery, "ask")
            w.endpoint.responses.extend([
                fixture.sse_tool_calls(name + "-discovery", [("list_models", name + "-list", "{}")]),
                answer(name + "-after"),
            ])
            w.run("session", "send", "--session", session, input=name + " after opt-in")
            finished(w, session)
            _, after, continuation = requests_for(w, session)
            assert declarations(after) == set(loaded_with_discovery), after
            result, = [item for item in continuation["input"] if item.get("call_id") == name + "-list"
                       and item.get("type") == "function_call_output"]
            assert json.loads(result["output"])["configured_connections"] == ["codex"], result
    print(f"tool profiles ({engine}): list_models is offered and resolves against the caller's catalog", flush=True)



class ChoiceHandler(fixture.SuccessHandler):
    def do_GET(self):
        assert self.path in ("/alpha/v1/models", "/beta/v1/models"), self.path
        ids = self.server.listed_models(self.path)
        body = json.dumps({"data": [{"id": model} for model in ids]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


class ChoiceEndpoint(fixture.SuccessEndpoint):
    def __init__(self, *args):
        super().__init__(*args)
        self.RequestHandlerClass = ChoiceHandler

    def listed_models(self, path):
        return ("gpt-6-luna",)


def start_choice_host(store, endpoint, *options, call_ceiling):
    base = endpoint.removesuffix("/responses")
    connections = [{"name": name, "label": name.title(), "base_url": f"{base}/{name}/v1",
                    "credential": {"kind": "none"}, "headers": [], "refusals": [],
                    "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": False}],
                    "assign": [], "models": {"list": "openai"}} for name in ("alpha", "beta")]
    args = fixture.host_arguments(store, endpoint, "--set", "connections=" + json.dumps(connections),
                                  "--set", "models.catalogUrl=http://127.0.0.1:1/catalog",
                                  *options, call_ceiling=call_ceiling)
    return start_ready_process(args, required_fields=READY_TRANSPORT)


class HeldChoiceEndpoint(ChoiceEndpoint):
    def __init__(self, *args):
        super().__init__(*args)
        self.requested = {name: threading.Event() for name in ("alpha", "beta")}
        self.release = {name: threading.Event() for name in self.requested}
        self.list_requests = []

    def listed_models(self, path):
        name = path.split("/")[1]
        with self.lock:
            self.list_requests.append(name)
        self.requested[name].set()
        fixture.hold(self, self.release[name], "model list for " + name)
        return ("gpt-6-luna",) if name == "alpha" else ()


def model_choice_refresh(*, prewarm=False):
    ready = {}

    def start_host(store, endpoint, *, call_ceiling):
        host, fields = start_choice_host(store, endpoint, call_ceiling=call_ceiling)
        ready.update(fields)
        return host

    class Replies(dict):
        def __missing__(self, text):
            if text.startswith(PEER_PREFIX):
                return answer("selected-child-ending")
            model = models[text]
            self[text] = answer(text)
            args = {"task": "selected child", "attached": False, "spec": {"model": model}}
            return fixture.sse_tool_calls(text, [("start_agent", text, json.dumps(args))])

    models = {"unknown": "gpt-6-luna", "pending": "gpt-6-luna", "confirmed": "gpt-6-luna",
              "unavailable": "unlisted-model"}
    replies = Replies({"selected child": answer("selected-child")})
    with overview_fixture.world("choice-refresh", replies, host_factory=start_host,
                                endpoint_factory=HeldChoiceEndpoint, call_ceiling=2) as w:
        parent = w.session("--tools", "start_agent")

        def select(case):
            w.run("session", "send", "--store", w.store, "--session", parent, input=case)
            finished(w, parent)
            outputs = {item["call_id"]: item["output"] for request in requests_for(w, parent)
                       for item in request["input"] if item.get("type") == "function_call_output"}
            return outputs[case]

        def model_lists(**options):
            return h2_fixture.closed_host_request(ready["socket"], w.store, "model_list", **options)

        def observe(name):
            ticket = tickets[name]
            return model_lists(mode="observe", connection=name, instance=ticket["instance"],
                               generation=ticket["generation"])["status"]

        try:
            for name, requested in w.endpoint.requested.items():
                assert requested.wait(timeout=5), name
            tickets = {name: model_lists(mode="refresh", connection=name) for name in w.endpoint.requested}
            if prewarm:
                w.endpoint.release["alpha"].set()
                wait_for(lambda: observe("alpha"), "alpha model list is live", ready=lambda status: status == "succeeded")
            for case in ("unknown", "pending"):
                result = select(case)
                assert "Model availability is refreshing" in result and "Nothing was started" in result, result
                assert observe("beta") == "pending"
                assert observe("alpha") == ("succeeded" if prewarm else "pending")
        finally:
            for release in w.endpoint.release.values():
                release.set()

        wait_for(lambda: [observe(name) for name in tickets], "both model lists are live",
                 ready=lambda statuses: statuses == ["succeeded", "succeeded"])
        result = select("unavailable")
        assert "No connection has confirmed this model" in result and "Nothing was started" in result, result
        assert references(w) == {parent}
        result = select("confirmed")
        child, = references(w) - {parent}
        assert child in result and "Started " in result, result
        saved = w.inspect(child)["session"]
        assert saved["connection"] == "alpha" and saved["model"] == models["confirmed"], saved
        first_request(w, child, ["start_agent"])
        with w.endpoint.lock:
            assert sorted(w.endpoint.list_requests) == ["alpha", "beta"], w.endpoint.list_requests
    print("tool profiles (sqlite): child route selection preserves in-flight and completed listings before starting a confirmed route", flush=True)


class ChildChoiceReplies(dict):
    def __init__(self, preset):
        super().__init__()
        self.preset = preset
        self.parent_requests = 0

    def __bool__(self):
        return True

    def __getitem__(self, text):
        if text == "choice parent":
            self.parent_requests += 1
            if self.parent_requests == 1:
                missing = {"task": "missing model", "attached": False}
                args = {"task": "selected child", "attached": False}
                if self.preset:
                    args["preset"] = "review"
                else:
                    args["spec"] = {"model": "gpt-6-sol", "connection": "codex"}
                return fixture.sse_tool_calls("choice-start", [
                    ("start_agent", "missing", json.dumps(missing)),
                    ("start_agent", "selected", json.dumps(args)),
                ])
            if self.parent_requests == 2:
                args = {"task": "ambiguous child", "attached": False, "spec": {"model": "gpt-6-luna"}}
                widening = {"task": "forbidden child", "attached": False,
                            "spec": {"model": "gpt-6-luna", "connection": "codex", "tools": ["web_search"]}}
                return fixture.sse_tool_calls("ambiguous-start", [
                    ("start_agent", "ambiguous", json.dumps(args)),
                    ("start_agent", "widening", json.dumps(widening)),
                ])
            return answer("choice-parent")
        if text.startswith(PEER_PREFIX):
            return answer("choice-child-ending")
        if text in self:
            payload = super().__getitem__(text)
            self[text] = answer(text)
            return payload
        assert text == "selected child", text
        return answer("selected-child")


def inherited_choice_does_not_seed():
    ready = {}

    def start_host(store, endpoint, *, call_ceiling):
        host, fields = start_choice_host(store, endpoint,
                                         "--set", 'presets.review={"model":"gpt-6-luna","connection":"codex"}',
                                         "--set", 'presets.modelonly={"model":"gpt-6-luna"}',
                                         call_ceiling=call_ceiling)
        ready.update(fields)
        return host

    for preset in (False, True):
        replies = ChildChoiceReplies(preset)
        with overview_fixture.world("choice-provenance", replies, host_factory=start_host,
                                    endpoint_factory=ChoiceEndpoint, call_ceiling=2) as w:
            for name in ("codex", "alpha", "beta"):
                ticket = h2_fixture.closed_host_request(ready["socket"], w.store, "model_list", mode="refresh", connection=name)
                def refreshed():
                    result = h2_fixture.closed_host_request(ready["socket"], w.store, "model_list", mode="observe", connection=name,
                                                           instance=ticket["instance"], generation=ticket["generation"])
                    return result if result["status"] == ("unlisted" if name == "codex" else "succeeded") else None
                wait_for(refreshed, "live model list for " + name)
            listing = h2_fixture.closed_host_request(ready["socket"], w.store, "model_list")
            sources = {entry["connection"]: entry for entry in listing["connections"]}
            assert sources["codex"]["source"] == "catalog" and sources["codex"]["catalog_provider"] == "openai", sources
            luna = CATALOG["gpt-6-luna"]
            assert {"id": "gpt-6-luna", "known": True, "refused": [], "context_window": luna.context_window,
                    "efforts": list(luna.efforts)} in sources["codex"]["models"], sources
            for name in ("alpha", "beta"):
                assert sources[name] == {
                    "connection": name, "source": "live", "catalog_provider": None,
                    "models": [{"id": "gpt-6-luna", "known": False, "refused": [],
                                "context_window": None, "efforts": list(EFFORTS)}],
                }, sources
            parent = w.session("--tools", "shell,find_tools,start_agent", "--loaded-tools", "find_tools,start_agent",
                               "--permission-mode", "ask")
            w.run("session", "send", "--store", w.store, "--session", parent, input="choice parent")
            finished(w, parent)
            outputs = {item["call_id"]: item["output"] for request in requests_for(w, parent)
                       for item in request["input"] if item.get("type") == "function_call_output"}
            assert "Multiple connections" in outputs["ambiguous"] and "ask the user" in outputs["ambiguous"], outputs
            assert "spec.model is required" in outputs["missing"], outputs
            assert "Started " in outputs["selected"], outputs
            assert "web_search" in outputs["widening"] and "Nothing was started" in outputs["widening"], outputs
            listing = json.loads(w.run("session", "list", "--store", w.store))["sessions"]
            children = [row["reference"] for row in listing if row["creator"] == parent]
            assert len(children) == 1 and children[0] in outputs["selected"], (children, outputs)
            tools = ["shell", "find_tools", "start_agent"]
            child = profile(w, children[0], tools, tools, "ask")
            assert child["connection"] == "codex" and child["model"] == ("gpt-6-luna" if preset else "gpt-6-sol"), child
            first_request(w, children[0], tools)
            profile(w, parent, tools, ["find_tools", "start_agent"], "ask")
            if not preset:
                continue
            for case, route, expected in (
                ("override", {"preset": "modelonly", "spec": {"connection": "alpha"}}, "alpha"),
                ("reuse", {"preset": "modelonly"}, "alpha"),
                ("preset-only", {"preset": "review"}, "codex"),
                ("model-only", {"preset": "review", "spec": {"model": "gpt-6-luna"}}, "codex"),
                ("unserved", {"preset": "modelonly", "spec": {"connection": "missing"}}, None),
                ("retained", {"preset": "modelonly"}, "alpha"),
            ):
                args = {"task": "selected child", "attached": False, **route}
                replies[case] = fixture.sse_tool_calls(case, [("start_agent", case, json.dumps(args))])
                before = references(w)
                w.run("session", "send", "--store", w.store, "--session", parent, input=case)
                finished(w, parent)
                outputs = {item["call_id"]: item["output"] for request in requests_for(w, parent)
                           for item in request["input"] if item.get("type") == "function_call_output"}
                created = references(w) - before
                if expected is None:
                    assert not created and "'missing' is not configured" in outputs[case], outputs
                else:
                    assert len(created) == 1, (case, outputs[case])
                    child_id, = created
                    assert w.inspect(child_id)["session"]["connection"] == expected, case
                    first_request(w, child_id, tools)
    print("tool profiles (sqlite): only explicit connections seed later preset launches", flush=True)


def restrictions(world, engine):
    cases = (
        ("none", None, [], []),
        ("shell", None, ["shell"], ["shell"]),
        ("shell,web_search", None, ["shell", "web_search"], ["shell", "web_search"]),
        ("shell,find_tools", "find_tools", ["shell", "find_tools"], ["find_tools"]),
        ("none", "none", [], []),
    )
    replies = {f"restricted-{index}": answer(f"restricted-{index}") for index in range(len(cases))}
    replies["narrowed-fresh"] = answer("narrowed-fresh")
    with world("restricted-tool-profile", replies) as w:
        narrowed = w.session()
        original = profile(w, narrowed, DEFAULTS.tools.split(","), DEFAULTS.tools.split(","))
        w.run("session", "configure", "--session", narrowed, "--tools", "shell,read_transcript,start_agent")
        next_tools = ["shell", "read_transcript", "start_agent"]
        current = profile(w, narrowed, next_tools, next_tools)
        assert int(current["revision"]) == int(original["revision"]) + 1, current
        rejected = json.loads(w.run("session", "configure", "--session", narrowed,
                                    "--loaded-tools", "shell,read_transcript", expect=3))
        assert rejected["answer"]["code"] == "loaded_tools_unreachable", rejected
        assert profile(w, narrowed, next_tools, next_tools)["revision"] == current["revision"]
        w.run("session", "send", "--session", narrowed, input="narrowed-fresh")
        first_request(w, narrowed, next_tools)
        for index, (tools, initial, allowed, loaded) in enumerate(cases):
            args = ["--tools", tools, "--permission-mode", "ask"]
            if initial is not None:
                args += ["--loaded-tools", initial]
            session = w.session(*args)
            original = profile(w, session, allowed, loaded, "ask")
            w.run("session", "configure", "--session", session, "--label", "kept restriction")
            revised = profile(w, session, allowed, loaded, "ask")
            assert int(revised["revision"]) == int(original["revision"]) + 1, revised
            w.run("session", "send", "--session", session, input=f"restricted-{index}")
            first_request(w, session, loaded)
            profile(w, session, allowed, loaded, "ask")
    print(f"tool profiles ({engine}): explicit empty/restricted selections, explicit loaded subsets, and label updates preserve authority and first wire", flush=True)


def discovery(world, engine):
    allowed = DEFAULTS.tools.split(",")
    loaded = ["shell", "find_tools"]
    loaded_after_discovery = set(loaded) | {"read_transcript", "search_sessions"}
    with world("tool-profile-discovery") as w:
        w.endpoint.responses_by_input = None
        for name, args, words, initial, final, offered, tools in (
            ("subset", ["--loaded-tools", ",".join(loaded)], "read_transcript", loaded, loaded_after_discovery, loaded_after_discovery, allowed),
            ("restricted", ["--tools", "find_tools"], "shell", ["find_tools"], ["find_tools"], {"find_tools"}, ["find_tools"]),
        ):
            session = w.session(*args)
            profile(w, session, tools, initial)
            w.endpoint.responses.extend([
                fixture.sse_tool_calls(name + "-search", [("find_tools", name + "-find", json.dumps({"words": words}))]),
                answer(name + "-found"),
            ])
            w.run("session", "send", "--session", session, input="discover " + name)
            finished(w, session)
            first, second = requests_for(w, session)
            assert declarations(first) == set(initial), first
            assert declarations(second) == offered, second
            output, = [item for item in second["input"] if item.get("call_id") == name + "-find"
                       and item.get("type") == "function_call_output"]
            assert output["output"], output
            profile(w, session, tools, final)
    print(f"tool profiles ({engine}): discovery loads deferred read_transcript and preserves a restricted Session", flush=True)


class ChildReplies(dict):
    def __init__(self):
        super().__init__()
        self.parent_requests = 0
        self.model = None
        self.connection = None

    def __bool__(self):
        return True

    def __getitem__(self, text):
        if text == "restricted parent":
            self.parent_requests += 1
            if self.parent_requests == 1:
                spec = {"model": self.model, "connection": self.connection, "permissionMode": "ask"}
                calls = []
                for name, tools in (("narrowed child", ["read_transcript"]), ("forbidden child", ["shell"])):
                    arguments = {"task": name, "attached": True, "spec": {**spec, "tools": tools}}
                    calls.append(("start_agent", name, json.dumps(arguments)))
                return fixture.sse_tool_calls("restricted-parent-calls", calls)
            return answer("parent")
        if text.startswith(PEER_PREFIX):
            return answer("child-ending-received")
        assert text == "narrowed child", text
        return answer("child")


def attached_child(world, engine):
    replies = ChildReplies()
    with world("attached-tool-profile", replies, call_ceiling=2) as w:
        parent = w.session("--tools", "read_transcript,start_agent", "--permission-mode", "ask")
        parent_saved = profile(w, parent, ["read_transcript", "start_agent"], ["read_transcript", "start_agent"], "ask")
        replies.model = parent_saved["model"]
        replies.connection = parent_saved["connection"]
        w.run("session", "send", "--session", parent, input="restricted parent")
        finished(w, parent)
        children = [session for session in references(w) if w.inspect(session)["session"]["parent"] == parent]
        child, = children
        saved = profile(w, child, ["read_transcript"], ["read_transcript"], "ask")
        assert saved["connection"] == replies.connection, saved
        first = first_request(w, child, ["read_transcript"])
        assert first["model"] == saved["model"] == replies.model, first
        assert first["reasoning"] == {"effort": start_effort(replies.model)}, first
        assert saved["compaction_trigger"] == str(compaction_trigger(replies.connection, replies.model)), saved
        plan_model = "gpt-6.1-sol"
        w.run("session", "configure", "--session", child, "--model", plan_model)
        switched = profile(w, child, ["read_transcript"], ["read_transcript"], "ask")
        assert switched["model"] == plan_model, switched
        assert switched["compaction_trigger"] == str(compaction_trigger(replies.connection, plan_model)), switched
        assert switched["compaction_trigger"] != saved["compaction_trigger"], switched
        requests = requests_for(w, parent)
        assert all(declarations(request) == {"read_transcript", "start_agent"} for request in requests), requests
        outputs = {item["call_id"]: item["output"] for request in requests for item in request["input"]
                   if item.get("type") == "function_call_output"}
        assert "narrowed child" in outputs and "forbidden child" in outputs, outputs
        assert "shell" in outputs["forbidden child"] and "Nothing was started" in outputs["forbidden child"], outputs
        profile(w, parent, ["read_transcript", "start_agent"], ["read_transcript", "start_agent"], "ask")
    print(f"tool profiles ({engine}): attached children keep narrowed tools and reject widening beyond their parent", flush=True)


class RefusalHandler(fixture.SuccessHandler):
    def request_text(self, request):
        message = next(item for item in reversed(request["input"]) if item.get("role") == "user")
        return message["content"][-1]["text"]


class RefusalEndpoint(fixture.SuccessEndpoint):
    def __init__(self, *args):
        super().__init__(*args)
        self.RequestHandlerClass = RefusalHandler


class RefusedChildReplies(dict):
    def __init__(self):
        super().__init__()
        self.release = threading.Event()
        self.parent_requests = 0
        self.peer_requests = 0
        self.model = None

    def __bool__(self):
        return True

    def __getitem__(self, text):
        if text == "refusal parent":
            self.parent_requests += 1
            if self.parent_requests == 1:
                arguments = {"task": "refusal child", "attached": True, "spec": {"model": self.model, "connection": "codex"}}
                return fixture.sse_tool_calls("refusal-start", [("start_agent", "start-child", json.dumps(arguments))])
            return answer("parent-started")
        if text == "refusal child":
            failure = fixture.ResponseSpec(b'{"error":{"code":"model_not_found","message":"No such model."}}', {}, 404)
            return failure, self.release
        assert "Refresh model availability with list_models" in text, text
        self.peer_requests += 1
        if self.peer_requests == 1:
            return fixture.sse_tool_calls("refusal-refresh", [("list_models", "refresh-model", json.dumps({"model": self.model, "refresh": True}))])
        return answer("parent-received-refusal")


def child_model_refusal(world, engine):
    replies = RefusedChildReplies()
    with world("child-model-refusal", replies, call_ceiling=2, endpoint_factory=RefusalEndpoint) as w:
        parent = w.session("--tools", "start_agent,list_models", "--permission-mode", "ask")
        replies.model = w.inspect(parent)["session"]["model"]
        w.run("session", "send", "--store", w.store, "--session", parent, input="refusal parent")
        try:
            def started():
                return [item for request in requests_for(w, parent) for item in request["input"]
                        if item.get("type") == "function_call_output" and item.get("call_id") == "start-child"]
            outputs = wait_for(started, "parent receives child ID", ready=bool)
            children = [session for session in references(w) if w.inspect(session)["session"]["parent"] == parent]
            child, = children
            assert child in outputs[-1]["output"], outputs
            child_requests = wait_for(lambda: requests_for(w, child), "child's first model request", ready=bool)
            child_request, = child_requests
            message = next(item for item in reversed(child_request["input"]) if item.get("role") == "user")
            assert message["content"][-1]["text"] == "refusal child", message
            replies.release.set()
            def forwarded():
                return [item for request in requests_for(w, parent) for item in request["input"]
                        if item.get("role") == "user" and "Refresh model availability with list_models" in str(item)]
            received = wait_for(forwarded, "parent receives child refusal guidance", ready=bool)
            assert "Ask before changing the selected connection" in str(received), received
            def refreshed():
                return [item for request in requests_for(w, parent) for item in request["input"]
                        if item.get("type") == "function_call_output" and item.get("call_id") == "refresh-model"]
            result = wait_for(refreshed, "refreshed model lookup result", ready=bool)
            assert "configured_connections" in result[-1]["output"], result
            assert len(requests_for(w, child)) == 1, requests_for(w, child)
        finally:
            replies.release.set()
    print(f"tool profiles ({engine}): child first model refusal follows returned ID to parent with recovery guidance", flush=True)


class HeldRefusalEndpoint(HeldChoiceEndpoint):
    class Handler(ChoiceHandler, RefusalHandler):
        pass

    def __init__(self, *args):
        super().__init__(*args)
        self.RequestHandlerClass = self.Handler


class RouteRefusalReplies(dict):
    def __init__(self, failure):
        self.failure = failure
        super().__init__()
        self.release = threading.Event()
        self.calls = {}

    def __bool__(self):
        return True

    def __getitem__(self, text):
        self.calls[text] = self.calls.get(text, 0) + 1
        if text == "refusal matrix":
            if self.calls[text] == 1:
                args = {"task": "refused route", "attached": True,
                        "spec": {"model": "gpt-6-luna", "connection": "alpha"}}
                return fixture.sse_tool_calls("matrix-seed", [("start_agent", "seed", json.dumps(args))])
            return answer("matrix-parent")
        if text == "refused route":
            return self.failure, self.release
        if "Refresh model availability with list_models" in text:
            if self.calls[text] == 1:
                calls = []
                for name, arguments in (
                    ("explicit", {"spec": {"model": "gpt-6-luna", "connection": "alpha"}}),
                    ("saved", {"spec": {"model": "gpt-6-luna"}}),
                    ("saved-again", {"spec": {"model": "gpt-6-luna"}}),
                    ("preset", {"preset": "refused"}),
                ):
                    calls.append(("start_agent", name, json.dumps({"task": name, "attached": False, **arguments})))
                return fixture.sse_tool_calls("matrix-refused", calls)
            return answer("matrix-refusals-reported")
        if text == "recovery":
            return answer("recovery")
        if text == "retry parent":
            if self.calls[text] == 1:
                args = {"task": "recovered child", "attached": False,
                        "spec": {"model": "gpt-6-luna"}}
                return fixture.sse_tool_calls("matrix-retry", [("start_agent", "retry", json.dumps(args))])
            return answer("matrix-retry-reported")
        if text.startswith(PEER_PREFIX):
            return answer("matrix-child-ending")
        if text in ("explicit", "saved", "saved-again", "preset"):
            return answer("unexpected-child")
        assert text == "recovered child", text
        return answer("recovered-child")


def refused_child_routes():
    error = {"code": "model_not_found", "message": "No such model."}
    refusal_routes(fixture.ResponseSpec(json.dumps({"error": error}).encode(), {}, 404))
    event = {"type": "response.failed", "response": {"status": "failed", "error": error}}
    refusal_routes(f"data: {json.dumps(event)}\n\n".encode())


def refusal_routes(failure):
    replies = RouteRefusalReplies(failure)
    ready = {}
    preset = 'presets.refused={"model":"gpt-6-luna","connection":"alpha"}'

    def start_host(store, endpoint, *, call_ceiling):
        host, fields = start_choice_host(store, endpoint, "--set", preset, call_ceiling=call_ceiling)
        ready.update(fields)
        return host

    with overview_fixture.world("refused-child-routes", replies, call_ceiling=4,
                                endpoint_factory=HeldRefusalEndpoint, host_factory=start_host) as w:
        def model_lists(**options):
            return h2_fixture.closed_host_request(ready["socket"], w.store, "model_list", **options)

        parent = json.loads(w.run("session", "configure", "--store", w.store,
                                  "--connection", "codex", "--model", "gpt-6-sol",
                                  "--tools", "start_agent,list_models", "--permission-mode", "ask"))["answer"]["session"]
        w.run("session", "send", "--store", w.store, "--session", parent, input="refusal matrix")
        try:
            def outputs():
                return {item["call_id"]: item["output"] for request in requests_for(w, parent)
                        for item in request["input"] if item.get("type") == "function_call_output"}
            seeded = wait_for(outputs, "initial child ID", ready=lambda values: "seed" in values)
            children = [session for session in references(w) if w.inspect(session)["session"]["parent"] == parent]
            child, = children
            assert child in seeded["seed"], seeded
            wait_for(lambda: requests_for(w, child), "initial child model request", ready=bool)
            for name, requested in w.endpoint.requested.items():
                assert requested.wait(timeout=5), name
            ticket = model_lists(mode="refresh", connection="alpha")
            replies.release.set()
            cases = ("explicit", "saved", "saved-again", "preset")
            refused = wait_for(outputs, "refused route results", ready=lambda values: all(name in values for name in cases))
            for name in cases:
                assert "refused the model" in refused[name] and "Nothing was started" in refused[name], refused
                assert "successfully use this model on the same connection" in refused[name], refused
            assert references(w) == {parent, child}
            status = model_lists(mode="observe", connection="alpha", instance=ticket["instance"],
                                 generation=ticket["generation"])["status"]
            assert status == "pending", status
            with w.endpoint.lock:
                assert sorted(w.endpoint.list_requests) == ["alpha", "beta"], w.endpoint.list_requests
            assert len(requests_for(w, child)) == 1
            assert len([session for session in references(w) if w.inspect(session)["session"]["parent"] == parent]) == 1
            recovery = json.loads(w.run("session", "configure", "--store", w.store,
                                        "--connection", "alpha", "--model", "gpt-6-luna",
                                        "--tools", "none"))["answer"]["session"]
            w.run("session", "send", "--store", w.store, "--session", recovery, input="recovery")
            finished(w, recovery)
            w.endpoint.release["alpha"].set()
            wait_for(lambda: model_lists(mode="observe", connection="alpha", instance=ticket["instance"],
                                         generation=ticket["generation"])["status"],
                     "saved route refresh completes", ready=lambda status: status == "succeeded")
            w.run("session", "send", "--store", w.store, "--session", parent, input="retry parent")
            retried = wait_for(outputs, "recovered route result", ready=lambda values: "retry" in values)
            recovered, = references(w) - {child, parent, recovery}
            assert recovered in retried["retry"] and "Started " in retried["retry"], retried
            assert w.inspect(recovered)["session"]["connection"] == "alpha"
            with w.endpoint.lock:
                assert sorted(w.endpoint.list_requests) == ["alpha", "beta"], w.endpoint.list_requests
        finally:
            replies.release.set()
            for release in w.endpoint.release.values():
                release.set()
    print("tool profiles (sqlite): refused explicit, saved and preset routes block child launch during refresh and recover after successful use", flush=True)


def main():
    model_choice_refresh()
    model_choice_refresh(prewarm=True)
    inherited_choice_does_not_seed()
    refused_child_routes()
    with profile_worlds() as worlds:
        for engine, world in worlds:
            fresh_callers(world, engine)
            model_discovery(world, engine)
            restrictions(world, engine)
            discovery(world, engine)
            attached_child(world, engine)
            child_model_refusal(world, engine)
