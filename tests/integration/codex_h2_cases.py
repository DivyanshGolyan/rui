import base64
import json
import os
import pathlib
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time

import codex_fixture as codex
import h2_fixture
from host_process import dispose_all, HostDiagnostics, READY_TRANSPORT, retain_failure_state, start_ready_process
import model_fixture as fixture
import os_semantics
from product_defaults import CATALOG, DEFAULTS, EFFORTS


ORDINARY_EXCHANGE_DESCRIPTORS = os_semantics.ORDINARY_EXCHANGE_DESCRIPTORS
DEFAULT_CLIENT_DESCRIPTORS = 100 * ORDINARY_EXCHANGE_DESCRIPTORS + 3
LINE_DESCRIPTORS = DEFAULTS.line_capacity


def assert_managed_descriptor_rejection(rejected, limit):
    assert rejected.returncode != 0 and "descriptor capacity insufficient" in rejected.stderr, rejected.stderr
    assert not rejected.stdout.startswith("ready "), rejected.stdout
    fields = {key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", rejected.stderr)}
    inherited = fields["inherited"]
    assert inherited in os_semantics.INHERITED_DESCRIPTORS, fields
    fixed_host = os_semantics.HOST_FIXED_DESCRIPTORS
    authentication = os_semantics.AUTHENTICATION_DESCRIPTORS
    required = inherited + fixed_host + DEFAULT_CLIENT_DESCRIPTORS + 10 + authentication + 2 + LINE_DESCRIPTORS
    expected = dict(required=required, soft_limit=limit,
                    inherited=inherited, fixed_host=fixed_host, clients=DEFAULT_CLIENT_DESCRIPTORS,
                    execution=10, authentication=authentication, self_wake=2, lines=LINE_DESCRIPTORS)
    assert fields == expected, (fields, expected)
    assert limit < required, "only a limit below one running call may be refused"
    print(f"managed descriptor rejection passed: {expected}", flush=True)
    return required


def run(*, observed=False):
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-codex-h2.")).resolve()
    private = root / "private"
    private.mkdir(mode=0o700)
    path = private / "codex.json"
    codex.credentials(path)
    os.environ["RUI_CODEX_CREDENTIAL_FILE"] = str(path)
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(root / "key.pem"), "-out", str(root / "cert.pem"),
        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    endpoint = h2_fixture.Endpoint(tls, 1, sse=True, eager_sse=True)
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    host = None
    diagnostics = None
    complete = False
    store = root / "store"
    try:
        default_required = 3 + os_semantics.HOST_FIXED_DESCRIPTORS + DEFAULT_CLIENT_DESCRIPTORS + 10 + os_semantics.AUTHENTICATION_DESCRIPTORS + 2 + LINE_DESCRIPTORS
        serve = [fixture.RUI, "host", "serve", "--store", store, "--test-call-ceiling", "1",
                 "--set", f"providers.codex.endpoint=https://localhost:{endpoint.server_address[1]}/responses",
                 "--set", "network.caFile=" + str(root / "cert.pem"), "--test-phase-trace"]
        def limited(limit):
            return ["sh", "-c", 'set -e; ulimit -Sn "$1"; ulimit -Hn "$1"; shift; exec "$@"',
                    "rui-managed-descriptors", str(limit), *serve]

        rejected = subprocess.run(limited(default_required - 1), capture_output=True, text=True, timeout=15)
        required = assert_managed_descriptor_rejection(rejected, default_required - 1)
        assert not store.exists(), "managed capacity rejection created Store files"
        if required != default_required:
            rejected = subprocess.run(limited(required - 1), capture_output=True, text=True, timeout=15)
            assert assert_managed_descriptor_rejection(rejected, required - 1) == required, rejected.stderr
            assert not store.exists(), "managed capacity rejection created Store files"
        limit = required + (2 if observed else 0)
        host, _ = start_ready_process(
            limited(limit), observations="managed" if observed else None,
            required_fields={**READY_TRANSPORT, "intake_capacity": "100",
                             "descriptor_requirement": str(limit), "descriptor_limit": str(limit)},
        )
        diagnostics = HostDiagnostics(host)
        configuration = fixture.command(
            "session", "configure", "--store", store, "--record", root / "config.json", "--key", "config",
            "--workspace", fixture.fixture_workspace(), "--connection", "codex",
            "--model", "gpt-6-sol", "--tools", "none",
        )
        assert configuration["answer"]["status"] == "accepted"
        session = configuration["answer"]["session"]
        observations = []
        for index in range(3):
            if index == 2:
                codex.credentials(path, fedramp=True)
            key = "federal" if index == 2 else f"message-{index}"
            text = "managed-federal" if index == 2 else f"managed-{index}"
            fixture.message(root, store, key, session, text)
            deadline = time.monotonic() + 20
            observation, answer, _ = fixture.wait_for_result_release(
                store, key, session, deadline,
            )
            if observed:
                processing = observation["binding"]
                preparations = fixture.wait_for(
                    lambda: diagnostics.matching("preparation_completed", **processing),
                    "preparation_completed", deadline=deadline,
                )
                assert len(preparations) == 1, preparations
                transfers = fixture.wait_for(
                    lambda: diagnostics.matching("codex_transfer", operation=processing["operation"]),
                    "codex_transfer", deadline=deadline,
                )
                assert len(transfers) == 1, transfers
                observations.append(transfers[0])
            assert observation["result"]["status"] == "completed", observation
            expected = "L" * 8192 + text if index == 1 else f"answer-{text}"
            assert answer == expected.encode(), answer
        assert len(endpoint.streams) == 3 and len(endpoint.connections) == 1
        assert len({stream for _, stream, _, _ in endpoint.streams}) == 3
        expected_agent = codex.expected_user_agent().encode()
        for headers, (_, _, _, body) in zip(endpoint.request_headers, endpoint.streams, strict=True):
            assert headers[b"user-agent"] == expected_agent, headers
            request = json.loads(body)
            assert request["text"] == {"verbosity": "low"}, request
            assert request["parallel_tool_calls"] is True, request
        for index, headers in enumerate(endpoint.request_headers):
            regular = [name for name in headers if not name.startswith(b":")]
            assert regular == [b"content-length", b"accept-encoding", b"content-type",
                               b"accept", b"session-id", b"originator",
                               b"authorization", b"chatgpt-account-id", b"user-agent",
                               *([b"x-openai-fedramp"] if index == 2 else [])], regular
            assert headers[b"accept"] == b"text/event-stream", headers
        session_ids = {headers[b"session-id"] for headers in endpoint.request_headers}
        assert len(session_ids) == 1 and re.fullmatch(rb"[0-9a-f]{32}", next(iter(session_ids)))
        for headers in endpoint.request_headers[:2]:
            assert headers[b":path"] == b"/responses"
            assert headers[b"authorization"] == ("Bearer " + codex.ACCESS).encode()
            assert headers[b"chatgpt-account-id"] == codex.ACCOUNT.encode()
            assert headers[b"originator"] == b"rui"
            assert b"x-openai-fedramp" not in headers
        assert endpoint.request_headers[2][b"x-openai-fedramp"] == b"true"
        assert endpoint.request_headers[2][b"authorization"] == ("Bearer " + codex.ACCESS).encode()
        assert endpoint.request_headers[2][b"originator"] == b"rui"
        if observed:
            assert len(observations) == 3, observations
            assert [row["new_connections"] for row in observations] == ["1", "0", "0"], observations
            assert [row["replays"] for row in observations] == ["0", "0", "0"], observations
        print(f"codex synthetic TLS/H2 production transfers passed: descriptor_limit={limit}, native_receipts={observed}, ALPN h2, one connection, three streams, conditional FedRAMP header")
        complete = True
    finally:
        incoming_error = sys.exc_info()[1]
        errors = []
        for dispose in (lambda: fixture.stop_host(host) if host is not None else None,
                        endpoint.shutdown, endpoint.server_close, lambda: thread.join(timeout=5)):
            try:
                dispose()
            except BaseException as error:
                errors.append(error)
        try:
            if complete and observed and diagnostics is not None:
                assert len(diagnostics.matching("codex_transfer")) == 3, diagnostics.records
                assert len(diagnostics.matching("preparation_completed")) == 3, diagnostics.records
                assert len(diagnostics.records) == 6, diagnostics.records
        except BaseException as error:
            diagnostics.snapshot_failure(lambda: {"case": "codex_h2_final_population"})
            diagnostics.observations.preserve_failure(getattr(host, "rui_failure_snapshot", None))
            errors.append(error)
        if thread.is_alive():
            errors.append(AssertionError("Codex H2 endpoint thread did not retire"))
        if complete and incoming_error is None and not errors:
            shutil.rmtree(root)
        else:
            retain_failure_state("Codex H2 fixture failure state", root)
        if errors:
            if incoming_error is None:
                raise errors[0]
            incoming_error.add_note("Codex H2 cleanup failed: " + ", ".join(type(error).__name__ for error in errors))


def known_model(model, context_window=None, efforts=()):
    return {"id": model, "known": True, "refused": [], "context_window": context_window, "efforts": list(efforts)}


def unknown_model(model):
    return {"id": model, "known": False, "refused": [], "context_window": None, "efforts": list(EFFORTS)}


def shipped_openai_model(model):
    row = CATALOG[model]
    efforts = (*row.efforts, "persistent") if model == "gpt-6.3-astra" else row.efforts
    return known_model(model, row.context_window, efforts)


def openai_base_url_run(*, catalog_available=False):
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-openai-base.")).resolve()
    private = root / "private"
    private.mkdir(mode=0o700)
    key_file = private / "openai.key"
    key_file.write_text(codex.OPENAI_KEY + "\n")
    key_file.chmod(0o600)
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(root / "key.pem"), "-out", str(root / "cert.pem"),
        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    endpoint = h2_fixture.Endpoint(tls, 1, sse=True, eager_sse=True)
    endpoint.models_release = threading.Event()
    endpoint.max_streams = 1
    if catalog_available:
        endpoint.catalog = b'{"openai":{"models":{"catalog-only":{"limit":{"context":123}},"gpt-6-sol":{}}}}'
    endpoint.models = json.dumps({"object": "list", "data": [
        {"id": "gpt-6-sol", "object": "model", "created": 1, "owned_by": "openai"},
        {"id": "custom-model", "object": "model", "created": 2, "owned_by": "you"},
    ]}).encode()
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    store = root / "store"
    host = None
    complete = False
    try:
        catalog_url = f"https://localhost:{endpoint.server_address[1]}/api.json" if catalog_available else "https://127.0.0.1:1/api.json"
        host, ready = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--set", 'providers={"openai":{}}', "--test-call-ceiling", "1",
            "--set", f"providers.openai.endpoint=https://localhost:{endpoint.server_address[1]}/custom/v1/responses", "--set", f"models.catalogUrl={catalog_url}"], env={
            **os.environ, "RUI_OPENAI_KEY_FILE": str(key_file), **os_semantics.system_trust(root / "cert.pem"),
                    })
        def model_list():
            return h2_fixture.closed_host_request(ready["socket"], store, "model_list")["connections"]
        assert model_list()[0]["source"] == "pending", model_list()
        def models_received():
            with endpoint.lock:
                return any(headers[b":method"] == b"GET" and headers[b":path"] == b"/custom/v1/models"
                           for headers in endpoint.request_headers)
        fixture.wait_for(models_received, "the initial OpenAI models GET", timeout=20)
        def model_refresh(**fields):
            return h2_fixture.closed_host_request(ready["socket"], store, "model_list", **fields)
        first = model_refresh(mode="refresh", connection="openai")
        second = model_refresh(mode="refresh", connection="openai")
        assert first["status"] == second["status"] == "accepted", (first, second)
        assert (first["instance"], first["generation"]) == (second["instance"], second["generation"]), (first, second)
        observe = dict(mode="observe", connection="openai", instance=first["instance"], generation=first["generation"])
        for _ in range(3):
            assert model_refresh(**observe)["status"] == "pending"
        assert model_refresh(**{**observe, "instance": "00" * 16})["status"] == "stale_instance"
        with endpoint.lock:
            held_gets = [headers for headers in endpoint.request_headers if headers[b":method"] == b"GET" and headers[b":path"] == b"/custom/v1/models"]
        assert len(held_gets) == 1, held_gets
        configuration = fixture.command(
            "session", "configure", "--store", store, "--record", root / "config.json", "--key", "config",
            "--workspace", fixture.fixture_workspace(), "--connection", "openai", "--model", "gpt-6-sol", "--tools", "none",
        )
        assert configuration["answer"]["status"] == "accepted", configuration
        session = configuration["answer"]["session"]
        fixture.message(root, store, "custom-base", session, "custom-base")
        observation, answer, _ = fixture.wait_for_result_release(store, "custom-base", session, time.monotonic() + 20)
        assert observation["result"]["status"] == "completed", observation
        assert answer == b"answer-custom-base", answer
        assert model_list()[0]["source"] == "pending", model_list()
        assert len(endpoint.connections) == (3 if catalog_available else 2), endpoint.connections
        endpoint.models_release.set()
        completed = fixture.wait_for(
            lambda: (value if (value := model_refresh(**observe))["status"] == "succeeded" else None),
            "the requested model generation", timeout=20)
        expected = [{"connection": "openai", "source": "live", "catalog_provider": None,
                     "models": [unknown_model("gpt-6-sol"), unknown_model("custom-model")]}]
        assert completed["connections"] == expected, completed
        with endpoint.lock:
            completed_gets = [headers for headers in endpoint.request_headers if headers[b":method"] == b"GET" and headers[b":path"] == b"/custom/v1/models"]
        assert len(completed_gets) == 1, completed_gets
        assert model_list() == expected
        def provider_headers():
            return [headers for headers in endpoint.request_headers if headers[b":path"] != b"/api.json"]
        fixture.wait_for(
            lambda: len(provider_headers()) >= 3,
            "a model-list request refreshes the provider list again", timeout=20)
        paths = [(headers[b":method"], headers[b":path"]) for headers in provider_headers()]
        assert paths[:2] == [(b"GET", b"/custom/v1/models"), (b"POST", b"/custom/v1/responses")], paths
        assert all(path == (b"GET", b"/custom/v1/models") for path in paths[2:]), paths
        for headers in provider_headers():
            assert headers[b":authority"].startswith(b"localhost:"), headers
            assert headers[b"authorization"] == ("Bearer " + codex.OPENAI_KEY).encode(), headers
            assert b"chatgpt-account-id" not in headers, headers
        assert b"content-length" not in provider_headers()[0], provider_headers()[0]
        if catalog_available:
            fixture.wait_for(lambda: model_refresh()["catalog_status"] == "validated", "saved catalog", timeout=20)
            def catalog_requests():
                with endpoint.lock:
                    return [h for h in endpoint.request_headers if h[b":path"] == b"/api.json"]
            cursor = len(catalog_requests())
            for _ in range(3):
                assert model_list() == expected
            assert len(catalog_requests()) == cursor
            ticket = model_refresh(mode="refresh", connection="openai")
            assert ticket["status"] == "accepted" and ticket["catalog_status"] == "pending", ticket
            def revalidated():
                result = model_refresh(mode="observe", connection="openai", instance=ticket["instance"], generation=ticket["generation"])
                return result["catalog_status"] == "validated"
            fixture.wait_for(revalidated, "the saved catalog ETag on the next GET", timeout=20)
            conditional, = catalog_requests()[cursor:]
            assert conditional[b"if-none-match"] == b'"catalog-v1"', conditional
            for headers in endpoint.request_headers:
                if headers[b":path"] == b"/api.json":
                    assert b"authorization" not in headers and b"chatgpt-account-id" not in headers, headers
                    assert headers[b"accept-encoding"] == b"identity", headers
        print("openai base URL passed: a message completes beside held discovery GETs; repeated model-list requests refresh again; "
              + ("models.dev saves its ETag and revalidates without credentials" if catalog_available else "unreachable models.dev does not block Host readiness or the model list"))
        fixture.stop_host(host)
        host = None
        endpoint.models = b'{"error":"model list unavailable"}'
        host, ready = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--set", 'providers={"openai":{}}', "--test-call-ceiling", "1", "--set", f"providers.openai.endpoint=https://localhost:{endpoint.server_address[1]}/custom/v1/responses", "--set", f"models.catalogUrl={catalog_url}"], env={
            **os.environ, "RUI_OPENAI_KEY_FILE": str(key_file), **os_semantics.system_trust(root / "cert.pem"),
                    })
        fallback = fixture.wait_for(
            lambda: (value if (value := model_list())[0]["source"] != "pending" else None),
            "the unmapped gateway fallback", timeout=20)
        assert fallback == [{"connection": "openai", "source": "catalog_fallback", "catalog_provider": None,
                             "models": []}], fallback
        print("openai endpoint override passed: a gateway does not borrow the built-in catalog after failed discovery")
        complete = True
    finally:
        def retire():
            thread.join(timeout=5)
            assert not thread.is_alive(), "OpenAI base URL endpoint thread did not retire"
        cleaned = False
        try:
            dispose_all(lambda: fixture.stop_host(host) if host is not None else None,
                        endpoint.shutdown, endpoint.server_close, retire)
            cleaned = True
        finally:
            if complete and cleaned:
                shutil.rmtree(root)
            else:
                retain_failure_state("OpenAI base URL failure state", root)


def named_sign_in_connections_run():
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-named-sign-in.")).resolve()
    private = root / "private"
    private.mkdir(mode=0o700)
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(root / "key.pem"), "-out", str(root / "cert.pem"),
        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    endpoint = h2_fixture.Endpoint(tls, 1, sse=True, eager_sse=True, named_answers=True)
    endpoint.max_streams = 1
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    port = endpoint.server_address[1]
    records = {"work": private / "work.json", "personal": private / "personal.json"}
    for record in records.values():
        codex.credentials(record)

    def connection(name):
        base = f"https://localhost:{port}/{name}/v1"
        return {"name": name, "label": name.title(), "base_url": base,
                "credential": {"kind": "openai-device", "client_id": "app_named_sign_in", "audience": base},
                "headers": [], "refusals": [], "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": True}],
                "assign": [], "models": {"list": "catalog"}}
    settings_file = private / "host.json"
    settings_file.write_text(json.dumps({"connections": [connection("work"), connection("personal")]}))
    settings_file.chmod(0o600)
    store = root / "store"
    host = None
    complete = False

    def start():
        return start_ready_process([
            fixture.RUI, "host", "serve", "--store", store, "--settings", str(settings_file),
            "--test-call-ceiling", "1", "--set", "network.caFile=" + str(root / "cert.pem"),
            "--set", "models.catalogUrl=https://127.0.0.1:1/api.json"], env={
            **os.environ, "RUI_WORK_CREDENTIAL_FILE": str(records["work"]),
            "RUI_PERSONAL_CREDENTIAL_FILE": str(records["personal"]),
        })[0]
    try:
        host = start()

        def configure(name, connection_name):
            configuration = fixture.command(
                "session", "configure", "--store", store, "--record", root / f"{name}-config.json", "--key", f"{name}-config",
                "--workspace", fixture.fixture_workspace(), "--connection", connection_name, "--model", "gpt-6-sol", "--tools", "none",
            )
            assert configuration["answer"]["status"] == "accepted", configuration
            return configuration["answer"]["session"]

        def answer_for(name, session):
            fixture.message(root, store, name, session, name)
            observation, answer, _ = fixture.wait_for_result_release(store, name, session, time.monotonic() + 20)
            return observation, answer

        def paths_posted():
            return [headers[b":path"] for headers in endpoint.request_headers if headers[b":method"] == b"POST"]
        work_session = configure("work", "work")
        personal_session = configure("personal", "personal")
        for name, session in (("work", work_session), ("personal", personal_session)):
            observation, answer = answer_for(f"first-{name}", session)
            assert observation["result"]["status"] == "completed" and answer == f"answer-first-{name}".encode(), (observation, answer)
        assert sorted(paths_posted()) == [b"/personal/v1/responses", b"/work/v1/responses"], paths_posted()

        records["personal"].unlink()
        fixture.stop_host(host)
        host = start()
        observation, answer = answer_for("after-work", work_session)
        assert observation["result"]["status"] == "completed" and answer == b"answer-after-work", (observation, answer)
        assert paths_posted().count(b"/work/v1/responses") == 2 and paths_posted().count(b"/personal/v1/responses") == 1, paths_posted()
        print("named sign-in connections passed: work and personal each answer on their own record, and signing personal out leaves work serving across a restart")
        complete = True
    finally:
        def retire():
            thread.join(timeout=5)
            assert not thread.is_alive(), "named sign-in connection endpoint thread did not retire"
        cleaned = False
        try:
            dispose_all(lambda: fixture.stop_host(host) if host is not None else None,
                        endpoint.shutdown, endpoint.server_close, retire)
            cleaned = True
        finally:
            if complete and cleaned:
                shutil.rmtree(root)
            else:
                retain_failure_state("named sign-in connection failure state", root)


def gateway_tls(root):
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(root / "key.pem"), "-out", str(root / "cert.pem"),
        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    return tls


def multi_format_gateway_run():
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-gateway.")).resolve()
    store = root / "store"
    key = "sk-synthetic-gateway-key"

    def reply(request, stream):
        model = request["model"]
        if model == "claude-alt" and "input" in request:
            return "404", b'{"error":{"message":"Unknown path"}}'
        if model == "plain":
            return fixture.sse_answer(f"response-{stream}", f"reason-{stream}", f"message-{stream}",
                                      "Responses answer", served_model=model)[0]
        return fixture.encode_sse([
            {"type": "message_start", "message": {"id": f"msg_{stream}", "model": model,
                                                  "usage": {"input_tokens": 2, "output_tokens": 1}}},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Messages answer"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}},
            {"type": "message_stop"},
        ], done=False)

    endpoint = h2_fixture.Endpoint(gateway_tls(root), 1, script=reply)
    endpoint.models = b'{"data":[{"id":"plain"},{"id":"claude-alt"}]}'
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    gateway = {"name": "gateway", "label": "Gateway", "base_url": f"https://localhost:{endpoint.server_address[1]}/v1",
               "credential": {"kind": "key", "source": {"kind": "env", "name": "GATEWAY_KEY"}, "placement": "bearer"},
               "headers": [], "refusals": [], "models": {"list": "openai"},
               "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": False},
                           {"family": "messages", "dialect": "anthropic-messages/1", "web_search": False}],
               "assign": [{"models": ["claude-*"], "family": "messages"}]}

    def discover():
        from human_cli_fixture import composer_ready, draining, settled_frame, terminal_capture
        from terminal_screen import ESCAPE
        from terminal_process import terminal_process

        env = {**os.environ, "HOME": str(root), "GATEWAY_KEY": key, "VISUAL": "touch editor-visited && true"}
        single = dict(gateway, formats=gateway["formats"][:1], assign=[])
        for field, value in (("connections", json.dumps([single])), ("network.caFile", root / "cert.pem"),
                             ("models.catalogUrl", "http://127.0.0.1:1/api.json")):
            subprocess.run([fixture.RUI, "host", "set", "--store", store, field, value],
                           env=env, check=True, timeout=15, stdout=subprocess.DEVNULL)
        subprocess.run([fixture.RUI, "host", "start", "--store", store], check=True, timeout=30, env=env)
        try:
            session = configure("settings", "plain")
            with terminal_process([fixture.RUI, "session", "resume", "--store", store, "--", session],
                                  env=env, cwd=root, columns=46, rows=30) as (_, master):
                capture = terminal_capture(master)

                def show(marker, keys):
                    screen = settled_frame(master, keys, timeout=30)
                    assert marker in screen, (marker, screen)
                    return screen

                def click(label):
                    for y, row in enumerate(capture.settled_frame.splitlines()):
                        if label in row:
                            x = row.index(label)
                            return capture.mouse("press", x, y) + capture.mouse("release", x, y)
                    raise AssertionError((label, capture.settled_frame))

                fixture.wait_for(draining(master, lambda: capture.alternate), "Rui entered the alternate screen")
                initial = settled_frame(master)
                assert composer_ready(initial, capture.screen.cursor.x, capture.screen.cursor.y), initial
                show("Settings", b"\x1b[D")
                show("Notifications", b"\x1b[F\r")
                show("Gateway", b"\x1b[B" * 7 + b"\r")
                show("Test connection", click("Gateway"))
                show("Settings file", click("Edit settings file"))
                show("Copied", click("Copy command"))
                sequence = capture.clipboard[-1]
                command = base64.b64decode(sequence.split(";", 2)[2][:-2]).decode()
                assert command == f"rui host settings --edit --store {store}", command
                returned = show("Open file", click("Open file"))
                assert "Copied" not in returned and "Settings file" in returned, returned
                assert (root / "editor-visited").exists()
                show("Test connection", ESCAPE)
                found = show("claude-*", click("Test connection"))
                assert "By model" in found and "Other models" in found and found.count("Accepted") == 2, found
                paths = [h[b":path"] for h in endpoint.request_headers if h[b":method"] == b"POST"]
                assert paths == [b"/v1/responses", b"/v1/responses", b"/v1/messages"], paths
                show("Remove rule", click("Anthropic Messages"))
                show("Use *", b"\x1b[A\r\x15*")
                failed = show("Find formats", click("Test connection"))
                assert "HTTP 404" in failed and "Anthropic Messages" not in failed, failed
                assert [h[b":path"] for h in endpoint.request_headers if h[b":method"] == b"POST"] == paths + [b"/v1/responses"] * 2
                found = show("Anthropic Messages", click("Find formats"))
                assert "claude-alt" in found and found.count("Accepted") == 2, found
                show("Changes saved.", click("Save changes"))
                saved = fixture.command("host", "settings", "--store", store)["connections"]
                gateway["assign"] = [{"models": ["claude-alt"], "family": "messages"},
                                     {"models": ["*"], "family": "responses"}]
                assert saved == [gateway], saved
        finally:
            subprocess.run([fixture.RUI, "host", "pause", "--store", store], check=True, timeout=30, env=env)

    def start(*, saved=False):
        if not saved:
            subprocess.run([fixture.RUI, "host", "set", "--store", store, "connections", json.dumps([gateway])],
                           check=True, timeout=15, stdout=subprocess.DEVNULL)
            subprocess.run([fixture.RUI, "host", "set", "--store", store, "network.caFile", root / "cert.pem"],
                           check=True, timeout=15, stdout=subprocess.DEVNULL)
        saved = fixture.command("host", "settings", "--store", store)["connections"]
        assert saved == [gateway], saved
        host, _ = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--test-call-ceiling", "1",
                                       "--set", "providers={}"],
                                      env={**os.environ, "GATEWAY_KEY": key})
        return host

    def configure(name, model, session=None):
        target = ["--session", session] if session else ["--workspace", fixture.fixture_workspace(), "--connection", "gateway", "--tools", "none"]
        result = fixture.command("session", "configure", "--store", store, "--record", root / f"{name}.json",
                                 "--key", name, "--model", model, *target)
        assert result["answer"]["status"] == "accepted", result
        return result["answer"]["session"]

    def send(name, session, model):
        before = len(endpoint.streams)
        fixture.message(root, store, name, session, name)
        observed, answer, _ = fixture.wait_for_result_release(store, name, session, time.monotonic() + 20)
        posts = [headers for headers in endpoint.request_headers if headers[b":method"] == b"POST"]
        if model is None:
            assert observed["state"] == "failed" and observed["result"]["code"] == "incompatible_saved_connection", observed
            diagnostics = ["diagnostics", "list", "--store", store, "--session", session]
            report = subprocess.run([fixture.RUI, *diagnostics], check=True, timeout=15, capture_output=True, text=True)
            assert "saved request format" in report.stdout and "No model request was sent" in report.stdout, report
            assert len(posts) == before, posts
            return
        assert observed["state"] == "completed", observed
        assert len(posts) == len(endpoint.streams) == before + 1, posts
        assert posts[-1][b"authorization"] == ("Bearer " + key).encode(), posts[-1]
        body = json.loads(endpoint.streams[-1][3])
        assert body["model"] == model, body
        if model == "plain":
            assert posts[-1][b":path"] == b"/v1/responses" and "input" in body, posts[-1]
            assert answer == b"Responses answer", answer
        else:
            assert posts[-1][b":path"] == b"/v1/messages" and "messages" in body, posts[-1]
            assert answer == b"Messages answer", answer

    host = None
    complete = False
    try:
        discover()
        host = start(saved=True)
        plain = configure("first", "plain")
        alternate = configure("second", "claude-alt")
        send("default", plain, "plain")
        send("assigned", alternate, "claude-alt")
        assert configure("switch", "claude-alt", plain) == plain
        send("switched", plain, "claude-alt")
        assert b"Responses answer" in endpoint.streams[-1][3]
        assert configure("back", "plain", plain) == plain
        fixture.stop_host(host)
        host = None
        gateway["assign"] = []
        host = start()
        send("retained", alternate, "claude-alt")
        send("resumed", plain, "plain")
        fixture.stop_host(host)
        host = None
        gateway["formats"].pop()
        host = start()
        send("removed", alternate, None)
        send("unaffected", plain, "plain")
        print("gateway served both model formats, switched a chat and honored saved formats across restarts")
        complete = True
    finally:
        dispose_all(lambda: fixture.stop_host(host) if host is not None else None,
                    endpoint.shutdown, endpoint.server_close, lambda: thread.join(timeout=5))
        assert not thread.is_alive(), "gateway thread did not retire"
        if complete:
            shutil.rmtree(root)
        else:
            retain_failure_state("gateway failure state", root)


def named_key_connections_run():
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-named-key.")).resolve()
    private = root / "private"
    private.mkdir(mode=0o700)
    alpha_key = private / "alpha.key"
    alpha_key.write_text(codex.OPENAI_KEY + "\n")
    alpha_key.chmod(0o600)
    beta_value = "sk-synthetic-beta-fixture-key"
    tls = gateway_tls(root)
    endpoint = h2_fixture.Endpoint(tls, 1, sse=True, eager_sse=True, named_answers=True)
    endpoint.max_streams = 1
    endpoint.models = b'{"data":[{"id":"custom-model"},{"id":"listed-only-model"}]}'
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    port = endpoint.server_address[1]

    def connection(name, label, path, source):
        return {"name": name, "label": label, "base_url": f"https://localhost:{port}/{path}/v1",
                "credential": {"kind": "key", "source": source, "placement": "bearer"},
                "headers": [], "refusals": [], "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": True}],
                "assign": [], "models": {"list": "openai", "allow": ["custom-*" if name == "alpha" else "listed-*"]}}
    settings_file = private / "host.json"
    settings_file.write_text(json.dumps({"connections": [
        connection("alpha", "Alpha", "alpha", {"kind": "file", "path": str(alpha_key)}),
        connection("beta", "Beta", "beta", {"kind": "env", "name": "RUI_NAMED_BETA_KEY"}),
    ]}))
    settings_file.chmod(0o600)
    store = root / "store"
    host = None
    complete = False
    try:
        host, ready = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--settings", str(settings_file), "--test-call-ceiling", "1", "--set", "models.catalogUrl=https://127.0.0.1:1/api.json"], env={
            **os.environ, "RUI_NAMED_BETA_KEY": beta_value, **os_semantics.system_trust(root / "cert.pem"),
                    })

        def configure(name, connection_name, model):
            configuration = fixture.command(
                "session", "configure", "--store", store, "--record", root / f"{name}-config.json", "--key", f"{name}-config",
                "--workspace", fixture.fixture_workspace(), "--connection", connection_name, "--model", model, "--tools", "none",
            )
            assert configuration["answer"]["status"] == "accepted", configuration
            return configuration["answer"]["session"]

        def answer_for(name, session):
            fixture.message(root, store, name, session, name)
            observation, answer, _ = fixture.wait_for_result_release(store, name, session, time.monotonic() + 20)
            assert observation["result"]["status"] == "completed", observation
            assert answer == f"answer-{name}".encode(), answer

        invalid = h2_fixture.closed_host_request(
            ready["socket"], store, "configure", key="beta-invalid-before-policy", session="",
            configuration={"workspace": str(root / "missing-workspace"), "connection": "beta", "model": "custom-model", "tools": [], "permissionMode": "bypass"},
        )
        assert invalid["answer"]["status"] == "rejected" and invalid["answer"]["code"] == "invalid_workspace", invalid
        refused = h2_fixture.closed_host_request(
            ready["socket"], store, "configure", key="beta-disallowed", session="",
            configuration={"workspace": str(fixture.ROOT), "connection": "beta", "model": "custom-model", "tools": [], "permissionMode": "bypass"},
        )
        assert refused["answer"]["status"] == "rejected" and refused["answer"]["code"] == "model_not_allowed", refused
        replay = h2_fixture.closed_host_request(
            ready["socket"], store, "configure", key="beta-disallowed", session="",
            configuration={"workspace": str(fixture.ROOT), "connection": "beta", "model": "custom-model", "tools": [], "permissionMode": "bypass"},
        )
        assert replay["answer"]["replayed"] and replay["answer"]["code"] == "model_not_allowed", replay
        creating = h2_fixture.closed_host_request(
            ready["socket"], store, "message", key="beta-message-disallowed", session="",
            configuration={"workspace": str(fixture.ROOT), "connection": "beta", "model": "custom-model", "tools": [], "permissionMode": "bypass"},
            text={"state": "value", "value": "hello"},
        )
        assert creating["answer"]["status"] == "rejected" and creating["answer"]["code"] == "model_not_allowed", creating
        alpha_session = configure("alpha", "alpha", "custom-model")
        answer_for("named-alpha", alpha_session)
        beta_session = configure("beta", "beta", "listed-only-model")
        answer_for("named-beta", beta_session)

        def provider_requests():
            return [headers for headers in endpoint.request_headers if headers[b":path"].startswith((b"/alpha/", b"/beta/"))]
        fixture.wait_for(lambda: sum(1 for headers in provider_requests() if headers[b":method"] == b"POST") >= 2,
                         "the alpha and beta message requests", timeout=20)
        posts = {headers[b":path"]: headers for headers in provider_requests() if headers[b":method"] == b"POST"}
        assert set(posts) == {b"/alpha/v1/responses", b"/beta/v1/responses"}, sorted(posts)
        assert posts[b"/alpha/v1/responses"][b"authorization"] == ("Bearer " + codex.OPENAI_KEY).encode(), posts[b"/alpha/v1/responses"]
        assert posts[b"/beta/v1/responses"][b"authorization"] == ("Bearer " + beta_value).encode(), posts[b"/beta/v1/responses"]
        for headers in posts.values():
            assert headers[b":authority"].startswith(b"localhost:"), headers
            assert b"chatgpt-account-id" not in headers, headers
        def lists_published():
            lists = {entry["connection"]: entry for entry in h2_fixture.closed_host_request(ready["socket"], store, "model_list")["connections"]}
            return lists if lists["alpha"]["source"] == "live" and lists["beta"]["source"] == "live" else None
        lists = fixture.wait_for(lists_published, "the alpha and beta model lists", timeout=20)
        expected = {
            "alpha": {"connection": "alpha", "source": "live", "catalog_provider": None,
                      "models": [unknown_model("custom-model")]},
            "beta": {"connection": "beta", "source": "live", "catalog_provider": None,
                     "models": [unknown_model("listed-only-model")]},
        }
        for name, entry in expected.items():
            assert lists[name] == entry, lists
        ticket = h2_fixture.closed_host_request(ready["socket"], store, "model_list", mode="refresh", connection="alpha")
        def observed():
            result = h2_fixture.closed_host_request(ready["socket"], store, "model_list", mode="observe", connection="alpha", instance=ticket["instance"], generation=ticket["generation"])
            return result if result["status"] == "succeeded" else None
        completion = fixture.wait_for(observed, "filtered alpha refresh", timeout=20)
        refreshed = {entry["connection"]: entry for entry in completion["connections"]}
        for name, entry in expected.items():
            assert refreshed[name] == entry, completion
        gets = {headers[b":path"]: headers for headers in provider_requests() if headers[b":method"] == b"GET"}
        assert set(gets) == {b"/alpha/v1/models", b"/beta/v1/models"}, sorted(gets)
        assert gets[b"/alpha/v1/models"][b"authorization"] == ("Bearer " + codex.OPENAI_KEY).encode(), gets[b"/alpha/v1/models"]
        assert gets[b"/beta/v1/models"][b"authorization"] == ("Bearer " + beta_value).encode(), gets[b"/beta/v1/models"]
        message_fields = {"key": "alpha-policy-replay", "session": alpha_session,
                          "text": {"state": "value", "value": "policy replay"}}
        creation_fields = {"key": "alpha-creation-replay", "session": "",
                           "configuration": {"workspace": str(fixture.ROOT), "connection": "alpha", "model": "custom-model", "tools": [], "permissionMode": "bypass"},
                           "text": {"state": "value", "value": "create for replay"}}
        created = h2_fixture.closed_host_request(ready["socket"], store, "message", **creation_fields)
        assert created["answer"]["status"] == "accepted" and not created["answer"]["replayed"], created
        accepted = h2_fixture.closed_host_request(ready["socket"], store, "message", **message_fields)
        assert accepted["answer"]["status"] == "accepted", accepted
        fixture.stop_host(host)
        host = None
        alpha_changed = connection("alpha", "Alpha", "alpha", {"kind": "file", "path": str(alpha_key)})
        beta_changed = connection("beta", "Beta", "beta", {"kind": "env", "name": "RUI_NAMED_BETA_KEY"})
        alpha_changed["models"]["allow"] = ["listed-*"]
        beta_changed["models"]["allow"] = ["custom-*"]
        settings_file.write_text(json.dumps({"connections": [alpha_changed, beta_changed]}))
        host, ready = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--settings", str(settings_file), "--test-call-ceiling", "1", "--set", "models.catalogUrl=https://127.0.0.1:1/api.json"], env={
            **os.environ, "RUI_NAMED_BETA_KEY": beta_value, **os_semantics.system_trust(root / "cert.pem"),
        })
        replayed_creation = h2_fixture.closed_host_request(ready["socket"], store, "message", **creation_fields)
        assert replayed_creation["answer"]["status"] == "accepted" and replayed_creation["answer"]["replayed"], replayed_creation
        assert replayed_creation["answer"]["session"] == created["answer"]["session"], replayed_creation
        replayed_message = h2_fixture.closed_host_request(ready["socket"], store, "message", **message_fields)
        assert replayed_message["answer"]["status"] == "accepted" and replayed_message["answer"]["replayed"], replayed_message
        fresh_message = h2_fixture.closed_host_request(ready["socket"], store, "message", **{**message_fields, "key": "alpha-policy-refused"})
        assert fresh_message["answer"]["code"] == "model_not_allowed", fresh_message
        replayed_refusal = h2_fixture.closed_host_request(
            ready["socket"], store, "configure", key="beta-disallowed", session="",
            configuration={"workspace": str(fixture.ROOT), "connection": "beta", "model": "custom-model", "tools": [], "permissionMode": "bypass"},
        )
        assert replayed_refusal["answer"]["replayed"] and replayed_refusal["answer"]["code"] == "model_not_allowed", replayed_refusal
        fixture.stop_host(host)
        host = None
        settings_file.write_text(json.dumps({"connections": [alpha_changed], "presets": {"restricted": {"model": "custom-model"}}}))
        host, ready = start_ready_process([fixture.RUI, "host", "serve", "--store", store, "--settings", str(settings_file), "--set", "providers={}", "--test-call-ceiling", "1", "--set", "models.catalogUrl=https://127.0.0.1:1/api.json"], env={
            **os.environ, **os_semantics.system_trust(root / "cert.pem"),
        })
        missing = h2_fixture.closed_host_request(
            ready["socket"], store, "configure", key="default-model-missing", session="",
            configuration={"workspace": str(fixture.ROOT)},
        )
        assert missing["answer"]["status"] == "rejected" and missing["answer"]["code"] == "missing_settings", missing
        assert missing["answer"]["missing"] == ["model"], missing
        preset = h2_fixture.closed_host_request(
            ready["socket"], store, "configure", key="default-preset-disallowed", session="", preset="restricted",
            configuration={"workspace": str(fixture.ROOT)},
        )
        assert preset["answer"]["status"] == "rejected" and preset["answer"]["code"] == "model_not_allowed", preset
        print("named key connections passed: alpha and beta each answer a session and list their models on their own endpoint with their own key")
        complete = True
    finally:
        def retire():
            thread.join(timeout=5)
            assert not thread.is_alive(), "named key connection endpoint thread did not retire"
        cleaned = False
        try:
            dispose_all(lambda: fixture.stop_host(host) if host is not None else None,
                        endpoint.shutdown, endpoint.server_close, retire)
            cleaned = True
        finally:
            if complete and cleaned:
                shutil.rmtree(root)
            else:
                retain_failure_state("named key connections failure state", root)


def saved_catalog_run():
    root = pathlib.Path(tempfile.mkdtemp(prefix="rui-saved-catalog.")).resolve()
    key_file = root / "openai.key"
    key_file.write_text(codex.OPENAI_KEY + "\n")
    key_file.chmod(0o600)
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(root / "key.pem"), "-out", str(root / "cert.pem"),
        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
    ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "cert.pem", root / "key.pem")
    tls.set_alpn_protocols(["h2"])
    endpoint = h2_fixture.Endpoint(tls, 1, sse=True, eager_sse=True)
    endpoint.catalog_release = threading.Event()
    endpoint.models = b'{"error":"unavailable"}'
    shipped = DEFAULTS.recommended_model
    changed_effort = next(effort for effort in EFFORTS if effort not in CATALOG[shipped].efforts)
    refused_effort = CATALOG[shipped].efforts[0]
    saved = "saved-only-d237"
    other = "non-openai-d237"
    window = 77777
    gateway_window = 88888
    offline = "offline-only-d237"
    live = "provider-only-d237"

    def body(models, extra=None):
        value = {"openai": {"models": models}}
        if extra is not None:
            value["another-provider"] = {"models": extra}
        return json.dumps(value, separators=(",", ":")).encode()

    endpoint.catalog = body({
        offline: {},
        saved: {"limit": {"context": 12345}},
        shipped: {"limit": {"context": window},
                  "reasoning_options": [{"type": "effort", "values": [changed_effort]}]},
    }, {
        other: {},
        shipped: {"limit": {"context": gateway_window},
                  "reasoning_options": [{"type": "effort", "values": [refused_effort]}]},
    })
    thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
    thread.start()
    store = root / "store"
    host = None
    complete = False
    env = {**os.environ, "RUI_OPENAI_KEY_FILE": str(key_file),
           **os_semantics.system_trust(root / "cert.pem"),
           }
    base = f"https://localhost:{endpoint.server_address[1]}"
    gateway = {
        "name": "gateway", "label": "Gateway", "base_url": base + "/gateway/v1",
        "credential": {"kind": "none"}, "headers": [], "refusals": [],
        "formats": [{"family": "responses", "dialect": "openai-responses/2", "web_search": False}],
        "assign": [], "models": {"list": "openai", "catalog_provider": "another-provider"},
    }
    common = [fixture.RUI, "host", "serve", "--store", store, "--test-call-ceiling", "1",
              "--set", f"models.catalogUrl={base}/api.json"]
    mapped = {
        **gateway, "name": "openai", "label": "Mapped", "base_url": base + "/v1",
        "credential": {"kind": "key", "source": {"kind": "file", "path": str(key_file)}, "placement": "bearer"},
        "models": {"list": "openai", "catalog_provider": "openai"},
    }
    arguments = [*common, "--set", "providers={}", "--set", "connections=" + json.dumps([gateway, mapped])]

    def ask(**fields):
        return h2_fixture.closed_host_request(ready["socket"], store, "model_list", **fields)

    def listed():
        return ask()["connections"]

    def expected(source, models, gateway_models=()):
        return [
            {"connection": "gateway", "source": source, "catalog_provider": "another-provider", "models": list(gateway_models)},
            {"connection": "openai", "source": source, "catalog_provider": "openai", "models": models},
        ]

    def await_list(wanted, description):
        value = fixture.wait_for(lambda: (value if (value := listed()) == wanted else None), description, timeout=30)
        assert value == wanted, (description, value, wanted)
        return value

    def catalog_requests():
        with endpoint.lock:
            return [headers for headers in endpoint.request_headers if headers[b":path"] == b"/api.json"]

    def refresh(connection="openai"):
        ticket = ask(mode="refresh", connection=connection)
        assert ticket["status"] == "accepted" and ticket["catalog_status"] == "pending", ticket
        return dict(mode="observe", connection=connection, instance=ticket["instance"], generation=ticket["generation"])

    def await_response(cursor, status, etag, previous, *, outcome="validated"):
        def finished():
            result = ask()
            return result["catalog_status"] == outcome
        fixture.wait_for(finished, f"catalog {status} {etag} {outcome}", timeout=30)
        with endpoint.lock:
            reply, = endpoint.catalog_responses[cursor:]
        assert (reply["status"], reply["etag"]) == (status, etag), reply
        assert reply["headers"].get(b"if-none-match") == previous, reply
        assert len(catalog_requests()) == cursor + 1

    def check_snapshot(poll, expected_status):
        def settled():
            status = ask(**poll)["status"]
            assert status in ("pending", expected_status), status
            return status == expected_status
        fixture.wait_for(settled, "completed live check with a held catalog", timeout=20)
        for _ in range(2):
            snapshot = ask(mode="snapshot")
            assert snapshot["catalog_status"] == "pending", snapshot
            selected = ask(mode="resolve", connection=poll["connection"], model=offline)
            assert selected["catalog_status"] == "pending", selected
            assert ask(**poll)["status"] == expected_status
        stale = ask(**{**poll, "instance": "00" * 16})
        assert stale["status"] == "stale_instance" and stale["connections"] == []
        assert stale["catalog_status"] == "pending"

    def change_catalog(payload, etag, *, live_status="succeeded"):
        with endpoint.lock:
            endpoint.catalog_release.clear()
            endpoint.catalog = payload
            endpoint.catalog_etag = etag
            cursor = len(endpoint.catalog_responses)
        first = refresh()
        fixture.wait_for(lambda: len(catalog_requests()) > cursor, "held catalog refresh", timeout=20)
        second = refresh("gateway")
        for poll in (first, second) * 3:
            assert ask(**poll)["catalog_status"] == "pending"
        check_snapshot(first, live_status)
        assert len(catalog_requests()) == cursor + 1
        return cursor

    try:
        host, ready = start_ready_process(arguments, env=env)
        await_list(expected("catalog_fallback", [shipped_openai_model(model) for model in CATALOG]),
                   "shipped fallback before any saved source")
        failed = refresh()
        check_snapshot(failed, "failed")
        endpoint.catalog_release.set()
        openai_shared = known_model(shipped, window, [changed_effort])
        gateway_shared = known_model(shipped, gateway_window, [refused_effort])
        saved_model = known_model(saved, 12345)
        first = expected("catalog_fallback", [openai_shared, known_model(offline), saved_model],
                         [gateway_shared, known_model(other)])
        await_list(first, "saved fallback lists each provider's IDs and facts for the shared ID")
        await_response(0, "200", '"catalog-v1"', None)
        stale = ask(**{**failed, "instance": "00" * 16})
        assert stale["status"] == "stale_instance" and stale["catalog_status"] == "validated", stale
        for _ in range(4):
            assert listed() == first
        assert len(catalog_requests()) == 1
        refresh()
        await_response(1, "304", '"catalog-v1"', b'"catalog-v1"')
        assert listed() == first

        def configure_shared(name, allowed, denied, limit):
            configured = fixture.command(
                "session", "configure", "--store", store, "--record", root / f"{name}.json", "--key", name,
                "--workspace", fixture.fixture_workspace(), "--connection", name, "--model", shipped, "--tools", "none",
                "--reasoning-effort", allowed, "--compaction-trigger", str(limit),
            )
            assert configured["answer"]["status"] == "accepted", configured
            session = configured["answer"]["session"]
            for field, options, code in (
                ("effort", ["--reasoning-effort", denied], "unsupported_reasoning_effort"),
                ("window", ["--compaction-trigger", str(limit + 1)], "compact_at_too_large"),
            ):
                key = f"{name}-{field}"
                refused = fixture.command(
                    "session", "configure", "--store", store, "--session", session,
                    "--record", root / f"{key}.json", "--key", key, *options, expect=3,
                )
                assert refused["answer"]["code"] == code, refused
            return session

        session = configure_shared("openai", changed_effort, refused_effort, window)
        configure_shared("gateway", refused_effort, changed_effort, gateway_window)

        live_ids = [other, saved, shipped, live]
        with endpoint.lock:
            endpoint.models = json.dumps({"data": [{"id": model} for model in live_ids]}).encode()
        live_first = expected("live", [unknown_model(other), saved_model, openai_shared, unknown_model(live)],
                              [known_model(other), unknown_model(saved), gateway_shared, unknown_model(live)])
        await_list(live_first, "live lists replace saved membership and retain each provider's facts")

        for name, row, owner in (("openai", known_model(offline), "openai"),
                                 ("gateway", unknown_model(offline), "another-provider")):
            exact = ask(mode="resolve", connection=name, model=offline)
            assert exact["catalog_status"] == "validated", exact
            assert exact["connections"] == [{"connection": name, "source": "live", "catalog_provider": owner,
                                             "models": [row]}], exact
        assert ask(mode="snapshot")["connections"] == live_first, "resolving a hidden selection changed discovery"

        cursor = change_catalog(body({live: {}}), '"catalog-v2"')
        for _ in range(8):
            assert listed() == live_first, "an in-flight refresh changed selected facts"
        endpoint.catalog_release.set()
        live_second = expected("live", [unknown_model(other), unknown_model(saved), unknown_model(shipped), known_model(live)],
                               [unknown_model(model) for model in live_ids])
        def coherent_publication():
            value = listed()
            assert value in (live_first, live_second), value
            return value if value == live_second else None
        fixture.wait_for(coherent_publication, "one-generation live known flags", timeout=30)

        await_response(cursor, "200", '"catalog-v2"', b'"catalog-v1"')
        cursor = change_catalog(b'{"openai":{"models":', '"catalog-invalid"')
        endpoint.catalog_release.set()
        await_response(cursor, "200", '"catalog-invalid"', b'"catalog-v2"', outcome="failed")
        for _ in range(4):
            assert listed() == live_second
        assert len(catalog_requests()) == cursor + 1
        refresh()
        await_response(cursor + 1, "200", '"catalog-invalid"', b'"catalog-v2"', outcome="failed")
        assert listed() == live_second
        fixture.stop_host(host)
        host = None
        endpoint.catalog_release.clear()
        with endpoint.lock:
            endpoint.models = b'{"error":"unavailable"}'
        host, ready = start_ready_process(arguments, env=env)
        await_list(expected("catalog_fallback", [known_model(live)]), "saved facts survive restart and malformed refresh")

        cursor = change_catalog(body({}), '"catalog-empty"', live_status="failed")
        endpoint.catalog_release.set()
        await_list(expected("catalog_fallback", []), "empty saved generation suppresses shipped IDs")
        await_response(cursor, "200", '"catalog-empty"', b'"catalog-v2"')
        refresh()
        await_response(cursor + 1, "304", '"catalog-empty"', b'"catalog-empty"')
        fixture.stop_host(host)
        host = None
        endpoint.catalog_release.clear()
        host, ready = start_ready_process(arguments, env=env)
        await_list(expected("catalog_fallback", []), "empty saved generation survives restart")
        absent = fixture.command(
            "session", "configure", "--store", store, "--session", session,
            "--record", root / "absent.json", "--key", "absent",
            "--reasoning-effort", changed_effort,
            "--compaction-trigger", str(max(window, CATALOG[shipped].context_window or 0) + 1),
        )
        assert absent["answer"]["status"] == "accepted", absent

        large_ids = [f"saved-{index:04d}-" + "x" * 160 for index in range(4096)]
        cursor = change_catalog(body({model: {} for model in reversed(large_ids)}), '"catalog-large"', live_status="failed")
        endpoint.catalog_release.set()
        large_models = [known_model(model) for model in large_ids]
        large = await_list(expected("catalog_fallback", large_models), "untruncated large saved catalog in sorted order")
        assert len(json.dumps(large).encode()) > 512 * 1024
        await_response(cursor, "200", '"catalog-large"', b'"catalog-empty"')
        fixture.stop_host(host)
        host = None
        endpoint.catalog_release.clear()
        credential = root / "codex.json"
        codex.credentials(credential)
        codex_arguments = [*common, "--set", 'providers={"codex":{}}']
        host, ready = start_ready_process(codex_arguments, env={**env, "RUI_CODEX_CREDENTIAL_FILE": str(credential)})
        codex_list = h2_fixture.closed_host_request(ready["socket"], store, "model_list")["connections"]
        assert codex_list == [{"connection": "codex", "source": "catalog", "catalog_provider": "openai",
                               "models": large_models}], codex_list
        cursor = len(endpoint.catalog_responses)
        poll = refresh("codex")
        completion = ask(**poll)
        assert completion["status"] == "unlisted" and completion["catalog_status"] == "pending", completion
        assert completion["connections"] == codex_list, completion
        assert len(json.dumps(completion).encode()) > 512 * 1024
        endpoint.catalog_release.set()
        await_response(cursor, "304", '"catalog-large"', b'"catalog-large"')
        for _ in range(3):
            settled = ask(**poll)
            assert settled["status"] == "unlisted" and settled["catalog_status"] == "validated", settled
            assert settled["connections"] == codex_list
        assert len(catalog_requests()) == cursor + 1
        for headers in catalog_requests():
            assert b"authorization" not in headers and b"chatgpt-account-id" not in headers, headers
            assert headers[b"accept-encoding"] == b"identity", headers
        print("saved catalog passed: source authority, changed effort/window admission, live order/known, coherent refresh, 304/failure, empty/restart and >512-KiB reply")
        complete = True
    finally:
        endpoint.catalog_release.set()
        def retire():
            thread.join(timeout=5)
            assert not thread.is_alive(), "saved catalog endpoint thread did not retire"
        cleaned = False
        try:
            dispose_all(lambda: fixture.stop_host(host) if host is not None else None,
                        endpoint.shutdown, endpoint.server_close, retire)
            cleaned = True
        finally:
            if complete and cleaned:
                shutil.rmtree(root)
            else:
                retain_failure_state("saved catalog failure state", root)
