import hashlib
import http.server
import ipaddress
import json
import os
import pathlib
import signal
import threading
import time

import model_fixture as fixture
from bash_fixture import action_for, allow, dispose_owner_case, execution_custody_idle
from host_process import HostDiagnostics, TestHTTPServer, dispose_all

TOKEN = "rui-fixture-credential-should-never-be-persisted"
FIRST_HEAD = "1" * 40
BASE_SHA = "2" * 40
QUEUE_ID = "fixture-private-queue-id"
COMMENT_ID = "fixture-discussion-comment"
COMMENT_BODY = "fixture-remote-comment-body-must-stay-private"
URL = "https://github.com/org/repo/pull/42"
RUN_ID = 46859965472
SUITE_ID = 126726978458
RUNS_PATH = "/repos/org/repo/actions/runs"
EXACT_ATTEMPT_PATH = f"{RUNS_PATH}/{RUN_ID}/attempts/1"
WORKFLOW_HEAD = {"sha": FIRST_HEAD, "ref": "topic", "repo": {"id": 8, "owner": {"login": "fork"}}}
WORKFLOW_BASE = {"repo": {"id": 7}, "sha": BASE_SHA, "ref": "main"}
AMBIENT = ("GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN")


def loopback_url(server, path=""):
    address, port = server.server_address[:2]
    assert ipaddress.ip_address(address).is_loopback and port > 0
    return f"http://{address}:{port}{path}"


def install_gh(directory, accounts):
    directory.mkdir(mode=0o700)
    (directory / "accounts.json").write_text(json.dumps(accounts))
    script = directory / "gh"
    script.write_text(f'''#!/usr/bin/env python3
import json, os, pathlib, sys
root = pathlib.Path(__file__).resolve().parent
with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps({{"argv": sys.argv[1:], "ambient": [n for n in {AMBIENT!r} if n in os.environ]}}) + "\\n")
accounts = json.loads((root / "accounts.json").read_text())
if sys.argv[1:] == ["auth", "status", "--hostname", "github.com", "--json", "hosts", "--no-refresh"]:
    print(json.dumps({{"hosts": {{"github.com": [{{"login": n, "state": "success"}} for n in accounts]}}}}))
elif len(sys.argv) == 8 and sys.argv[1:5] == ["auth", "token", "--hostname", "github.com"] and sys.argv[5] == "--user" and sys.argv[7] == "--no-refresh":
    if sys.argv[6] not in accounts:
        sys.exit(1)
    print({TOKEN!r})
else:
    sys.exit(2)
''')
    script.chmod(0o700)
    return directory


def gh_calls(directory):
    path = directory / "calls.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


class GitHub(TestHTTPServer):
    def __init__(self, *, queue=False, paged_discussion=False, workflow=None):
        super().__init__(("127.0.0.1", 0), Handler)
        self.workflow_state = self.poll_workflow_state = workflow
        self.rerun_succeeded = False
        self.merged = False
        self.queue = queue
        self.paged_discussion = paged_discussion
        self.queue_state = None
        self.discussion_state = "empty"
        self.requests = []
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self.serve_forever, daemon=True)

    def start(self):
        self.thread.start()
        return loopback_url(self)

    def complete_rerun(self):
        with self.lock:
            self.rerun_succeeded = True

    def merge(self, *, edit_discussion=False):
        with self.lock:
            if edit_discussion:
                self.discussion_state = "terminal_edit"
            self.merged = True

    def set_workflow_state(self, state):
        with self.lock:
            self.workflow_state = state

    def workflow_requests(self, state, path=RUNS_PATH):
        with self.lock:
            return sum(request.get("workflow_state") == state and request["path"].split("?")[0] == path
                       for request in self.requests)

    def set_queue_state(self, state):
        with self.lock:
            self.queue_state = state

    def set_discussion_state(self, state):
        with self.lock:
            self.discussion_state = state

    def discussion_requests(self, state, operation="discussion"):
        with self.lock:
            return sum(request.get("discussion_state") == state and request.get("operation") == operation
                       for request in self.requests)

    def queue_requests(self, state):
        with self.lock:
            return sum(request.get("queue_state", False) == state for request in self.requests)

    def poll_start_count(self):
        with self.lock:
            return sum(request["path"] == "/user" for request in self.requests)

    def request_count(self):
        with self.lock:
            return len(self.requests)

    def close(self):
        if self.thread.is_alive():
            self.shutdown()
        self.server_close()
        self.thread.join(timeout=15)
        assert not self.thread.is_alive(), "GitHub fixture did not stop"


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        authorized = self.headers.get("Authorization") == f"Bearer {TOKEN}"
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        query = request.get("query", "")
        operation = next((name for marker, name in (
            ("PullRequestWorkflowRollup", "workflow_rollup"), ("mergeQueueEntry", "queue"),
            ("DiscussionContinuations", "continuation"), ("reviewThreads", "discussion"),
        ) if marker in query), "reaction")
        with self.server.lock:
            state = self.server.queue_state
            discussion = self.server.discussion_state
            if discussion == "terminal_edit":
                final_pr = next(request for request in reversed(self.server.requests) if "merged" in request)
                if not final_pr["merged"]:
                    discussion = "empty"
            observed = {"path": self.path, "authorized": authorized, "operation": operation}
            if operation == "queue":
                observed["queue_state"] = state
            if operation in ("discussion", "continuation"):
                observed["discussion_state"] = discussion
            self.server.requests.append(observed)
        if not authorized:
            return self.reply(401, {})
        if self.path != "/graphql":
            return self.reply(400, {})
        if operation == "reaction":
            return self.reply(200, {"data": {"nodes": []}})
        if operation == "workflow_rollup":
            if request.get("variables") != {"owner": "org", "repo": "repo", "number": 42, "first": 100, "after": None}:
                return self.reply(400, {})
            contexts = {"totalCount": 1, "pageInfo": {"hasNextPage": False}, "nodes": [{
                "__typename": "CheckRun", "checkSuite": {"databaseId": SUITE_ID, "workflowRun": {"databaseId": RUN_ID}},
            }]}
            pull = {"number": 42, "headRefOid": FIRST_HEAD,
                    "statusCheckRollup": {"commit": {"oid": FIRST_HEAD}, "contexts": contexts}}
            return self.reply(200, {"data": {"repository": {"pullRequest": pull}}})
        if operation == "continuation":
            if request.get("variables") != {"page0Id": "fixture-pr", "page0After": "fixture-comment-cursor"}:
                return self.reply(400, {})
        elif request.get("variables") != {"owner": "org", "repo": "repo", "number": 42}:
            return self.reply(400, {})
        if operation in ("discussion", "continuation"):
            comments = [] if discussion in ("empty", "terminal_edit") else [{
                "id": COMMENT_ID, "author": None, "createdAt": "2025-01-01T00:00:00Z",
                "lastEditedAt": "2025-01-01T00:01:00Z" if discussion == "edited" else None,
                "body": COMMENT_BODY,
            }]
            total = len(comments) + int(self.server.paged_discussion)
            info = {"hasNextPage": False}
            if self.server.paged_discussion and operation == "discussion":
                comments = [{"id": "fixture-baseline", "author": None, "createdAt": "2025-01-01T00:00:00Z",
                             "lastEditedAt": "2025-01-01T00:02:00Z" if discussion == "terminal_edit" else None}]
                if total > 1:
                    info = {"hasNextPage": True, "endCursor": "fixture-comment-cursor"}
            connection = {"nodes": comments, "totalCount": total, "pageInfo": info}
            pull = {"__typename": "PullRequest", "id": "fixture-pr", "headRefOid": FIRST_HEAD,
                    "reviewDecision": None, "comments": connection}
            if operation == "continuation":
                if discussion == "hidden":
                    return self.reply(200, {"data": {"page0": None}, "errors": [{"path": ["page0"]}]})
                return self.reply(200, {"data": {"page0": pull}})
            return self.reply(200, {"data": {"repository": {"pullRequest": pull}}})
        if state == "rate_limited":
            return self.reply(429, {}, retry_after="120")
        if state == "forbidden":
            return self.reply(200, {"errors": [{"type": "FORBIDDEN"}]})
        entry = None if state is None else {"id": QUEUE_ID, "state": state}
        self.reply(200, {"data": {"repository": {"pullRequest": {
            "headRefOid": FIRST_HEAD, "baseRefOid": BASE_SHA, "baseRefName": "main", "mergeQueueEntry": entry,
        }}}})

    @staticmethod
    def workflow_run(attempt, conclusion):
        return {"id": RUN_ID, "event": "pull_request", "created_at": "2026-11-11T12:00:00Z",
                "repository": WORKFLOW_BASE["repo"], "head_repository": WORKFLOW_HEAD["repo"],
                "head_branch": WORKFLOW_HEAD["ref"], "head_sha": FIRST_HEAD,
                "check_suite_id": SUITE_ID, "pull_requests": [],
                "run_attempt": attempt, "status": "completed" if conclusion else "in_progress",
                "conclusion": conclusion}

    def do_GET(self):
        path = self.path.split("?")[0]
        with self.server.lock:
            head = FIRST_HEAD
            # Sample once so both PR reads and the optional reads see the same poll.
            if path == "/user":
                self.server.poll_workflow_state = self.server.workflow_state
            workflow = self.server.poll_workflow_state
            rerun_succeeded = self.server.rerun_succeeded or workflow == "terminal"
            merged = self.server.merged or workflow == "terminal"
            request = {"path": self.path, "authorized": self.headers.get("Authorization") == f"Bearer {TOKEN}"}
            if path == "/repos/org/repo/pulls/42":
                request["merged"] = merged
            if path in (RUNS_PATH, EXACT_ATTEMPT_PATH):
                request.update(workflow_state=workflow, merged=merged)
            self.server.requests.append(request)
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            status, body = 401, {}
        elif path == "/user":
            status, body = 200, {"login": "alice"}
        elif path == "/repos/org/repo/pulls/42":
            status, body = 200, {"state": "closed" if merged else "open", "draft": False,
                                 "merged_at": "2026-11-30T00:00:00Z" if merged else None, "head": {"sha": head},
                                 "requested_reviewers": [], "requested_teams": []}
            if self.server.queue:
                body["base"] = WORKFLOW_BASE
            if workflow is not None:
                body.update(number=42, head=WORKFLOW_HEAD, base=WORKFLOW_BASE)
        elif path == "/repos/org/repo/pulls/42/reviews":
            status, body = 200, []
        elif path == f"/repos/org/repo/commits/{head}/check-runs":
            runs = [{"id": id_, "head_sha": head, "name": "build", "app": {"id": 1},
                     "status": "completed", "conclusion": conclusion}
                    for id_, conclusion in [(1, "failure"), (2, "failure"), *([(3, "success")] if rerun_succeeded else [])]]
            status, body = 200, {"total_count": len(runs), "check_runs": runs}
        elif path == f"/repos/org/repo/commits/{head}/status":
            status, body = 200, {"sha": head, "state": "pending", "total_count": 0, "statuses": []}
        elif path == RUNS_PATH and workflow is not None:
            if workflow == "denied":
                status, body = 403, {}
            else:
                run = self.workflow_run(2, "success") if workflow == "terminal" else self.workflow_run(1, None)
                status, body = 200, {"total_count": 1, "workflow_runs": [run]}
        elif self.path == "/repos/org/repo/pulls?state=all&head=fork%3Atopic&per_page=100&page=1":
            status, body = 200, [{"number": 42, "created_at": "2026-11-10T12:00:00Z",
                                  "head": WORKFLOW_HEAD, "base": WORKFLOW_BASE}]
        elif path == EXACT_ATTEMPT_PATH and workflow == "terminal":
            status, body = 200, self.workflow_run(1, "failure")
        else:
            status, body = 404, {}
        self.reply(status, body)

    def reply(self, status, body, *, retry_after=None):
        encoded = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        if retry_after is not None:
            self.send_header("Retry-After", retry_after)
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, *_args):
        pass


def scrubbed_environment(home, gh_directory):
    saved = os.environ.copy()
    for name in list(os.environ):
        if name.startswith(("RUI_", "GH_", "GITHUB_")):
            del os.environ[name]
    os.environ["HOME"] = str(home)
    os.environ["GH_CONFIG_DIR"] = str(pathlib.Path(home) / "gh-config")
    os.environ["PATH"] = str(gh_directory) + os.pathsep + saved.get("PATH", os.defpath)
    for name in AMBIENT:
        os.environ[name] = "rui-fixture-ambient-token"
    return saved


def prove_watch(state, mode):
    case = pathlib.Path(state) / f"watch-{mode}"
    case.mkdir(mode=0o700)
    workspace = case / "workspace"
    workspace.mkdir()
    home = case / "home"
    home.mkdir()
    gh = install_gh(case / "bin", ["alice", "bob"])
    store = case / "store"
    github = GitHub(queue=mode == "queue", paged_discussion=mode == "discussion",
                    workflow={"workflow": "active", "change": "denied"}.get(mode))
    arguments = json.dumps({"url": URL, "account": "alice"})
    provider = fixture.SuccessEndpoint([
        fixture.sse_tool_calls("watch-call", [("watch_github_pr", "watch", arguments)]),
        fixture.sse_answer("continued", "continued-r", "continued-m", "watch started")[0],
        *([fixture.sse_answer(f"queue-{i}", f"queue-r-{i}", f"queue-m-{i}", "queue change received")[0]
           for i in range(3)] if mode == "queue" else
          [fixture.sse_answer(f"discussion-{i}", f"discussion-r-{i}", f"discussion-m-{i}", "discussion change received")[0]
           for i in range(3)] if mode == "discussion" else
          [fixture.sse_answer("change", "change-r", "change-m", "rerun received")[0]] if mode not in ("stop", "workflow") else []),
        *([] if mode in ("stop", "workflow") else [fixture.sse_answer("woken", "woken-r", "woken-m", "watch result received")[0]]),
        *([fixture.sse_answer("terminal-followup", "terminal-followup-r", "terminal-followup-m", "watch result received")[0]]
          if mode == "discussion" else []),
        fixture.sse_answer("barrier", "barrier-r", "barrier-m", "barrier complete")[0],
    ])
    thread = threading.Thread(target=provider.serve_forever, daemon=True)
    host = recovered = session = diagnostics = None
    saved = scrubbed_environment(home, gh)

    def wait(observe, description):
        return fixture.wait_for(observe, description, deadline=deadline)

    deadline = time.monotonic() + 90
    try:
        api = github.start()
        provider_url = loopback_url(provider, "/responses")
        thread.start()
        host = fixture.start_host(store, provider_url, "--test-github-api-origin", api, active_capacity=2)
        diagnostics = HostDiagnostics(host)
        session = fixture.command(
            "session", "configure", "--store", store, "--key", "configure", "--record", case / "configure.json",
            "--workspace", workspace, "--connection", "codex", "--model", "gpt-6-sol", "--tools", "watch_github_pr",
            "--permission-mode", "ask",
        )["context"]["session"]
        fixture.message(case, store, "message", session, "Watch the pull request")
        action = wait(lambda: action_for(store, session), "watch awaiting approval")["action"]
        assert fixture.read_action(store, session, action, "arguments") == arguments.encode()
        allow(case, store, "allow", session, action)
        if mode == "queue":
            wait(lambda: github.queue_requests(None) >= 2, "two complete queue baseline polls")
            with github.lock:
                first_poll = [request["path"].split("?")[0] for request in github.requests[:9]]
            assert first_poll == ["/user", "/repos/org/repo/pulls/42", f"/repos/org/repo/commits/{FIRST_HEAD}/check-runs",
                                  f"/repos/org/repo/commits/{FIRST_HEAD}/status", "/repos/org/repo/pulls/42/reviews",
                                  "/repos/org/repo/pulls/42", "/graphql", "/graphql", "/graphql"], first_poll
        elif mode == "discussion":
            wait(lambda: github.discussion_requests("empty") >= 2, "complete discussion baseline")
        elif mode in ("workflow", "change"):
            initial = "active" if mode == "workflow" else "denied"
            wait(lambda: github.workflow_requests(initial) >= 2, "Actions baseline polls")
        else:
            wait(lambda: github.request_count() >= 6, "baseline observation")
        fixture.command("action", "background", "--store", store, "--session", session, "--action", action,
                        "--key", "promote", "--record", case / "promote.json")
        wait(lambda: fixture.completed_observation(store, "message"), "promotion continuation")
        assert len(provider.requests) == 2, provider.requests
        running = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
        assert running["state"] == "attempted" and running["final"] is None, running
        calls = gh_calls(gh)
        assert [call["argv"][-2] for call in calls] == ["alice"] and all(not call["ambient"] for call in calls), calls
        assert all(request["authorized"] for request in github.requests), github.requests
        final_key = f"rui.core/action-final/{action}"

        if mode == "workflow":
            final = prove_workflow_delivery(github, provider, store, session, action, wait)
        elif mode == "queue":
            identity = hashlib.sha256(b"merge-queue-entry\0" + QUEUE_ID.encode()).hexdigest()
            for i, (state, kind) in enumerate((("QUEUED", "queue_entry_added"),
                                                ("AWAITING_CHECKS", "queue_entry_state_changed"),
                                                (None, "queue_entry_removed")), 1):
                github.set_queue_state(state)
                key = f"rui.core/action-value/{action}/{i}"
                wait(lambda: fixture.completed_observation(store, key), kind)
                assert fixture.read_result(store, key) == b"queue change received"
                woken = json.loads(provider.requests[-1])
                message = [item for item in woken["input"] if item.get("role") == "user"][-1]["content"]
                value = json.loads(message[1]["text"])
                expected = {"kind": kind, "head_sha": FIRST_HEAD, "observed_at": value["event"]["observed_at"], "entry_id": identity}
                if state is not None:
                    expected["state"] = state.lower()
                assert value == {"outcome": "changed", "event": expected}, value
                if i == 1:
                    github.set_queue_state("forbidden")
                    wait(lambda: github.queue_requests("forbidden") >= 2, "unavailable queue response")
                    assert len(provider.requests) == 3, provider.requests
        elif mode == "discussion":
            for i, (state, change_kind) in enumerate((("added", "added"), ("edited", "edited"), ("empty", "removed")), 1):
                github.set_discussion_state(state)
                key = f"rui.core/action-value/{action}/{i}"
                wait(lambda: fixture.completed_observation(store, key), f"conversation {change_kind}")
                assert fixture.read_result(store, key) == b"discussion change received"
                woken = json.loads(provider.requests[-1])
                message = [item for item in woken["input"] if item.get("role") == "user"][-1]["content"]
                value = json.loads(message[1]["text"])
                event = value["event"]
                assert value == {"outcome": "changed", "event": {
                    "kind": "discussion", "observed_at": event["observed_at"], "head_sha": FIRST_HEAD,
                    "change": change_kind, "subject": "conversation", "details": {"id": COMMENT_ID},
                }}, value
                if state == "added":
                    github.set_discussion_state("hidden")
                    wait(lambda: github.discussion_requests("hidden", "continuation") >= 2, "unavailable conversation continuations")
                    assert len(provider.requests) == 3, provider.requests
                if state == "edited":
                    wait(lambda: github.discussion_requests("edited", "continuation") >= 2, "complete coverage after the gap")
        elif mode != "stop":
            github.complete_rerun()
            value_key = f"rui.core/action-value/{action}/1"
            wait(lambda: fixture.completed_observation(store, value_key), "passing rerun wakes the model")
            assert fixture.read_result(store, value_key) == b"rerun received"
            running = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
            assert running["state"] == "attempted" and running["final"] is None, running
            woken = json.loads(provider.requests[-1])
            message = [item for item in woken["input"] if item.get("role") == "user"][-1]["content"]
            assert message[0]["text"] == f"[Rui: background Action {action} published value 1. The value follows.]\n", message
            change = json.loads(message[1]["text"])
            assert change.keys() == {"outcome", "event"} and change["outcome"] == "changed", change
            event = change["event"]
            assert event == {"kind": "check_changed", "head_sha": FIRST_HEAD, "observed_at": event["observed_at"],
                             "source": "check_run", "id": 3, "status": "completed", "conclusion": "success"}, change

        if mode in ("change", "queue", "discussion"):
            if mode == "queue":
                github.set_queue_state("rate_limited")
                wait(lambda: github.queue_requests("rate_limited") == 1, "optional rate limit")
                # Observe a whole later REST poll before merging, without waiting for Retry-After.
                after_limit = github.poll_start_count()
                wait(lambda: github.poll_start_count() >= after_limit + 2, "mandatory REST poll during queue cooldown")
            github.merge(edit_discussion=mode == "discussion")
            wait(lambda: fixture.completed_observation(store, final_key), "merge ends the watch")
            assert fixture.read_result(store, final_key) == b"watch result received"
            final = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
            assert final["state"] == "resolved" and final["final"]["code"] == "succeeded", final
            if mode == "change":
                with github.lock:
                    assert any(request.get("workflow_state") == "denied" and request.get("merged")
                               and request["path"].split("?")[0] == RUNS_PATH for request in github.requests)
            terminal_envelope = f"[Rui: background Action {action} reached its final Resolution. The result follows.]\n"
            if mode == "discussion":
                edit_envelope = f"[Rui: background Action {action} published value 4. The value follows.]\n"
                deliveries = watch_deliveries(provider, (edit_envelope, terminal_envelope))
                assert list(deliveries) == [edit_envelope, terminal_envelope], deliveries
                edit = json.loads(deliveries[edit_envelope])
                assert edit == {"outcome": "changed", "event": {
                    "kind": "discussion", "observed_at": edit["event"]["observed_at"], "head_sha": FIRST_HEAD,
                    "change": "edited", "subject": "conversation", "details": {"id": "fixture-baseline"},
                }}, edit
                assert json.loads(final["values"]["items"][-1]["text"]) == edit, final
                assert json.loads(deliveries[terminal_envelope]) == {"outcome": "merged"}, deliveries
            else:
                woken = json.loads(provider.requests[-1])
                message = [item for item in woken["input"] if item.get("role") == "user"][-1]["content"]
                assert message[0]["text"] == terminal_envelope, message
                assert json.loads(message[1]["text"]) == {"outcome": "merged"}, message
                assert len(provider.requests) == (6 if mode == "queue" else 4), provider.requests
        elif mode == "workflow":
            assert final["state"] == "resolved" and final["final"]["code"] == "succeeded", final
        elif mode == "stop":
            stopped = fixture.command("action", "stop", "--store", store, "--session", session, "--action", action,
                                      "--key", "stop", "--record", case / "stop.json")
            assert stopped["answer"]["status"] == "accepted", stopped
            final = wait(lambda: (value if (value := fixture.command(
                "action", "read", "--store", store, "--session", session, "--action", action
            ))["state"] == "resolved" else None), "cancelled watch")
            assert final["final"]["code"] == "cancelled", final
            wait(lambda: execution_custody_idle(store, session), "cancelled watch cleanup")
            assert fixture.command("request", "inspect", "--store", store, "--key", final_key)["observation"]["status"] == "absent"
            assert len(provider.requests) == 2, provider.requests
        else:
            crash = fixture.crash_host(host, case, "host-crash", diagnostics)
            assert crash["returncode"] == -signal.SIGKILL, crash
            before = github.request_count()
            recovered = fixture.start_host(store, provider_url, "--test-github-api-origin", api, active_capacity=2)
            wait(lambda: fixture.completed_observation(store, final_key), "Host loss wakes the model")
            final = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
            assert final["state"] == "resolved" and final["final"]["code"] == "indeterminate", final
            woken = json.loads(provider.requests[-1])
            message = [item for item in woken["input"] if item.get("role") == "user"][-1]["content"]
            assert "The Host stopped while watching this pull request." in message[1]["text"], message
            assert [json.loads(value["text"]) for value in final["values"]["items"]] == [change], final
            assert github.request_count() == before, "a recovered Host replayed the watch"
            assert len(gh_calls(gh)) == 1, gh_calls(gh)

        settled = github.request_count()
        calls_after = len(gh_calls(gh))
        fixture.message(case, store, "barrier", session, "Continue after the watch")
        wait(lambda: fixture.completed_observation(store, "barrier"), "post-settlement Turn")
        barrier_result = fixture.read_result(store, "barrier")
        allowed = (b"barrier complete", b"watch result received") if mode == "discussion" else (b"barrier complete",)
        assert barrier_result in allowed, (mode, barrier_result, len(provider.requests))
        wait(lambda: execution_custody_idle(store, session), "post-settlement cleanup")
        assert github.request_count() == settled and len(gh_calls(gh)) == calls_after
        visible = b"\n".join(provider.requests) + json.dumps(final).encode()
        assert TOKEN.encode() not in visible and b"rui-fixture-ambient-token" not in visible
        assert QUEUE_ID.encode() not in visible and COMMENT_BODY.encode() not in visible
        with github.lock:
            assert all(request["authorized"] for request in github.requests), github.requests
        for path in store.rglob("*"):
            if path.is_file():
                data = path.read_bytes()
                assert TOKEN.encode() not in data and COMMENT_BODY.encode() not in data, path
    finally:
        os.environ.clear()
        os.environ.update(saved)
        dispose_all(
            lambda: fixture.stop_host(recovered) if recovered is not None else None,
            lambda: dispose_owner_case(host, provider, thread),
            github.close,
        )
    receipt = {"mode": mode, "action": action}
    if mode == "queue":
        polls = []
        limited = None
        limited_request = None
        for request in github.requests:
            if request["path"] == "/user":
                polls.append([])
            polls[-1].append(request["path"].split("?")[0])
            if request.get("queue_state") == "rate_limited":
                assert limited is None, polls
                limited = len(polls)
                limited_request = len(polls[-1])
        assert limited is not None and len(polls) >= limited + 2, polls
        assert all(poll == first_poll for poll in polls[:limited - 1]), polls
        limited_poll = polls[limited - 1]
        # Rotation allows discussion before the first queue 429, never after it.
        assert limited_poll in (first_poll[:-2], first_poll) and len(limited_poll) == limited_request, polls
        assert all(poll == first_poll[:-3] for poll in polls[limited:]), polls
        receipt.update(open_polls=len(polls) - 1, open_requests_per_poll=len(first_poll),
                       cooldown_open_polls=len(polls) - 1 - limited,
                       terminal_requests=len(polls[-1]), total_requests=sum(map(len, polls)))
    return receipt


def watch_deliveries(provider, envelopes):
    with provider.lock:
        requests = list(provider.requests)
    deliveries = {}
    for request in requests:
        for item in json.loads(request)["input"]:
            if item.get("role") != "user" or len(item["content"]) != 2:
                continue
            envelope, payload = (part.get("text") for part in item["content"])
            if envelope in envelopes:
                assert deliveries.setdefault(envelope, payload) == payload
    return deliveries


def prove_workflow_delivery(github, provider, store, session, action, wait):
    expected = [
        {"kind": "workflow_coverage_changed", "coverage": "partial"},
        {"kind": "workflow_coverage_changed", "coverage": "complete"},
        {"kind": "check_changed", "source": "check_run", "id": 3, "status": "completed", "conclusion": "success"},
        {"kind": "workflow_attempt_changed", "run_id": RUN_ID, "attempt": 1, "status": "completed", "conclusion": "failure"},
        {"kind": "workflow_attempt_changed", "run_id": RUN_ID, "attempt": 2, "status": "completed", "conclusion": "success"},
    ]
    envelopes = [f"[Rui: background Action {action} published value {i}. The value follows.]\n"
                 for i in range(1, len(expected) + 1)]
    terminal = f"[Rui: background Action {action} reached its final Resolution. The result follows.]\n"
    with provider.lock:
        provider.responses_by_input = {
            envelope: fixture.sse_answer(f"workflow-{i}", f"workflow-r-{i}", f"workflow-m-{i}", "workflow received")[0]
            for i, envelope in enumerate(envelopes)
        }
        provider.responses_by_input[terminal] = fixture.sse_answer("merge", "merge-r", "merge-m", "watch result received")[0]
        provider.responses_by_input["Continue after the watch"] = provider.responses[-1]
    for i, state in enumerate(("denied", "active"), 1):
        github.set_workflow_state(state)
        key = f"rui.core/action-value/{action}/{i}"
        wait(lambda: fixture.completed_observation(store, key), f"Actions coverage becomes {expected[i - 1]['coverage']}")

    github.set_workflow_state("terminal")
    final_key = f"rui.core/action-final/{action}"
    wait(lambda: fixture.completed_observation(store, final_key), "same-poll workflow results and merge reach the model")
    assert fixture.read_result(store, final_key) == b"watch result received"
    assert github.workflow_requests("terminal", EXACT_ATTEMPT_PATH) == 1
    deliveries = watch_deliveries(provider, (*envelopes, terminal))
    assert list(deliveries) == [*envelopes, terminal], deliveries
    values = [json.loads(deliveries[envelope]) for envelope in envelopes]
    for value, fields in zip(values, expected):
        assert value == {"outcome": "changed", "event": {
            "head_sha": FIRST_HEAD, "observed_at": value["event"]["observed_at"], **fields,
        }}, value
    assert len({value["event"]["observed_at"] for value in values[2:]}) == 1, values
    assert json.loads(deliveries[terminal]) == {"outcome": "merged"}, deliveries
    final = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
    assert [json.loads(item["text"]) for item in final["values"]["items"]] == values, final
    return final


def prove_watches(state):
    return [prove_watch(state, mode) for mode in ("change", "stop", "restart", "queue", "discussion", "workflow")]
