#!/usr/bin/env python3

import base64
import json
import os
import pathlib
import shutil
import sys
import tempfile
import time
import urllib.parse

import bash_fixture as bash
import model_fixture as fixture
import host_process
from host_process import retain_failure_state, start_ready_process
from control_fixture import raw_request
from codex_fixture import expected_user_agent


CLIENT = "rui-test-plan-client"
SUBJECT = "plan-subject"
PLAN_SCOPE = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
FAR = 4102444800
PLAN_MODELS = json.dumps({"models": [
    {"slug": "gpt-6-terra", "display_name": "Terra", "visibility": "list", "context_window": 1,
     "supported_reasoning_levels": [{"effort": "minimal"}]},
    {"slug": "plan-hidden", "visibility": "hide"},
    {"slug": "gpt-6-sol", "visibility": "list"},
]}).encode()
QUOTA = fixture.encode_sse([{"type": "response.failed", "response": {"status": "failed", "error": {
    "code": "subscription_sharing_usage_limit_exceeded", "message": "Plan limit reached."}}}])


def compact(claims, signature):
    payload = base64.urlsafe_b64encode(json.dumps(claims, separators=(",", ":")).encode()).rstrip(b"=").decode()
    return "e30." + payload + "." + signature


ID = compact({"sub": SUBJECT}, "c2ln")


def access(expires_at, signature):
    return compact({"exp": expires_at}, signature)


def credentials(path, *, token, expires_at, refresh="plan-refresh-1", client=CLIENT, generation=1):
    path.write_text(
        "version=3\ngeneration=" + str(generation) + "\naccount_id=" + SUBJECT + "\nclient_id=" + client +
        "\nfedramp=0\nid_token=" + ID + "\naccess_token=" + token + "\nrefresh_token=" + refresh +
        "\nexpires_at=" + str(expires_at) + "\nrefreshed_at=1750000000\nstate=ready\n"
    )
    path.chmod(0o600)


def credential_facts(path):
    return dict(line.split("=", 1) for line in path.read_text().splitlines())


class PlanHandler(fixture.SuccessHandler):

    def do_GET(self):
        with self.server.lock:
            status, payload = self.server.models
            self.server.model_gets.append({
                "path": self.path,
                "authorization": self.headers.get("Authorization"),
                "user_agent": self.headers.get("User-Agent"),
                "status": status,
            })
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(payload)
        self.close_connection = True

    def do_POST(self):
        if self.path.endswith("/oauth/token"):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            with self.server.lock:
                self.server.token_requests.append(urllib.parse.parse_qs(body.decode(), strict_parsing=True))
                answer = self.server.tokens.pop(0)
            payload = json.dumps(answer).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(payload)
            self.close_connection = True
            return
        with self.server.lock:
            self.server.observed.append({
                "path": self.path,
                "authorization": self.headers.get("Authorization"),
                "account": self.headers.get("ChatGPT-Account-ID"),
                "fedramp": self.headers.get("X-OpenAI-FedRAMP"),
                "user_agent": self.headers.get("User-Agent"),
            })
        super().do_POST()


def start(store, endpoint, *extra):
    host, _ = start_ready_process(
        [fixture.RUI, "host", "serve", "--store", store, "--test-call-ceiling", "2",
         "--set", f"providers.chatgpt.endpoint={endpoint}", "--set", f"providers.chatgpt.tokenEndpoint={endpoint.removesuffix('/responses')}/oauth/token", *extra],
        required_fields={"execution": "enabled"},
    )
    return host


def model_list_request(host, store, **fields):
    head, body = raw_request(host.rui_ready_fields["socket"], "/v1/model-list", json.dumps({
        "version": host_process.WIRE_VERSION, "kind": "model_list", "store": str(store), **fields,
    }).encode())
    assert b" 200 " in head, (head, body)
    return json.loads(body)


def plan_entry(reply):
    plan = next(entry for entry in reply["connections"] if entry["connection"] == "chatgpt")
    assert plan["catalog_provider"] == "openai", plan
    return plan


def settled_list(host, store, source, description):
    return fixture.wait_for(
        lambda: (entry if (entry := plan_entry(model_list_request(host, store)))["source"] == source else None),
        description, timeout=20, interval=0.1)


def refresh_list(host, store):
    ticket = model_list_request(host, store, mode="refresh", connection="chatgpt")
    assert ticket["status"] == "accepted", ticket

    def observe():
        reply = model_list_request(host, store, mode="observe", connection="chatgpt",
                                   instance=ticket["instance"], generation=ticket["generation"])
        assert reply["instance"] == ticket["instance"] and reply["generation"] == ticket["generation"], reply
        return None if reply["status"] == "pending" else reply

    return fixture.wait_for(observe, "the requested ChatGPT model list generation", timeout=20)


def run():
    state = pathlib.Path(tempfile.mkdtemp(prefix="rui-chatgpt.")).resolve()
    credential_dir = state / "private"
    credential_dir.mkdir(mode=0o700)
    credential_file = credential_dir / "chatgpt.json"
    os.environ["RUI_CHATGPT_CREDENTIAL_FILE"] = str(credential_file)
    soon = int(time.time()) + 60
    first, second, third = access(soon, "Zmlyc3Q"), access(FAR, "c2Vjb25k"), access(FAR, "dGhpcmQ")
    credentials(credential_file, token=first, expires_at=soon)
    original_credential = credential_facts(credential_file)
    endpoint = fixture.SuccessEndpoint([
        fixture.sse_answer("plan-1", "plan-r1", "plan-m1", "first plan answer")[0],
        fixture.sse_answer("plan-2", "plan-r2", "plan-m2", "second plan answer")[0],
        fixture.ResponseSpec(b"stale token", {"X-Request-Id": "stale"}, 401),
        fixture.sse_answer("plan-3", "plan-r3", "plan-m3", "refreshed plan answer")[0],
        QUOTA,
    ])
    endpoint.RequestHandlerClass = PlanHandler
    endpoint.observed = []
    endpoint.model_gets = []
    endpoint.models = (200, PLAN_MODELS)
    endpoint.token_requests = []
    endpoint.h2c = False
    endpoint.tokens = [
        {"access_token": second, "refresh_token": "plan-refresh-2", "token_type": "Bearer", "scope": PLAN_SCOPE},
        {"access_token": third, "refresh_token": "plan-refresh-3", "token_type": "Bearer", "scope": PLAN_SCOPE},
    ]
    endpoint.start()
    url = f"http://127.0.0.1:{endpoint.server_port}/v1/responses"
    store = state / "store"
    host = None
    complete = False
    try:
        host = start(store, url, "--test-retry-waits-ms", "1,1,1")
        status = fixture.command("host", "status", "--store", store)
        assert host_process.capability_routes(status["capabilities"])["chatgpt"] == "chatgpt_plan", status
        configured = fixture.command(
            "session", "configure", "--store", store, "--record", state / "configure.json",
            "--key", "configure",
            "--connection", "chatgpt", "--model", "gpt-6-sol", "--tools", "none",
        )
        assert configured["answer"]["status"] == "accepted", configured
        session = configured["answer"]["session"]

        fixture.message(state, store, "http1-refresh", session, "refresh against an HTTP/1-only peer")
        failed = fixture.wait_for(lambda: fixture.observe(store, "http1-refresh").get("result"),
                                  "credential refresh to settle against an HTTP/1-only peer")
        fixture.stop_host(host)
        host = None
        with endpoint.lock:
            assert not endpoint.token_requests, "the HTTP/1-only peer received a refresh POST"
            assert not endpoint.observed, "the model received a request without a refreshed credential"
        assert failed == {"status": "failed", "code": "retry_exhausted"}, failed
        facts = credential_facts(credential_file)
        assert facts == original_credential | {"state": "renewal_due"}, (facts["generation"], facts["state"])

        endpoint.h2c = True
        host = start(store, url)
        fixture.message(state, store, "first", session, "first plan message")
        fixture.wait_for(lambda: fixture.completed_observation(store, "first"), "first plan answer")
        assert fixture.read_result(store, "first") == b"first plan answer"
        assert len(endpoint.token_requests) == 1, endpoint.token_requests
        assert endpoint.token_requests[0] == {
            "grant_type": ["refresh_token"], "client_id": [CLIENT], "refresh_token": ["plan-refresh-1"],
            "resource": ["https://api.openai.com/v1"],
        }, endpoint.token_requests[0]
        facts = credential_facts(credential_file)
        assert (facts["generation"], facts["state"], facts["access_token"], facts["client_id"]) == ("2", "ready", second, CLIENT), facts
        assert endpoint.observed[0] == {
            "path": "/v1/responses", "authorization": "Bearer " + second, "account": None, "fedramp": None,
            "user_agent": expected_user_agent(),
        }, endpoint.observed[0]

        listed = settled_list(host, store, "live", "the plan's live model list")
        assert [model["id"] for model in listed["models"]] == ["gpt-6-terra", "gpt-6-sol"], listed
        assert endpoint.model_gets and all(get == {
            "path": "/v1/models", "authorization": "Bearer " + second, "user_agent": expected_user_agent(), "status": 200,
        } for get in endpoint.model_gets), endpoint.model_gets
        assert len(endpoint.token_requests) == 1, endpoint.token_requests

        changed = fixture.command(
            "session", "configure", "--store", store, "--session", session,
            "--record", state / "effort-high.json", "--key", "effort-high", "--reasoning-effort", "high",
        )
        assert changed["answer"]["status"] == "accepted", changed
        fixture.message(state, store, "second", session, "second plan message")
        fixture.wait_for(lambda: fixture.completed_observation(store, "second"), "second plan answer")
        later = json.loads(endpoint.requests[1])
        assert later["reasoning"] == {"effort": "high"}, later
        assert not [item for item in later["input"] if item.get("type") == "configuration_update"], later["input"]
        assert len(endpoint.token_requests) == 1, "a token far from expiry was refreshed"

        fixture.message(state, store, "stale", session, "refresh a rejected token")
        answered = fixture.wait_for(lambda: fixture.completed_observation(store, "stale"), "answer after forced refresh")
        assert answered["binding"]["attempt"] == "2", answered
        assert fixture.read_result(store, "stale") == b"refreshed plan answer"
        assert len(endpoint.token_requests) == 2 and endpoint.token_requests[1]["refresh_token"] == ["plan-refresh-2"], endpoint.token_requests
        assert [seen["authorization"] for seen in endpoint.observed[2:]] == ["Bearer " + second, "Bearer " + third], endpoint.observed
        assert all(seen["account"] is None and seen["fedramp"] is None for seen in endpoint.observed), endpoint.observed
        assert endpoint.requests[2] == endpoint.requests[3], "the replacement changed the model request"
        assert credential_facts(credential_file)["generation"] == "3"

        fixture.message(state, store, "quota", session, "past the plan's limit")
        limited = fixture.wait_for(lambda: fixture.observe(store, "quota").get("result") and fixture.observe(store, "quota"), "plan quota refusal")
        assert limited["result"] == {"status": "failed", "code": "provider_quota"}, limited
        assert limited["binding"]["attempt"] == "1" and len(endpoint.requests) == 5, (limited, len(endpoint.requests))

        prompt = fixture.model_instructions(store=store, session=session, model="gpt-6-sol")
        assert all(fixture.request_system_prompt(json.loads(body)) == prompt for body in endpoint.requests)
        for status, body in ((500, b'{"error":"unavailable"}'), (401, b"stale token")):
            with endpoint.lock:
                endpoint.models = (200, PLAN_MODELS)
            refreshed = refresh_list(host, store)
            assert refreshed["status"] == "succeeded", refreshed
            live = plan_entry(refreshed)
            assert live["source"] == "live" and live["models"] == listed["models"], live

            with endpoint.lock:
                endpoint.models = (status, body)
                before_refresh = len(endpoint.model_gets)
            refused = refresh_list(host, store)
            assert refused["status"] == "failed" and plan_entry(refused) == live, (status, refused, live)
            with endpoint.lock:
                assert [get["status"] for get in endpoint.model_gets[before_refresh:]] == [status], endpoint.model_gets

            fixture.stop_host(host)
            host = None
            with endpoint.lock:
                before_start = len(endpoint.model_gets)
            host = start(store, url)
            initial = refresh_list(host, store)
            assert initial["status"] == "failed", (status, initial)
            fallback = plan_entry(initial)
            assert fallback["source"] == "catalog_fallback", fallback
            assert fallback["models"] and all(model["known"] for model in fallback["models"]), fallback
            with endpoint.lock:
                assert any(get["status"] == status for get in endpoint.model_gets[before_start:]), endpoint.model_gets
        assert len(endpoint.token_requests) == 2, endpoint.token_requests

        fixture.stop_host(host)
        host = None
        assert bash.rows(store, "SELECT s.provider, r.codec FROM session s JOIN session_revision r ON r.session_ref=s.session_ref AND r.revision=s.revision WHERE s.session_ref=?", (session,)) == [("chatgpt", "openai-responses/3")]
        credentials(credential_file, token=access(FAR, "b3RoZXI"), expires_at=FAR, client="another-client")
        gets = len(endpoint.model_gets)
        host = start(store, url)
        fixture.message(state, store, "foreign", session, "another client's record")
        fixture.wait_for(lambda: fixture.observe(store, "foreign").get("result"), "fixture refusal")
        settled_list(host, store, "catalog_fallback", "catalog fallback for another client's record")
        assert len(endpoint.requests) == 5 and len(endpoint.token_requests) == 2, "another client's record reached the fixture"
        assert len(endpoint.model_gets) == gets, "another client's record reached the model list"
        fixture.stop_host(host)
        host = None

        credential_file.unlink()
        host = start(store, url)
        settled_list(host, store, "catalog_fallback", "catalog fallback without a sign-in")
        assert len(endpoint.model_gets) == gets, "the model list was asked for without a sign-in"
        fixture.stop_host(host)
        host = None
        for secret in (second.encode(), third.encode(), b"plan-refresh-3"):
            assert not bash.rows(store, "SELECT 1 FROM content WHERE instr(payload, ?) > 0", (secret,))
        print("chatgpt plan passed: bearer only, codec 3, refresh at expiry and on a 401 over the plan wire, "
              "HTTP/1-only refresh stays unsent and leaves the same tokens due for renewal, "
              "a plan limit refused once, and model refresh retention and initial catalog fallback")
        complete = True
    finally:
        incoming_error = sys.exc_info()[1]
        errors = []
        for dispose in (lambda: fixture.stop_host(host) if host is not None else None,
                        endpoint.retire):
            try:
                dispose()
            except BaseException as error:
                errors.append(error)
        del os.environ["RUI_CHATGPT_CREDENTIAL_FILE"]
        if complete and incoming_error is None and not errors:
            shutil.rmtree(state)
        else:
            retain_failure_state("ChatGPT plan failure state", state)
        if errors and incoming_error is None:
            raise errors[0]


if __name__ == "__main__":
    host_process.enter()
    run()
