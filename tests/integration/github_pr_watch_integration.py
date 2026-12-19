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
COMMENT_ID = 123
PRIVATE = "fixture-unselected-field-must-stay-private"
URL = "https://github.com/org/repo/pull/42"
DISCUSSION_URL = "https://github.com/org/repo/discussions/434"
PULL_PATH = "/repos/org/repo/pulls/42"
COMMENTS_PATH = "/repos/org/repo/issues/42/comments"
CHECKS_PATH = f"/repos/org/repo/commits/{FIRST_HEAD}/check-runs"
CHECK_URL = "https://github.com/org/repo/runs/3"
RUN_ID = 46859965472
RUN_URL = f"https://github.com/org/repo/actions/runs/{RUN_ID}"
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


def comment(number, body):
    return {"id": number, "body": body, "html_url": f"{URL}#issuecomment-{number}",
            "user": {"login": "bob", "type": "User"}}


def discussion_page(nodes):
    return {"totalCount": len(nodes), "pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": nodes}


def discussion_comments(stage):
    def node(number, body):
        return {"id": f"DC_{number}", "databaseId": number, "url": f"{DISCUSSION_URL}#discussioncomment-{number}",
                "author": {"login": "bob"}, "body": body}

    roots = [{**node(1, "existing"), "replies": discussion_page([])}]
    if stage != "empty":
        replies = []
        if stage != "root":
            body = "reply" if stage == "reply" else "edited reply"
            replies.append({**node(3, body), "replyTo": {"databaseId": 2}})
        if stage == "closed":
            replies.append({**node(4, "final reply"), "replyTo": {"databaseId": 2}})
        roots.append({**node(2, "root"), "replies": discussion_page(replies)})
    return discussion_page(roots)


class GitHub(TestHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.workflow_state = "active"
        self.poll_merged = False
        self.rerun_succeeded = False
        self.merged = False
        self.queue_state = None
        self.discussion_state = "empty"
        self.closed_observed = False
        self.requests = []
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self.serve_forever, daemon=True)

    def start(self):
        self.thread.start()
        return loopback_url(self)

    def complete_rerun(self):
        with self.lock:
            self.rerun_succeeded = True

    def merge(self):
        with self.lock:
            self.merged = True

    def set_workflow_state(self, state):
        with self.lock:
            self.workflow_state = state

    def set_queue_state(self, state):
        with self.lock:
            self.queue_state = state

    def set_discussion_state(self, state):
        with self.lock:
            self.discussion_state = state

    def count(self, path, **fields):
        with self.lock:
            return sum(request["path"].split("?")[0] == path and fields.items() <= request.items()
                       for request in self.requests)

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
        with self.server.lock:
            state = self.server.queue_state
            observed = {"path": self.path, "authorized": authorized}
            if "mergeQueueEntry" in query:
                observed["queue_state"] = state
            if "DiscussionState" in query or "DiscussionComments" in query:
                stage = self.server.discussion_state
                if "DiscussionState" in query:
                    self.server.closed_observed = stage == "closed"
                elif stage == "closed" and not self.server.closed_observed:
                    stage = "edited"
                observed.update(operation="DiscussionState" if "DiscussionState" in query else "DiscussionComments",
                                stage=stage)
            self.server.requests.append(observed)
        if not authorized:
            return self.reply(401, {})
        if self.path != "/graphql":
            return self.reply(400, {})
        if "operation" in observed:
            variables = {"owner": "org", "repo": "repo", "number": 434}
            discussion = {"id": "D_434", "number": 434, "url": DISCUSSION_URL}
            if observed["operation"] == "DiscussionState":
                discussion.update(closed=stage == "closed", locked=False, title="Question", body="Details",
                                  category={"name": "General"}, answer=None)
            else:
                variables["after"] = None
                discussion["comments"] = discussion_comments(stage)
            if request.get("variables") != variables:
                return self.reply(400, {})
            return self.reply(200, {"data": {"repository": {"discussion": discussion}}})
        if "PullRequestWorkflowRollup" in query:
            if request.get("variables") != {"owner": "org", "repo": "repo", "number": 42, "first": 100, "after": None}:
                return self.reply(400, {})
            contexts = {"totalCount": 1, "pageInfo": {"hasNextPage": False}, "nodes": [{
                "__typename": "CheckRun", "checkSuite": {"databaseId": SUITE_ID, "workflowRun": {"databaseId": RUN_ID}},
            }]}
            pull = {"number": 42, "headRefOid": FIRST_HEAD,
                    "statusCheckRollup": {"commit": {"oid": FIRST_HEAD}, "contexts": contexts}}
            return self.reply(200, {"data": {"repository": {"pullRequest": pull}}})
        if "mergeQueueEntry" not in query or request.get("variables") != {"owner": "org", "repo": "repo", "number": 42}:
            return self.reply(400, {})
        if state == "rate_limited":
            return self.reply(429, {}, retry_after="120")
        if state == "forbidden":
            return self.reply(403, {})
        entry = None if state is None else {"id": QUEUE_ID, "state": state}
        self.reply(200, {"data": {"repository": {"pullRequest": {
            "headRefOid": FIRST_HEAD, "baseRefOid": BASE_SHA, "baseRefName": "main", "mergeQueueEntry": entry,
        }}}})

    @staticmethod
    def workflow_run(attempt, conclusion):
        return {"id": RUN_ID, "name": "CI", "html_url": RUN_URL, "event": "pull_request", "created_at": "2026-11-11T12:00:00Z",
                "repository": WORKFLOW_BASE["repo"], "head_repository": WORKFLOW_HEAD["repo"],
                "head_branch": WORKFLOW_HEAD["ref"], "head_sha": FIRST_HEAD,
                "check_suite_id": SUITE_ID, "pull_requests": [],
                "run_attempt": attempt, "status": "completed" if conclusion else "in_progress",
                "conclusion": conclusion}

    def do_GET(self):
        path = self.path.split("?")[0]
        with self.server.lock:
            head = FIRST_HEAD
            if path == PULL_PATH:
                self.server.poll_merged = self.server.merged
            merged = self.server.poll_merged
            workflow = "terminal" if merged else self.server.workflow_state
            discussion = self.server.discussion_state
            rerun_succeeded = self.server.rerun_succeeded or merged
            request = {"path": self.path, "authorized": self.headers.get("Authorization") == f"Bearer {TOKEN}"}
            if path == COMMENTS_PATH:
                request.update(discussion=discussion, continuation=self.path.endswith("&page=2"))
            if path == PULL_PATH:
                request["merged"] = merged
            if path in (RUNS_PATH, EXACT_ATTEMPT_PATH):
                request.update(workflow_state=workflow, merged=merged)
            self.server.requests.append(request)
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            status, body = 401, {}
        elif path == "/user":
            status, body = 200, {"login": "alice"}
        elif path == PULL_PATH:
            status, body = 200, {"state": "closed" if merged else "open", "draft": False,
                                 "merged_at": "2026-11-30T00:00:00Z" if merged else None,
                                 "number": 42, "head": WORKFLOW_HEAD, "base": WORKFLOW_BASE,
                                 "requested_reviewers": [], "requested_teams": []}
        elif path == COMMENTS_PATH:
            if self.path.endswith("&page=1"):
                link = None if discussion == "empty" else f'<https://api.github.com{path}?per_page=100&page=2>; rel="next"'
                return self.reply(200, [comment(1, "final edit" if merged else "baseline")], link=link)
            if discussion == "hidden":
                return self.reply(403, {})
            status, body = 200, [{**comment(COMMENT_ID, discussion), "body_html": PRIVATE}]
        elif path == "/repos/org/repo/check-runs/3":
            status, body = 200, {"id": 3, "name": "build", "head_sha": head, "html_url": CHECK_URL,
                                 "status": "completed", "conclusion": "success"}
        elif path == CHECKS_PATH:
            runs = [{"id": id_, "head_sha": head, "name": "build", "app": {"id": 1},
                     "html_url": f"https://github.com/org/repo/runs/{id_}",
                     "status": "completed", "conclusion": conclusion}
                    for id_, conclusion in [(1, "failure"), (2, "failure"), *([(3, "success")] if rerun_succeeded else [])]]
            status, body = 200, {"total_count": len(runs), "check_runs": runs}
        elif path == f"/repos/org/repo/commits/{head}/status":
            status, body = 200, {"sha": head, "state": "pending", "total_count": 0, "statuses": []}
        elif path == RUNS_PATH:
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

    def reply(self, status, body, *, retry_after=None, link=None):
        encoded = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        if link:
            self.send_header("Link", link)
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


CHECK = {"event": "check_run", "action": "completed", "check_run": {
    "id": 3, "name": "build", "head_sha": FIRST_HEAD, "html_url": CHECK_URL,
    "status": "completed", "conclusion": "success",
}}
PULL = {"number": 42, "draft": False, "merged": False, "head": {"sha": FIRST_HEAD}}
TERMINAL = {"outcome": "completed", "reason": "target_terminal"}


def watch_arguments(mode):
    if mode == "describe":
        return {"describe": {"target": "pull_request", "event": "check_run"}}
    if mode == "check":
        return {"url": CHECK_URL, "account": "alice",
                "only": [{"event": "check_run", "match": {"check_run": {"conclusion": "failure"}}}]}
    if mode == "standalone":
        return {"url": DISCUSSION_URL, "account": "alice"}
    events = {"queue": ["pull_request"], "discussion": ["issue_comment"],
              "workflow": ["check_run", "workflow_run"]}.get(mode, ["check_run"])
    url = f"https://github.com/org/repo/commit/{FIRST_HEAD}" if mode == "restart" else URL
    return {"url": url, "account": "alice", "only": events}


def prove_watch(state, mode):
    case = pathlib.Path(state) / f"watch-{mode}"
    case.mkdir(mode=0o700)
    workspace = case / "workspace"
    workspace.mkdir()
    home = case / "home"
    home.mkdir()
    gh = install_gh(case / "bin", ["alice", "bob"])
    store = case / "store"
    github = GitHub()
    arguments = json.dumps(watch_arguments(mode))
    provider = fixture.SuccessEndpoint([
        fixture.sse_tool_calls("watch-call", [("watch_github", "watch", arguments)]),
        fixture.sse_answer("continued", "continued-r", "continued-m", "watch started")[0],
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
        host = fixture.start_host(store, provider_url, "--test-github-api-origin", api, call_ceiling=2)
        diagnostics = HostDiagnostics(host)
        session = fixture.command(
            "session", "configure", "--store", store, "--key", "configure", "--record", case / "configure.json",
            "--workspace", workspace, "--connection", "codex", "--model", "gpt-6.2-sol", "--tools", "watch_github",
            "--permission-mode", "ask",
        )["context"]["session"]
        fixture.message(case, store, "message", session, "Watch GitHub")
        action = wait(lambda: action_for(store, session), "watch awaiting approval")["action"]
        assert fixture.read_action(store, session, action, "arguments") == arguments.encode()
        allow(case, store, "allow", session, action)
        if mode in ("describe", "check"):
            wait(lambda: fixture.completed_observation(store, "message"), "foreground result")
            outputs = [item["output"] for item in json.loads(provider.requests[-1])["input"]
                       if item.get("type") == "function_call_output"]
            result, = map(json.loads, outputs)
            if mode == "describe":
                assert not gh_calls(gh) and not github.requests
                assert result["event"] == "check_run", result
                fields = {field["path"]: field for field in result["fields"]}
                assert "success" in fields["check_run.conclusion"]["values"], result
            else:
                assert result == {**CHECK, **TERMINAL}, result
                assert github.count("/repos/org/repo/check-runs/3", authorized=True) == 1
            return {"mode": mode, "action": action}
        if mode == "queue":
            wait(lambda: github.count("/graphql", queue_state=None) >= 2, "queue baseline")
        elif mode == "discussion":
            wait(lambda: github.count(COMMENTS_PATH) >= 2, "discussion baseline")
        elif mode == "standalone":
            for operation in ("DiscussionState", "DiscussionComments"):
                wait(lambda: github.count("/graphql", operation=operation, stage="empty") >= 2, operation + " baseline")
        elif mode == "workflow":
            wait(lambda: github.count(RUNS_PATH) >= 2, "workflow baseline")
        else:
            wait(lambda: github.count(CHECKS_PATH) >= 2, "checks baseline")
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

        terminal = f"[Rui: background Action {action} reached its final Resolution. The result follows.]\n"
        envelopes = [f"[Rui: background Action {action} published value {i}. The value follows.]\n"
                     for i in range(1, 7)]
        with provider.lock:
            provider.responses_by_input = {
                envelope: fixture.sse_answer(f"event-{i}", f"event-r-{i}", f"event-m-{i}", "event received")[0]
                for i, envelope in enumerate(envelopes)
            }
            provider.responses_by_input[terminal] = fixture.sse_answer("end", "end-r", "end-m", "watch result received")[0]
            provider.responses_by_input["Continue after the watch"] = fixture.sse_answer(
                "barrier", "barrier-r", "barrier-m", "barrier complete")[0]

        expected = []

        def receive(payload):
            expected.append(payload)
            number = len(expected)
            key = f"rui.core/action-value/{action}/{number}"
            wait(lambda: fixture.completed_observation(store, key), f"{mode} event {number}")
            envelope = envelopes[number - 1]
            value = json.loads(watch_deliveries(provider, [envelope])[envelope])
            if payload["event"] == "watch.degraded":
                assert isinstance(value["retry_at"], int), value
                payload["retry_at"] = value["retry_at"]
            assert value == payload, value

        def gap(source, set_state, unavailable, restored):
            set_state(unavailable)
            receive({"event": "watch.degraded", "source": source, "reason": "AccessDenied", "consecutive_failures": 1})
            set_state(restored)
            receive({"event": "watch.recovered", "source": source})

        if mode == "workflow":
            gap("workflow_run", github.set_workflow_state, "denied", "active")
            assert github.count("/graphql") and github.count("/repos/org/repo/pulls"), github.requests
            expected.append(CHECK)
            for attempt, conclusion in ((1, "failure"), (2, "success")):
                expected.append({"event": "workflow_run", "action": "completed", "workflow_run": {
                    "id": RUN_ID, "name": "CI", "head_sha": FIRST_HEAD, "head_branch": "topic", "html_url": RUN_URL,
                    "run_attempt": attempt, "status": "completed", "conclusion": conclusion,
                }})
        elif mode == "queue":
            for state, verb in (("QUEUED", "enqueued"), ("AWAITING_CHECKS", "edited"), (None, "dequeued")):
                github.set_queue_state(state)
                receive({"event": "pull_request", "action": verb,
                         "pull_request": {**PULL, "merge_queue": state.lower() if state else None}})
                if state == "QUEUED":
                    gap("merge_queue", github.set_queue_state, "forbidden", state)
            github.set_queue_state("rate_limited")
            wait(lambda: github.count("/graphql", queue_state="rate_limited"), "queue rate limit")
        elif mode == "discussion":
            for state, verb in (("added", "created"), ("edited", "edited"), ("empty", "deleted")):
                github.set_discussion_state(state)
                receive({"event": "issue_comment", "action": verb,
                         "comment": comment(COMMENT_ID, "edited" if verb == "deleted" else state)})
                if state == "added":
                    gap("issue_comment", github.set_discussion_state, "hidden", state)
                    assert github.count(COMMENTS_PATH, discussion="hidden", continuation=True)
            expected.append({"event": "issue_comment", "action": "edited", "comment": comment(1, "final edit")})
        elif mode == "standalone":
            def discussion_event(number, body, parent, verb="created"):
                return {"event": "discussion_comment", "action": verb, "comment": {
                    "id": number, "body": body, "parent_id": parent, "user": {"login": "bob"},
                    "html_url": f"{DISCUSSION_URL}#discussioncomment-{number}",
                }}

            github.set_discussion_state("root")
            receive(discussion_event(2, "root", None))
            github.set_discussion_state("reply")
            receive(discussion_event(3, "reply", 2))
            github.set_discussion_state("edited")
            receive(discussion_event(3, "edited reply", 2, "edited"))
            wait(lambda: github.count("/graphql", operation="DiscussionComments", stage="edited") >= 2,
                 "unchanged Discussion poll")
            expected.append(discussion_event(4, "final reply", 2))
        elif mode != "stop":
            github.complete_rerun()
            receive(CHECK)
            running = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
            assert running["state"] == "attempted" and running["final"] is None, running

        if mode in ("change", "queue", "discussion", "workflow", "standalone"):
            if mode == "standalone":
                github.set_discussion_state("closed")
                result = {**TERMINAL, "event": "discussion", "action": "closed", "discussion": {
                    "number": 434, "html_url": DISCUSSION_URL, "state": "closed", "locked": False,
                    "title": "Question", "body": "Details", "category": {"name": "General"}, "answer_html_url": None,
                }}
            else:
                github.merge()
                result = {**TERMINAL, "event": "pull_request", "action": "closed", "pull_request": {**PULL, "merged": True}}
            wait(lambda: fixture.completed_observation(store, final_key), "closure ends the watch")
            assert fixture.read_result(store, final_key) == b"watch result received"
            final = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
            assert final["state"] == "resolved" and final["final"]["code"] == "succeeded", final
            deliveries = watch_deliveries(provider, (*envelopes, terminal))
            assert list(deliveries) == [*envelopes[:len(expected)], terminal], deliveries
            values = [json.loads(item["text"]) for item in final["values"]["items"]]
            assert [json.loads(deliveries[key]) for key in list(deliveries)[:-1]] == values, deliveries
            if mode == "workflow":
                assert github.count(EXACT_ATTEMPT_PATH, workflow_state="terminal") == 1, github.requests
                assert CHECK in values[2:], values
                values.remove(CHECK)
                expected.remove(CHECK)
            if mode == "queue":
                assert github.count("/graphql", queue_state="rate_limited") == 1
            assert values == expected, values
            assert json.loads(deliveries[terminal]) == result, deliveries
            if mode == "standalone":
                assert all(r["path"] == "/user" or "operation" in r for r in github.requests), github.requests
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
            recovered = fixture.start_host(store, provider_url, "--test-github-api-origin", api, call_ceiling=2)
            wait(lambda: fixture.completed_observation(store, final_key), "Host loss wakes the model")
            final = fixture.command("action", "read", "--store", store, "--session", session, "--action", action)
            assert final["state"] == "resolved" and final["final"]["code"] == "indeterminate", final
            woken = json.loads(provider.requests[-1])
            message = [item for item in woken["input"] if item.get("role") == "user"][-1]["content"]
            assert "The Host stopped during this GitHub watch." in message[1]["text"], message
            assert [json.loads(value["text"]) for value in final["values"]["items"]] == [CHECK], final
            assert github.request_count() == before, "a recovered Host replayed the watch"
            assert len(gh_calls(gh)) == 1, gh_calls(gh)

        settled = github.request_count()
        calls_after = len(gh_calls(gh))
        fixture.message(case, store, "barrier", session, "Continue after the watch")
        wait(lambda: fixture.completed_observation(store, "barrier"), "post-settlement Turn")
        barrier_result = fixture.read_result(store, "barrier")
        assert barrier_result == b"barrier complete", (mode, barrier_result, len(provider.requests))
        wait(lambda: execution_custody_idle(store, session), "post-settlement cleanup")
        assert github.request_count() == settled and len(gh_calls(gh)) == calls_after
        visible = b"\n".join(provider.requests) + json.dumps(final).encode()
        assert TOKEN.encode() not in visible and b"rui-fixture-ambient-token" not in visible
        assert QUEUE_ID.encode() not in visible and PRIVATE.encode() not in visible
        with github.lock:
            assert all(request["authorized"] for request in github.requests), github.requests
        for path in store.rglob("*"):
            if path.is_file():
                data = path.read_bytes()
                assert TOKEN.encode() not in data and PRIVATE.encode() not in data, path
    finally:
        os.environ.clear()
        os.environ.update(saved)
        dispose_all(
            lambda: fixture.stop_host(recovered) if recovered is not None else None,
            lambda: dispose_owner_case(host, provider, thread),
            github.close,
        )
    return {"mode": mode, "action": action}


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


def prove_watches(state):
    modes = ("describe", "check", "change", "stop", "restart", "queue", "discussion", "workflow", "standalone")
    return [prove_watch(state, mode) for mode in modes]
