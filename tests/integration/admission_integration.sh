set -eu
if [ "${1:-}" = --entered ]; then
    shift
else
    exec python3 "$(dirname -- "$0")/host_process.py" exec sh "$0" --entered "$@"
fi

rui=$1
mode=${2:-full}
case "$mode" in
    full|artifact-smoke|fresh-defaults) ;;
    *) echo "unknown admission mode: $mode" >&2; exit 1 ;;
esac
root=$(pwd -P)
state=$(mktemp -d "${TMPDIR:-/tmp}/rui-admission.XXXXXX")
chmod 700 "$state"
state=$(PYTHONPATH="$root/tests/integration" python3 -c 'import sys; from host_process import canonical_fixture_root; print(canonical_fixture_root(sys.argv[1]))' "$state")
store="$state/store"
records="$state/records"
mkdir -m 700 "$records"
session_id() {
    python3 -c 'import json, sys; reply=json.load(sys.stdin); identity=reply["answer"]["session"]; assert reply["answer"]["status"] == "accepted", reply; assert len(identity) == 6 and all(c in "0123456789abcdefghjkmnpqrstvwxyz" for c in identity), reply; assert reply["context"]["session"] == identity, reply; print(identity)'
}
session_refs() {
    "$rui" session list --store "$store" --all | python3 -c 'import json, sys; print(json.dumps(sorted(row["reference"] for row in json.load(sys.stdin)["sessions"])))'
}

ready_socket() {
    PYTHONPATH="$root/tests/integration" python3 - "$1" <<'PY'
import sys
from host_process import readiness_fields
with open(sys.argv[1]) as ready:
    print(readiness_fields(ready.readline())["socket"])
PY
}

wire_configure() {
    PYTHONPATH="$root/tests/integration" python3 - "$rui" "$store" "$ready" "$@" <<'PYWIRE'
import json, pathlib, socket, subprocess, sys
import os_semantics
from host_process import WIRE_VERSION, readiness_fields
from product_defaults import compaction_trigger
binary, store, ready, key, record, encoded, *drop = sys.argv[1:]
values = json.loads(encoded)
fields = {'workspace': 'workspace', 'connection': 'connection', 'model': 'model', 'instructions': 'instructions', 'tools': 'tools', 'permission_mode': 'permissionMode', 'output_schema': 'outputSchema'}
configuration = {spec: values[name] for name, spec in fields.items() if name in values}
# Complete creation before exercising domain rejections.
configuration.setdefault('tools', [])
configuration.setdefault('permissionMode', 'bypass')
configuration['compactAt'] = compaction_trigger('codex', None)
configuration['effort'] = None
body = json.dumps({'version': WIRE_VERSION, 'kind': 'configure', 'store': store,
                   'key': key, 'session': '', 'configuration': configuration}, separators=(',', ':')).encode()
with pathlib.Path(record).open('xb') as captured:
    captured.write(body)
pathlib.Path(record).chmod(0o600)
# Every capture publishes its private routing companion beside the request.
with pathlib.Path(record + '.routing').open('xb') as route:
    route.write(json.dumps({'format': 1, 'host_directory': store, 'runtime_hint': ''}).encode())
pathlib.Path(record + '.routing').chmod(0o600)
if not drop:
    sys.exit(subprocess.run([binary, 'request', 'recover', '--store', store,
        '--record', record, '--kind', 'configure'], timeout=15).returncode)
assert drop == ['after-commit'], drop
socket_path = readiness_fields(pathlib.Path(ready).read_text())['socket']
with os_semantics.unix_stream() as client:
    client.settimeout(15)
    client.connect(socket_path)
    client.sendall(('POST /v1/configure HTTP/1.1\r\nHost: local\r\nContent-Type: application/json\r\n'
        f'Content-Length: {len(body)}\r\nX-Rui-Wire-Version: {WIRE_VERSION}\r\n'
        'X-Rui-Test-Drop-Reply: after-commit\r\n\r\n').encode() + body)
    assert not client.recv(16384), 'lost rejection unexpectedly delivered a reply'
PYWIRE
}
ready="$state/ready"
server_log="$state/server.log"
host_pid=
extra_pid=
client_pid=

cleanup() {
    result=$?
    if [ -n "$host_pid" ]; then
        kill -9 "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    if [ -n "$extra_pid" ]; then
        kill -9 "$extra_pid" 2>/dev/null || true
        wait "$extra_pid" 2>/dev/null || true
    fi
    if [ -n "$client_pid" ]; then
        kill -9 "$client_pid" 2>/dev/null || true
        wait "$client_pid" 2>/dev/null || true
    fi
    if [ "$result" -eq 0 ]; then
        rm -rf "$state"
    else
        echo "retained admission failure state: $state" >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

start_host() {
    : >"$ready"
    : >"$server_log"
    "$rui" host serve --store "$store" --set 'providers={}' "$@" >"$ready" 2>"$server_log" &
    host_pid=$!
    attempts=0
    while ! grep -q '^ready ' "$ready"; do
        if ! kill -0 "$host_pid" 2>/dev/null; then
            cat "$server_log" >&2
            return 1
        fi
        attempts=$((attempts + 1))
        if [ "$attempts" -gt 500 ]; then
            echo "Host did not become ready" >&2
            return 1
        fi
        sleep 0.01
    done
}

stop_host() {
    kill -9 "$host_pid" 2>/dev/null || true
    wait "$host_pid" 2>/dev/null || true
    host_pid=
}

wait_host_failure() {
    attempts=0
    while kill -0 "$host_pid" 2>/dev/null; do
        case $(ps -o stat= -p "$host_pid" 2>/dev/null || true) in
            *Z*) break ;;
        esac
        attempts=$((attempts + 1))
        if [ "$attempts" -gt 500 ]; then
            echo "Host did not complete effect-aware shutdown" >&2
            return 1
        fi
        sleep 0.01
    done
    status=0
    wait "$host_pid" || status=$?
    if [ "$status" -ne 1 ]; then
        echo "expected effect-aware shutdown with exit 1, got $status" >&2
        return 1
    fi
    host_pid=
}

contains() {
    case "$1" in
        *"$2"*) ;;
        *) echo "missing expected text: $2" >&2; echo "$1" >&2; return 1 ;;
    esac
}

not_accepted() {
    status=0
    reply=$("$@") || status=$?
    if [ "$status" -ne 3 ]; then
        echo "expected a saved non-acceptance with exit 3, got $status: $*" >&2
        printf '%s\n' "$reply" >&2
        return 1
    fi
    printf '%s' "$reply"
}

require_test() {
    description=$1
    shift
    if test "$@"; then
        return 0
    else
        result=$?
        printf 'admission assertion failed: %s\n' "$description" >&2
        return "$result"
    fi
}

fresh_defaults_case() {
    created=$($rui session configure --store "$store" --record "$records/rejected-create.json" --key rejected-create --workspace "$root" --connection codex --model gpt-6-sol)
    contains "$created" '"status":"accepted"'
    rejected_session=$(printf '%s' "$created" | session_id)
    defaults=$($rui session inspect --store "$store" --session "$rejected_session")
    PYTHONPATH="$root/tests/integration" python3 -c 'import json, sys; from product_defaults import DEFAULTS; session = json.load(sys.stdin)["session"]; assert session["tools"] == DEFAULTS.tools.split(","); assert session["loaded_tools"] == DEFAULTS.tools.split(",")' <<EOF
$defaults
EOF
    contains "$defaults" '"permission_mode":"bypass"'
    contains "$defaults" '"instructions":{"type":"text","bytes":"0"'
    contains "$defaults" '"output_schema":null'
}

start_host

if [ "$mode" = fresh-defaults ]; then
    fresh_defaults_case
    echo 'admission fresh defaults: exact configured and loaded tool sets passed'
    exit 0
fi

capture_session=$(PYTHONPATH="$root/tests/integration" python3 - "$rui" "$store" "$records" "$root" <<'PYCAPTURE'
import json, pathlib, subprocess, sys, time
from host_process import close_stdin
binary, store, records, workspace = sys.argv[1:]
record = pathlib.Path(records) / 'capture-recovery.json'
args = [binary, 'session', 'configure', '--store', store, '--record', str(record),
        '--key', 'capture-recovery',
        '--workspace', workspace, '--connection', 'codex', '--model', 'gpt-6-sol', '--instructions', '-']
writer = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    writer.stdin.write(b'x' * 8192)
    writer.stdin.flush()
    temporary = record.with_name('.' + record.name + '.capture.tmp')
    deadline = time.monotonic() + 5
    while not temporary.exists() or temporary.stat().st_size == 0:
        if writer.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError('capture did not reach streamed temporary')
        time.sleep(.01)
    contender = subprocess.run(args, input=b'other', capture_output=True, timeout=5)
    assert contender.returncode == 1 and b'[internal_unexpected]' in contender.stderr
    assert not record.exists()
finally:
    writer.kill()
    writer.wait(timeout=5)
    close_stdin(writer)
assert temporary.exists()
recovered = subprocess.run(args, input=b'new capture', capture_output=True, timeout=10)
assert recovered.returncode == 0, recovered.stderr
assert json.loads(record.read_text())['configuration']['instructions'] == 'new capture'
assert not temporary.exists()
saved = record.read_bytes()
duplicate = subprocess.run(args, input=b'replacement', capture_output=True, timeout=5)
assert duplicate.returncode == 1 and b'[internal_unexpected]' in duplicate.stderr
assert record.read_bytes() == saved
assert record.with_name('.' + record.name + '.capture.lock').exists()
reply = json.loads(recovered.stdout)
identity = reply['answer']['session']
assert len(identity) == 6 and all(c in '0123456789abcdefghjkmnpqrstvwxyz' for c in identity), reply
assert reply['context']['session'] == identity, reply
print(identity)
PYCAPTURE
)

status=0
"$rui" host serve --store "$store" --set 'providers={}' >"$state/competing.out" 2>"$state/competing.err" || status=$?
if [ "$status" -ne 6 ]; then
    echo "expected competing Host failure with exit 6, got $status" >&2
    exit 1
fi
contains "$(cat "$state/competing.err")" "[store_locked]"

if [ "$mode" = artifact-smoke ]; then
    printf 'original message\n' >"$state/message.txt"
    if "$rui" session send --store "$store" --session "$capture_session" --record "$records/smoke-message.json" --key smoke-message --test-drop-reply after-commit <"$state/message.txt" >"$state/drop.out" 2>"$state/drop.err"; then
        echo "lost message reply unexpectedly completed" >&2
        exit 1
    fi
    printf 'replacement input\n' >"$state/message.txt"
    stop_host
    start_host
    replayed=$($rui request recover --store "$store" --record "$records/capture-recovery.json" --kind configure)
    contains "$replayed" '"status":"accepted"'
    contains "$replayed" '"replayed":true'
    require_test 'creation replay retains allocated ID' "$(printf '%s' "$replayed" | session_id)" = "$capture_session"
    replayed=$($rui request recover --store "$store" --record "$records/smoke-message.json" --kind message)
    python3 - "$replayed" <<'PYSMOKE'
import hashlib, json, sys
reply = json.loads(sys.argv[1])
assert reply['answer']['status'] == 'accepted', reply
assert reply['answer']['replayed'] is True, reply
assert reply['queue']['status'] == 'queued', reply
assert reply['queue']['admission'] == '1', reply
payload = b'original message\n'
domain = b'rui/content/v1'
digest = hashlib.sha256(len(domain).to_bytes(8, 'big') + domain + payload).hexdigest()
assert reply['input']['bytes'] == str(len(payload)), reply
assert reply['input']['sha256'] == digest, reply
PYSMOKE
    inspected=$($rui session inspect --store "$store" --session "$capture_session")
    contains "$inspected" '"pending_messages":"1"'
    stop_host
    echo 'admission artifact smoke passed: capture errors, Store lease, lost reply and restart replay'
    exit 0
fi

drain_store="$state/drain-store"
drain_ready="$state/drain-ready"
drain_error="$state/drain-error"
"$rui" host serve --store "$drain_store" --set 'providers={}' --fault shutdown-after-accept >"$drain_ready" 2>"$drain_error" &
extra_pid=$!
attempts=0
while ! grep -q '^ready ' "$drain_ready"; do
    if ! kill -0 "$extra_pid" 2>/dev/null; then
        cat "$drain_error" >&2
        exit 1
    fi
    attempts=$((attempts + 1))
    if [ "$attempts" -gt 500 ]; then
        echo "drain fixture Host did not become ready" >&2
        exit 1
    fi
    sleep 0.01
done
drain_socket=$(ready_socket "$drain_ready")
PYTHONPATH="$root/tests/integration" python3 - "$rui" "$drain_socket" "$drain_store" "$root" "$state" <<'PY'
import json, os, pathlib, socket, subprocess, sys, time
import os_semantics
from host_process import WIRE_VERSION, is_peer_disconnect, preserve_failure_metadata, stop_process
from product_defaults import compaction_trigger
rui, socket_path, store, workspace, state = sys.argv[1:]
state = pathlib.Path(state)
body = json.dumps({
    "version": WIRE_VERSION,
    "kind": "configure",
    "store": os.path.realpath(store),
    "key": "draining-request",
    "session": "",
    "configuration": {
        "workspace": workspace, "connection": "codex", "model": "gpt-6-sol", "tools": ["bash"],
        "permissionMode": "bypass", "compactAt": compaction_trigger("codex", "gpt-6-sol"), "effort": "medium",
    },
}, separators=(",", ":")).encode()
client = os_semantics.unix_stream()
client.settimeout(3)
client.connect(socket_path)
header = (
    "POST /v1/configure HTTP/1.1\r\n"
    "Host: local\r\n"
    "Content-Type: application/json\r\n"
    f"Content-Length: {len(body)}\r\n"
    f"X-Rui-Wire-Version: {WIRE_VERSION}\r\n\r\n"
).encode()
response = bytearray()
try:
    try:
        client.sendall(header + body)
        while chunk := client.recv(4096):
            response.extend(chunk)
            assert len(response) <= 16384, "drain response exceeded fixture bound"
    except OSError as error:
        if not is_peer_disconnect(error):
            raise
        # Intake shutdown may win before or after the first upload byte.
    (state / "drain-response.bin").write_bytes(response)
    assert b'"status":"accepted"' not in response, response
finally:
    if sys.exc_info()[0] is not None:
        preserve_failure_metadata(state / "drain-failure.json", lambda: {
            "response_bytes": len(response)})
    client.close()
PY
drain_pid=$extra_pid
extra_pid=$host_pid
host_pid=$drain_pid
wait_host_failure
host_pid=$extra_pid
extra_pid=
contains "$(cat "$drain_error")" "[internal_unexpected]"
PYTHONPATH="$root/tests/integration" python3 - "$rui" "$drain_store" <<'PY'
import pathlib, sys
import model_fixture as fixture
fixture.RUI = pathlib.Path(sys.argv[1])
store = pathlib.Path(sys.argv[2])
host = fixture.start_host(store, None)
try:
    assert fixture.observe(store, "draining-request") == {"status": "absent"}
finally:
    fixture.stop_host(host)
PY

stop_host
python3 - "$rui" "$store" <<'PY'
import json, pathlib, select, socket, sys, time
sys.path.insert(0, "tests/integration")
import control_fixture as control
import os_semantics
from host_process import WIRE_VERSION, HostDiagnostics, PeerCensus, dispose_all, stop_process

store = pathlib.Path(sys.argv[2])
host, fields = control.start_host(store, observations="control_peers")
peers = PeerCensus(HostDiagnostics(host))
socket_path = fields["socket"]
ordinary = []
classification = []
try:
    for _ in range(100):
        ordinary.append(peers.open("configure", lambda: control.open_partial(
            socket_path, "/v1/configure"), timeout=3))
    for _ in range(3):
        client = os_semantics.unix_stream()
        client.settimeout(3)
        classification.append(client)
        client.connect(socket_path)
    head, body = peers.release_place("classification", lambda: control.raw_request(
        socket_path, "/v1/control/stop", b""), timeout=5)
    assert head.startswith(b"HTTP/1.1 501 "), (head, body)
    control.assert_intake_progress(socket_path, store, peers)
    peers.held(peers.borrowers.values())
    ready, _, _ = select.select(classification + ordinary, [], [], 0)
    assert not ready, "incomplete exchange was displaced by concurrent intake"
    for client in classification:
        peers.release_place("classification", client.close)
    classification.clear()
    peers.close(ordinary, time.monotonic() + 3)
    ordinary.clear()

    # Prove the usable-looking partial key reached ingress after retirement;
    # absence after restart alone would also pass if this request were refused.
    body = json.dumps({"version":WIRE_VERSION,"kind":"configure","store":str(store),"key":"partial-key"}, separators=(",", ":")).encode()
    # A closed object is already invalid without the required Session fields.
    # Leave the next field unfinished so the streaming parser must await input.
    body = body[:-1] + b","
    def partial():
        client = os_semantics.unix_stream()
        try:
            client.settimeout(3)
            client.connect(socket_path)
            client.sendall((("POST /v1/configure HTTP/1.1\r\nHost: local\r\nContent-Type: application/json\r\nContent-Length: %d\r\nX-Rui-Wire-Version: " + WIRE_VERSION + "\r\n\r\n") % (len(body) + 50)).encode() + body)
            return client
        except BaseException:
            client.close()
            raise
    ordinary.append(peers.open("configure", partial, timeout=3))
    peers.close(ordinary, time.monotonic() + 3)
    ordinary.clear()
    stop_process(host)
    peers.finish(time.monotonic())
finally:
    dispose_all(*(client.close for client in classification + ordinary), lambda: stop_process(host))
PY
start_host
partial=$($rui request inspect --store "$store" --key partial-key)
contains "$partial" '"status":"absent"'

printf 'hello' >"$state/message.txt"
known_refs=$(session_refs)
unknown_id=$(python3 -c 'import json, sys; known=json.loads(sys.argv[1]); print(next(f"{i:06d}" for i in range(len(known)+1) if f"{i:06d}" not in known))' "$known_refs")
if "$rui" session send --store "$store" --session "$unknown_id" --record "$records/unknown-message.json" --key msg-unknown --test-drop-reply after-commit <"$state/message.txt" >"$state/drop.out" 2>"$state/drop.err"; then
    echo "lost unknown-Session rejection unexpectedly produced a complete reply" >&2
    exit 1
fi
unknown_session=$($rui session inspect --store "$store" --session "$unknown_id")
contains "$unknown_session" '"session":null'
require_test 'unknown Message creates no Session' "$(session_refs)" = "$known_refs"
unknown_configure=$(not_accepted "$rui" session configure --store "$store" --record "$records/unknown-configure.json" --key unknown-configure --session "$unknown_id" --workspace "$root" --connection codex --model gpt-6-sol)
contains "$unknown_configure" '"code":"unknown_session"'
require_test 'unknown Configure creates no Session' "$(session_refs)" = "$known_refs"
unknown_created=$($rui session configure --store "$store" --record "$records/unknown-created.json" --key unknown-created --workspace "$root" --connection codex --model gpt-6-sol)
contains "$unknown_created" '"status":"accepted"'
other_session=$(printf '%s' "$unknown_created" | session_id)
stop_host
start_host
unknown=$(not_accepted "$rui" request recover --store "$store" --record "$records/unknown-message.json" --kind message)
contains "$unknown" '"status":"rejected"'
contains "$unknown" '"replayed":true'
contains "$unknown" '"code":"unknown_session"'
contains "$unknown" '"bytes":"5"'
unknown_after_creation=$($rui session inspect --store "$store" --session "$other_session")
contains "$unknown_after_creation" '"pending_messages":"0"'
unknown_configure_replay=$(not_accepted "$rui" request recover --store "$store" --record "$records/unknown-configure.json" --kind configure)
contains "$unknown_configure_replay" '"code":"unknown_session"'
contains "$unknown_configure_replay" '"replayed":true'

before_incomplete=$(session_refs)
incomplete_configuration=$(python3 -c 'import json, sys; print(json.dumps({"workspace": sys.argv[1], "connection": "codex", "model": ""}))' "$root")
wire_configure incomplete-key "$records/incomplete.json" "$incomplete_configuration" after-commit >"$state/drop.out" 2>"$state/drop.err"
require_test 'rejected creation creates no Session' "$(session_refs)" = "$before_incomplete"
fresh_defaults_case
rejected=$(not_accepted "$rui" request recover --store "$store" --record "$records/incomplete.json" --kind configure)
contains "$rejected" '"status":"rejected"'
contains "$rejected" '"replayed":true'
contains "$rejected" '"code":"invalid_model"'

before_provider=$(session_refs)
printf 'rejected instructions' >"$state/rejected-instructions.txt"
printf '{"type":"object"}' >"$state/rejected-schema.json"
unknown_configuration=$(python3 - "$root" "$state/rejected-instructions.txt" "$state/rejected-schema.json" <<'PY'
import json, pathlib, sys
print(json.dumps({'workspace': sys.argv[1], 'connection': 'anthropic', 'model': 'gpt-6-sol',
    'instructions': pathlib.Path(sys.argv[2]).read_text(), 'output_schema': json.loads(pathlib.Path(sys.argv[3]).read_text()), 'tools': []}))
PY
)
unknown_provider=$(not_accepted wire_configure unknown-provider "$records/unknown-provider.json" "$unknown_configuration")
contains "$unknown_provider" '"code":"connection_unserved"'
require_test 'rejected providers create no Session' "$(session_refs)" = "$before_provider"
require_test 'rejected provider releases all request scratch' -z "$(find "$store/scratch" -name 'request-*.tmp' -print)"

PYTHONPATH="$root/tests/integration" python3 - "$rui" "$store" "$records" "$root" <<'PYCOMPACTION'
import json
import pathlib
import subprocess
import sys
from product_defaults import compaction_trigger, trigger_differs_model

binary, store, records, workspace = sys.argv[1:]
model = trigger_differs_model("codex", "openai")
old = str(compaction_trigger("codex", model))
new = str(compaction_trigger("openai", model))

def command(*args):
    result = subprocess.run([binary, *args], capture_output=True, text=True, check=True)
    return json.loads(result.stdout)

def configure(key, *args):
    return command("session", "configure", "--store", store, "--record", str(pathlib.Path(records) / (key + ".json")), "--key", key, *args)

def saved(session):
    return command("session", "inspect", "--store", store, "--session", session)["session"]

for name, choice in (("default", None), ("equal", old), ("different", "12345")):
    args = [] if choice is None else ["--compaction-trigger", choice]
    created = configure("switch-" + name, "--workspace", workspace, "--connection", "codex", "--model", model, "--tools", "none", *args)
    session = created["answer"]["session"]
    assert saved(session)["compaction_trigger"] == (choice or old)
    moved = configure("move-" + name, "--session", session, "--connection", "openai")
    assert moved["answer"]["status"] == "accepted", moved
    assert saved(session)["compaction_trigger"] == (new if choice is None else choice)
    replay = command("request", "recover", "--store", store, "--record", str(pathlib.Path(records) / ("move-" + name + ".json")), "--kind", "configure")
    assert replay["answer"]["replayed"]
    assert saved(session)["compaction_trigger"] == (new if choice is None else choice)
    configure("reset-" + name, "--session", session, "--compaction-trigger", "default")
    assert saved(session)["compaction_trigger"] == new
    configure("return-" + name, "--session", session, "--connection", "codex")
    assert saved(session)["compaction_trigger"] == old
    if choice is None:
        switched = configure("switch-version", "--session", session, "--connection", "chatgpt")
        assert switched["answer"]["status"] == "accepted", switched
        assert saved(session)["connection"] == "chatgpt"
        assert saved(session)["compaction_trigger"] == str(compaction_trigger("chatgpt", model))
        archived = command("session", "archive", "--store", store, "--record", str(pathlib.Path(records) / "compact-archive.json"), "--key", "compact-archive", "--session", session)
        assert archived["answer"]["status"] == "accepted", archived
        configure("archived-move", "--session", session, "--connection", "openai")
        inspected = command("session", "inspect", "--store", store, "--session", session)
        assert inspected["archive_state"] == "archived", inspected
        assert inspected["session"]["compaction_trigger"] == new, inspected

for provider in ("codex", "chatgpt"):
    for start, target in (("gpt-6.3-astra", "gpt-6.1-sol"), ("gpt-6.1-terra", "gpt-6-sol")):
        before = str(compaction_trigger(provider, start))
        after = str(compaction_trigger(provider, target))
        assert before != after
        for explicit in (False, True):
            key = f"plan-{provider}-{start}-{explicit}"
            args = ["--compaction-trigger", before] if explicit else []
            created = configure(key, "--workspace", workspace, "--connection", provider, "--model", start, "--tools", "none", *args)
            session = created["answer"]["session"]
            assert saved(session)["compaction_trigger"] == before
            configure(key + "-move", "--session", session, "--model", target)
            moved = saved(session)
            assert moved["model"] == target and moved["compaction_trigger"] == (before if explicit else after), moved
            configure(key + "-reset", "--session", session, "--compaction-trigger", "default")
            assert saved(session)["compaction_trigger"] == after
            configure(key + "-return", "--session", session, "--model", start)
            assert saved(session)["compaction_trigger"] == before

model_created = configure("model-different-default", "--workspace", workspace, "--connection", "openai", "--model", "gpt-6.1-sol", "--tools", "none")
model_session = model_created["answer"]["session"]
model_old = str(compaction_trigger("openai", "gpt-6.1-sol"))
assert model_old != new
assert saved(model_session)["compaction_trigger"] == model_old
configure("model-different-update", "--session", model_session, "--model", model)
model_after = saved(model_session)
assert model_after["model"] == model
assert model_after["compaction_trigger"] == model_old
PYCOMPACTION

binding=$($rui session configure --store "$store" --record "$records/binding.json" --key binding --workspace "$root" --connection codex --model gpt-6-sol)
contains "$binding" '"revision":"1"'
binding_session=$(printf '%s' "$binding" | session_id)
equal_binding=$($rui session configure --store "$store" --record "$records/equal-binding.json" --key equal-binding --session "$binding_session" --connection codex --model gpt-6-sol --tools none)
contains "$equal_binding" '"revision":"2"'
omitted_binding=$($rui session configure --store "$store" --record "$records/omitted-binding.json" --key omitted-binding --session "$binding_session" --permission-mode bypass)
contains "$omitted_binding" '"revision":"3"'
mixed_model=$("$rui" session configure --store "$store" --record "$records/mixed-model.json" --key mixed-model --session "$binding_session" --model gpt-6.1-sol --tools bash --permission-mode ask)
contains "$mixed_model" '"revision":"4"'
binding_current=$($rui session inspect --store "$store" --session "$binding_session" --profile current)
contains "$binding_current" '"connection":"codex"'
contains "$binding_current" '"model":"gpt-6.1-sol"'
contains "$binding_current" '"revision":"4"'
contains "$binding_current" '"tools":["bash"]'
contains "$binding_current" '"permission_mode":"ask"'
stop_host
start_host
unknown_replay=$(not_accepted "$rui" request recover --store "$store" --record "$records/unknown-provider.json" --kind configure)
contains "$unknown_replay" '"code":"connection_unserved"'
contains "$unknown_replay" '"replayed":true'
binding_full=$($rui session inspect --store "$store" --session "$binding_session" --profile full)
contains "$binding_full" '"connection":"codex"'
contains "$binding_full" '"model":"gpt-6.1-sol"'
contains "$binding_full" '"revision":"4"'
printf '%s' "$binding_full" | python3 -c 'import json,sys; rows=json.load(sys.stdin)["full"]["session_revisions"]; assert len(rows)==4; assert all(r["connection"]=="codex" for r in rows); assert [r["model"] for r in rows]==["gpt-6-sol"]*3+["gpt-6.1-sol"]'
restarted_model=$("$rui" session configure --store "$store" --record "$records/restarted-model.json" --key restarted-model --session "$binding_session" --model gpt-6-sol --tools bash)
contains "$restarted_model" '"revision":"5"'
binding_rechecked=$($rui session inspect --store "$store" --session "$binding_session" --profile current)
contains "$binding_rechecked" '"revision":"5"'
contains "$binding_rechecked" '"tools":["bash"]'

printf 'initial instructions\n' >"$state/instructions.txt"
printf '{"type":"object"}\n' >"$state/schema.json"
if "$rui" session configure --store "$store" --record "$records/first.json" --key first-key --workspace "$root" --connection codex --model gpt-6-sol --instructions - --output-schema "$state/schema.json" --test-drop-reply after-commit <"$state/instructions.txt" >"$state/drop.out" 2>"$state/drop.err"; then
    echo "lost acceptance unexpectedly produced a complete reply" >&2
    exit 1
fi
first_recovery=$($rui request recover --store "$store" --record "$records/first.json" --kind configure)
contains "$first_recovery" '"replayed":true'
main_session=$(printf '%s' "$first_recovery" | session_id)
updated=$($rui session configure --store "$store" --record "$records/update.json" --key update-key --session "$main_session" --tools none --permission-mode bypass)
contains "$updated" '"revision":"2"'
preserved=$($rui session inspect --store "$store" --session "$main_session")
contains "$preserved" '"bytes":"21"'
case "$preserved" in
    *'"output_schema":{"type":"text","bytes":'*) ;;
    *) echo "sparse update cleared output schema" >&2; exit 1 ;;
esac
printf 'mutated after durable capture\n' >"$state/instructions.txt"
: >"$state/empty.txt"
cleared=$($rui session configure --store "$store" --record "$records/clear.json" --key clear-key --session "$main_session" --instructions - --text-output <"$state/empty.txt")
contains "$cleared" '"revision":"3"'
stop_host
start_host

replayed=$($rui request recover --store "$store" --record "$records/first.json" --kind configure)
contains "$replayed" '"status":"accepted"'
contains "$replayed" '"replayed":true'
contains "$replayed" '"revision":"1"'
require_test 'lost creation replay retains allocated ID' "$(printf '%s' "$replayed" | session_id)" = "$main_session"
current=$($rui session inspect --store "$store" --session "$main_session")
contains "$current" '"connection":"codex"'
contains "$current" '"model":"gpt-6-sol"'
contains "$current" '"revision":"3"'
contains "$current" '"tools":[]'
contains "$current" '"permission_mode":"bypass"'
contains "$current" '"instructions":{"type":"text","bytes":"0"'
contains "$current" '"output_schema":null'

changed=$(not_accepted "$rui" session configure --store "$store" --record "$records/changed.json" --key first-key --workspace "$root" --connection codex --model gpt-6-astra)
contains "$changed" '"status":"conflict"'
retargeted=$(not_accepted "$rui" session configure --store "$store" --record "$records/retargeted.json" --key first-key --session "$rejected_session" --workspace "$root" --connection codex --model gpt-6-sol)
contains "$retargeted" '"status":"conflict"'
changed_kind=$(not_accepted "$rui" session send --store "$store" --session "$main_session" --record "$records/changed-kind.json" --key first-key <"$state/message.txt")
contains "$changed_kind" '"status":"conflict"'

if "$rui" session configure --store "$store" --record "$records/before.json" --key before-key --workspace "$root" --connection codex --model gpt-6-sol --test-drop-reply before-admission >"$state/drop.out" 2>"$state/drop.err"; then
    echo "pre-admission disconnect unexpectedly produced a complete reply" >&2
    exit 1
fi
before_observation=$($rui request inspect --store "$store" --key before-key)
contains "$before_observation" '"status":"absent"'
stop_host
start_host
before_retry=$($rui request recover --store "$store" --record "$records/before.json" --kind configure)
contains "$before_retry" '"status":"accepted"'
contains "$before_retry" '"replayed":false'
before_session=$(printf '%s' "$before_retry" | session_id)

socket=$(ready_socket "$ready")
PYTHONPATH="$root/tests/integration" python3 - "$socket" "$store" "$main_session" <<'PY'
import json, socket, sys
import os_semantics
from host_process import WIRE_VERSION
socket_path, store, session = sys.argv[1:]
body = json.dumps({
    "version": WIRE_VERSION,
    "kind": "message",
    "store": store,
    "key": "partial-message-key",
    "session": session,
    "text": {"state": "value", "value": "unterminated"},
}, separators=(",", ":")).encode()
client = os_semantics.unix_stream()
client.connect(socket_path)
client.sendall(
    ("POST /v1/message HTTP/1.1\r\n"
     "Host: local\r\n"
     "Content-Type: application/json\r\n"
     f"Content-Length: {len(body) + 20}\r\n"
     "X-Rui-Environment-Bytes: 0\r\n"
     f"X-Rui-Wire-Version: {WIRE_VERSION}\r\n\r\n").encode()
)
client.sendall(body)
client.close()
PY
stop_host
start_host
partial_message=$($rui request inspect --store "$store" --key partial-message-key)
contains "$partial_message" '"status":"absent"'
partial_session=$($rui session inspect --store "$store" --session "$main_session")
contains "$partial_session" '"pending_messages":"0"'

printf '{invalid' >"$state/invalid-schema.json"
status=0
"$rui" session configure --store "$store" --record "$records/schema.json" --key schema-key --session "$main_session" --output-schema "$state/invalid-schema.json" >"$state/schema.out" 2>"$state/schema.err" || status=$?
require_test 'malformed schema is a caller refusal' "$status" -eq 2
contains "$(cat "$state/schema.err")" '[invalid_output_schema]'
require_test 'malformed schema publishes no capture' ! -e "$records/schema.json"
require_test 'malformed schema admits no command' "$("$rui" request inspect --store "$store" --key schema-key | python3 -c 'import json,sys; print(json.load(sys.stdin)["observation"]["status"])')" = absent
printf 'original message with "quotes", slash \\, newline\nand emoji 🙂\n' >"$state/message-source.txt"
if "$rui" session send --store "$store" --session "$main_session" --record "$records/known-message.json" --key msg-known --test-drop-reply after-commit <"$state/message-source.txt" >"$state/drop.out" 2>"$state/drop.err"; then
    echo "lost message acceptance unexpectedly produced a complete reply" >&2
    exit 1
fi
printf 'mutated after caller capture' >"$state/message-source.txt"
mv "$state/message-source.txt" "$state/message-source-moved.txt"
stop_host
start_host
known_message=$($rui request recover --store "$store" --record "$records/known-message.json" --kind message)
contains "$known_message" '"status":"accepted"'
contains "$known_message" '"replayed":true'
contains "$known_message" '"admission":"1"'
contains "$known_message" '"status":"queued"'
known_observation=$($rui request inspect --store "$store" --key msg-known)
contains "$known_observation" '"kind":"message"'
contains "$known_observation" '"state":"queued"'
contains "$known_observation" '"type":"text"'
known_session=$($rui session inspect --store "$store" --session "$main_session")
contains "$known_session" '"pending_messages":"1"'

stdin_message=$(python3 -c 'import sys; sys.stdout.write("stdin🙂line\n" * 1000)' | "$rui" session send --store "$store" --session "$main_session" --record "$records/stdin-message.json" --key msg-stdin)
contains "$stdin_message" '"status":"accepted"'
contains "$stdin_message" '"admission":"2"'
stop_host
start_host
stdin_replay=$($rui request recover --store "$store" --record "$records/stdin-message.json" --kind message)
contains "$stdin_replay" '"replayed":true'
contains "$stdin_replay" '"admission":"2"'
python3 - "$stdin_replay" <<'PY'
import hashlib, json, sys
payload = ("stdin🙂line\n" * 1000).encode()
domain = b"rui/content/v1"
digest = hashlib.sha256(len(domain).to_bytes(8, "big") + domain + payload).hexdigest()
answer = json.loads(sys.argv[1])
if answer["input"]["bytes"] != str(len(payload)):
    raise SystemExit("stdin capture length differs from independent oracle")
if answer["input"]["sha256"] != digest:
    raise SystemExit("stdin capture digest differs from independent oracle")
PY
ordered_session=$($rui session inspect --store "$store" --session "$main_session")
contains "$ordered_session" '"pending_messages":"2"'

retargeted_message=$(not_accepted "$rui" session send --store "$store" --session "$rejected_session" --record "$records/message-retargeted.json" --key msg-known <"$state/message.txt")
contains "$retargeted_message" '"status":"conflict"'
changed_message=$(not_accepted "$rui" session send --store "$store" --session "$main_session" --record "$records/message-changed.json" --key msg-known <"$state/message.txt")
contains "$changed_message" '"status":"conflict"'
message_changed_kind=$(not_accepted "$rui" session configure --store "$store" --record "$records/message-changed-kind.json" --key msg-known --session "$main_session" --model gpt-6-sol)
contains "$message_changed_kind" '"status":"conflict"'
still_two=$($rui session inspect --store "$store" --session "$main_session")
contains "$still_two" '"pending_messages":"2"'

python3 - "$state/during-admission-message.txt" <<'PY'
import pathlib, sys
pathlib.Path(sys.argv[1]).write_bytes(b"d" * (512 * 1024))
PY
if "$rui" session send --store "$store" --session "$main_session" --record "$records/during-admission-message.json" --key msg-disconnected-during-admission --test-drop-reply during-admission <"$state/during-admission-message.txt" >"$state/drop.out" 2>"$state/drop.err"; then
    echo "during-admission disconnect unexpectedly produced a complete reply" >&2
    exit 1
fi
attempts=0
while :; do
    during_observation=$($rui request inspect --store "$store" --key msg-disconnected-during-admission)
    case "$during_observation" in
        *'"status":"accepted"'*) break ;;
    esac
    attempts=$((attempts + 1))
    if [ "$attempts" -gt 500 ]; then
        echo "complete disconnected message did not reach admission" >&2
        exit 1
    fi
    sleep 0.01
done
contains "$during_observation" '"state":"queued"'

for fault in content-acquire content-write content-seal; do
    key="msg-$fault"
    record="$records/$key.json"
    stop_host
    start_host --fault "$fault"
    if "$rui" session send --store "$store" --session "$main_session" --record "$record" --key "$key" <"$state/message.txt" >"$state/fault.out" 2>"$state/fault.err"; then
        echo "injected $fault unexpectedly admitted a message" >&2
        exit 1
    fi
    stop_host
    start_host
    absent=$($rui request inspect --store "$store" --key "$key")
    contains "$absent" '"status":"absent"'
    recovered=$($rui request recover --store "$store" --record "$record" --kind message)
    contains "$recovered" '"status":"accepted"'
    contains "$recovered" '"replayed":false'
done

for fault in content-read content-import before-commit; do
    key="msg-$fault"
    record="$records/$key.json"
    printf '%s unique canonical import bytes\n' "$key" >"$state/$key.txt"
    stop_host
    start_host --fault "$fault"
    if "$rui" session send --store "$store" --session "$main_session" --record "$record" --key "$key" <"$state/$key.txt" >"$state/fault.out" 2>"$state/fault.err"; then
        echo "injected $fault unexpectedly admitted a message" >&2
        exit 1
    fi
    contains "$(cat "$state/fault.out")" '"code":"canonical_store_failure"'
    wait_host_failure
    start_host
    absent=$($rui request inspect --store "$store" --key "$key")
    contains "$absent" '"status":"absent"'
    recovered=$($rui request recover --store "$store" --record "$record" --kind message)
    contains "$recovered" '"status":"accepted"'
    contains "$recovered" '"replayed":false'
done

stop_host
start_host --fault before-commit
if "$rui" session configure --store "$store" --record "$records/commit-fault.json" --key commit-fault --workspace "$root" --connection codex --model gpt-6-sol >"$state/fault.out" 2>"$state/fault.err"; then
    echo "injected commit failure returned success" >&2
    exit 1
fi
contains "$(cat "$state/fault.out")" '"code":"canonical_store_failure"'
wait_host_failure
start_host
commit_retry=$($rui request recover --store "$store" --record "$records/commit-fault.json" --kind configure)
contains "$commit_retry" '"status":"accepted"'
contains "$commit_retry" '"replayed":false'
commit_session=$(printf '%s' "$commit_retry" | session_id)

stop_host
start_host --fault content-read
printf 'faulted content' >"$state/fault-content.txt"
if "$rui" session configure --store "$store" --record "$records/read-fault.json" --key read-fault --workspace "$root" --connection codex --model gpt-6-sol --instructions - <"$state/fault-content.txt" >"$state/fault.out" 2>"$state/fault.err"; then
    echo "injected content read failure returned success" >&2
    exit 1
fi
wait_host_failure
start_host
read_retry=$($rui request recover --store "$store" --record "$records/read-fault.json" --kind configure)
contains "$read_retry" '"status":"accepted"'
contains "$read_retry" '"replayed":false'
read_session=$(printf '%s' "$read_retry" | session_id)

stop_host
start_host --fault content-write
if "$rui" session configure --store "$store" --record "$records/write-fault.json" --key write-fault --workspace "$root" --connection codex --model gpt-6-sol --instructions - <"$state/fault-content.txt" >"$state/fault.out" 2>"$state/fault.err"; then
    echo "injected ingress write failure returned success" >&2
    exit 1
fi
write_observation=$($rui request inspect --store "$store" --key write-fault)
contains "$write_observation" '"status":"absent"'
stop_host
start_host
write_retry=$($rui request recover --store "$store" --record "$records/write-fault.json" --kind configure)
contains "$write_retry" '"status":"accepted"'
write_session=$(printf '%s' "$write_retry" | session_id)

stop_host
start_host
PYTHONPATH="$root/tests/integration" python3 - "$ready" "$store" "$host_pid" <<'PYCRASH'
import json, os, signal, socket, sys, time
import os_semantics
from host_process import WIRE_VERSION, readiness_fields
ready, store, pid = sys.argv[1:]
fields = readiness_fields(open(ready).readline())
request = {"version":WIRE_VERSION, "kind":"configure", "store":store, "key":"crashed-first", "session":"", "configuration":{}}
prefix = json.dumps(request)[:-2] + '"instructions":"'
with os_semantics.unix_stream() as connection:
    connection.connect(fields["socket"])
    body = prefix.encode() + b'x' * 32768
    connection.sendall(b'POST /v1/configure HTTP/1.1\r\nHost: local\r\nContent-Type: application/json\r\nContent-Length: 1000000\r\nX-Rui-Wire-Version: ' + WIRE_VERSION.encode() + b'\r\n\r\n' + body)
    path = os.path.join(store, 'scratch', 'request-0-1.tmp')
    deadline = time.monotonic() + 5
    while not os.path.exists(path):
        if time.monotonic() > deadline: raise RuntimeError('first request scratch never appeared')
        time.sleep(.01)
    os.kill(int(pid), signal.SIGKILL)
PYCRASH
wait "$host_pid" 2>/dev/null || true
host_pid=
require_test 'first streamed request scratch survives Host crash' -f "$store/scratch/request-0-1.tmp"

printf unrelated >"$store/scratch/request-00-1.tmp"
printf diagnostic >"$store/scratch/diagnostic.log"
printf unrelated >"$store/scratch/unrelated.data"
if "$rui" host serve --store "$store" --set 'providers={}' --fault startup-cleanup >"$state/startup.out" 2>"$state/startup.err"; then
    echo "Host admitted after failed startup cleanup" >&2
    exit 1
fi
require_test 'failed startup cleanup retains owned request scratch' -f "$store/scratch/request-0-1.tmp"
start_host
require_test 'restart removes owned request scratch' ! -e "$store/scratch/request-0-1.tmp"
require_test 'restart preserves noncanonical request lookalike' -f "$store/scratch/request-00-1.tmp"
require_test 'restart preserves diagnostic file' -f "$store/scratch/diagnostic.log"
require_test 'restart preserves unrelated file' -f "$store/scratch/unrelated.data"
require_test 'restart preserves canonical Store' -f "$store/rui.sqlite3"
recovered=$($rui session configure --store "$store" --record "$records/first-recovered.json" --key first-recovered --workspace "$root" --connection codex --model gpt-6-sol --instructions - <"$state/fault-content.txt")
contains "$recovered" '"status":"accepted"'
recovered_session=$(printf '%s' "$recovered" | session_id)

stop_host
mkdir "$store/scratch/request-1-1.tmp"
status=0
"$rui" host serve --store "$store" --set 'providers={}' >"$state/startup-type.out" 2>"$state/startup-type.err" || status=$?
if [ "$status" -ne 1 ]; then
    echo "expected startup-type failure with exit 1, got $status" >&2
    exit 1
fi
contains "$(cat "$state/startup-type.err")" "[internal_unexpected]"
require_test 'wrong-type startup refusal retains owned directory' -d "$store/scratch/request-1-1.tmp"
rmdir "$store/scratch/request-1-1.tmp"
start_host
require_test 'restart after wrong-type repair preserves request lookalike' -f "$store/scratch/request-00-1.tmp"
require_test 'restart after wrong-type repair preserves diagnostic file' -f "$store/scratch/diagnostic.log"
require_test 'restart after wrong-type repair preserves unrelated file' -f "$store/scratch/unrelated.data"
require_test 'restart after wrong-type repair preserves canonical Store' -f "$store/rui.sqlite3"

key128=$(python3 -c 'print("k" * 128)')
bounded=$($rui session configure --store "$store" --record "$records/bounded.json" --key "$key128" --workspace "$root" --connection codex --model gpt-6-sol)
contains "$bounded" '"status":"accepted"'
bounded_session=$(printf '%s' "$bounded" | session_id)
key129=$(python3 -c 'print("k" * 129)')
if "$rui" session configure --store "$store" --record "$records/too-long.json" --key "$key129" --workspace "$root" --connection codex --model gpt-6-sol >"$state/bounds.out" 2>"$state/bounds.err"; then
    echo "129-byte key was admitted" >&2
    exit 1
fi
require_test 'oversized Configure key creates no request record' ! -e "$records/too-long.json"

session128=$(python3 -c 'print("s" * 128)')
for invalid_session in "$session128" direct/obsolete ABCDEF abcde abcdefg abcdei; do
    status=0
    "$rui" session configure --store "$store" --record "$records/invalid-session.json" --key invalid-session --session "$invalid_session" --workspace "$root" --connection codex --model gpt-6-sol >"$state/bounds.out" 2>"$state/bounds.err" || status=$?
    if [ "$status" -ne 2 ]; then
        echo "expected invalid Session failure with exit 2, got $status: $invalid_session" >&2
        exit 1
    fi
    contains "$(cat "$state/bounds.err")" '[invalid_session_reference]'
    require_test 'invalid Session creates no request record' ! -e "$records/invalid-session.json"
done

message_key128=$(python3 -c 'print("é" * 64, end="")')
printf 'bounded message with controls\t"quote"\\slash\n' >"$state/bounded-message.txt"
bounded_message=$($rui session send --store "$store" --session "$bounded_session" --record "$records/bounded-message.json" --key "$message_key128" <"$state/bounded-message.txt")
contains "$bounded_message" '"status":"accepted"'
message_key129=$(python3 -c 'print("é" * 64 + "x", end="")')
if "$rui" session send --store "$store" --session "$bounded_session" --record "$records/message-too-long.json" --key "$message_key129" <"$state/message.txt" >"$state/bounds.out" 2>"$state/bounds.err"; then
    echo "129-byte message key was admitted" >&2
    exit 1
fi
require_test 'oversized Message key creates no request record' ! -e "$records/message-too-long.json"

escaped_key=$(python3 -c 'print("".join(map(chr, (34, 92, 10, 9))) * 32, end="")')
escaped_message=$($rui session send --store "$store" --session "$bounded_session" --record "$records/escaped-message.json" --key "$escaped_key" <"$state/message.txt")
contains "$escaped_message" '"status":"accepted"'
escaped_observation=$($rui request inspect --store "$store" --key "$escaped_key")
python3 - "$escaped_key" "$escaped_observation" <<'PY'
import json, sys
expected, encoded = sys.argv[1:]
observation = json.loads(encoded)
if observation["key"] != expected:
    raise SystemExit("escaped key was normalized or truncated")
if observation["observation"]["state"] != "queued":
    raise SystemExit("escaped key did not recover queued admission")
PY

nfc_key=$(python3 -c 'print("é", end="")')
nfd_key=$(python3 -c 'print("e\u0301", end="")')
nfc_message=$($rui session send --store "$store" --session "$bounded_session" --record "$records/nfc-message.json" --key "$nfc_key" <"$state/message.txt")
nfd_message=$($rui session send --store "$store" --session "$bounded_session" --record "$records/nfd-message.json" --key "$nfd_key" <"$state/message.txt")
contains "$nfc_message" '"status":"accepted"'
contains "$nfd_message" '"status":"accepted"'

stop_host
python3 - "$store/rui.sqlite3" "$main_session" <<'PY'
import sqlite3, sys
database = sqlite3.connect(sys.argv[1])
# A private copy of the instructions is corruption (a deleted row reads as unavailable, #2371).
database.execute(
    "INSERT INTO content(content_id,digest,byte_length,private,payload,form) "
    "SELECT (SELECT max(content_id)+1 FROM content),c.digest,c.byte_length,1,c.payload,0 "
    "FROM content c JOIN session_revision r ON r.instructions_content_id=c.content_id JOIN session s ON s.session_ref=r.session_ref AND s.revision=r.revision WHERE s.session_ref=?", (sys.argv[2],)
)
database.execute(
    "UPDATE session_revision SET instructions_content_id=(SELECT max(content_id) FROM content) "
    "WHERE session_ref=? AND revision=(SELECT revision FROM session WHERE session_ref=?)", (sys.argv[2], sys.argv[2])
)
database.commit()
database.close()
PY
start_host
if "$rui" session inspect --store "$store" --session "$main_session" >"$state/corrupt-read.out" 2>"$state/corrupt-read.err"; then
    echo "canonical corruption produced a successful observation" >&2
    exit 1
fi
contains "$(cat "$state/corrupt-read.out")" '"code":"SessionDamaged"'
stop_host

PYTHONPATH="$root/tests/integration" python3 - "$store/rui.sqlite3" <<'PY'
import sqlite3, sys
from host_process import STORE_SCHEMA as schema
db = sqlite3.connect(sys.argv[1])
expected = {
    "journal_mode": "wal",
    "mmap_size": 0,
    "application_id": 0x4C544631,
    "user_version": schema,
}
for name, value in expected.items():
    actual = db.execute("PRAGMA " + name).fetchone()[0]
    if actual != value:
        raise SystemExit(f"{name}: expected {value!r}, got {actual!r}")
db.close()
PY

status=0
"$rui" request inspect --store "$store" --key first-key >"$state/no-host.out" 2>"$state/no-host.err" || status=$?
if [ "$status" -ne 6 ]; then
    echo "expected absent Host failure with exit 6, got $status" >&2
    exit 1
fi
contains "$(cat "$state/no-host.err")" "[host_not_serving]"
contains "$(cat "$state/no-host.err")" "rui host start --store \$'$store'."

insecure_store="$state/insecure-store"
mkdir -m 755 "$insecure_store"
status=0
"$rui" host serve --store "$insecure_store" --set 'providers={}' >"$state/insecure.out" 2>"$state/insecure.err" || status=$?
if [ "$status" -ne 6 ]; then
    echo "expected insecure Store failure with exit 6, got $status" >&2
    exit 1
fi
contains "$(cat "$state/insecure.err")" "[store_unavailable]"

format_store="$state/format-store"
format_ready="$state/format-ready"
format_error="$state/format-error"
"$rui" host serve --store "$format_store" --set 'providers={}' >"$format_ready" 2>"$format_error" &
extra_pid=$!
attempts=0
while ! grep -q '^ready ' "$format_ready"; do
    if ! kill -0 "$extra_pid" 2>/dev/null; then
        cat "$format_error" >&2
        exit 1
    fi
    attempts=$((attempts + 1))
    if [ "$attempts" -gt 500 ]; then
        echo "format fixture Host did not become ready" >&2
        exit 1
    fi
    sleep 0.01
done
format_socket=$(ready_socket "$format_ready")
kill -9 "$extra_pid"
wait "$extra_pid" 2>/dev/null || true
extra_pid=
require_test 'format fixture Host crash leaves its Unix socket' -S "$format_socket"
python3 - "$format_store/rui.sqlite3" <<'PY'
import sqlite3, sys
database = sqlite3.connect(sys.argv[1])
database.execute("UPDATE store SET format=format+1")
database.commit()
database.close()
PY
status=0
"$rui" host serve --store "$format_store" --set 'providers={}' >"$state/wrong-format.out" 2>"$state/wrong-format.err" || status=$?
if [ "$status" -ne 1 ]; then
    echo "expected wrong-format failure with exit 1, got $status" >&2
    exit 1
fi
contains "$(cat "$state/wrong-format.err")" "[internal_unexpected]"
require_test 'wrong saved format refuses before reclaiming stale socket' -S "$format_socket"
