import contextlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

import h2_fixture
import host_process
import os_semantics

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'ci'))
import loop_cost


@contextlib.contextmanager
def park(mysql, *, lane=None, session=None):
    if session is None:
        row = f'lane FROM store_lane WHERE lane={lane}'
    else:
        row = f"session_ref FROM session_state WHERE session_ref=X'{session.encode().hex()}'"
    with subprocess.Popen([*mysql.command, '--unbuffered', mysql.database], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as lock:
        lock.stdin.write(f'START TRANSACTION; SELECT CONNECTION_ID(), {row} FOR UPDATE;\n')
        lock.stdin.flush()
        blocker, target = lock.stdout.readline().split()
        assert target == (session if session is not None else str(lane)), target

        def waiting():
            return mysql.sql('SELECT COUNT(*) FROM performance_schema.data_lock_waits w '
                             'JOIN performance_schema.threads t ON t.THREAD_ID=w.BLOCKING_THREAD_ID '
                             f'WHERE t.PROCESSLIST_ID={int(blocker)}').strip() != '0'

        try:
            yield waiting
        finally:
            lock.stdin.write('ROLLBACK;\n')
            host_process.close_stdin(lock)


def exercise(mysql, ready, diagnostics, root):
    routes = []

    def request(kind, **fields):
        route = {'session_stop': 'control/session-stop', 'configure': 'configure', 'message': 'message', 'inspect': 'inspect-session'}[kind]
        routes.append(kind)
        payload = json.dumps(dict(version=host_process.WIRE_VERSION, kind=kind if kind != 'inspect' else 'inspect_session',
                                  store=ready['store'], **fields), separators=(',', ':')).encode()
        conn = os_semantics.unix_stream()
        conn.settimeout(6)
        conn.connect(ready['socket'])
        environment = 'X-Rui-Environment-Bytes: 0\r\n' if kind == 'message' else ''
        conn.sendall((f'POST /v1/{route} HTTP/1.1\r\nContent-Type: application/json\r\n'
                      f'{environment}X-Rui-Wire-Version: {host_process.WIRE_VERSION}\r\nContent-Length: {len(payload)}\r\n\r\n').encode() + payload)
        return conn

    def call(kind, **fields):
        with request(kind, **fields) as conn:
            head, body = h2_fixture.control.read_http_response(conn, timeout=6)
            assert b' 200 ' in head, (head, body)
            return json.loads(body)

    sessions = []
    for n in range(2):
        result = call('configure', session='', key=f'root-{n}', configuration=h2_fixture.codex_wait_configuration(root))
        sessions.append(result['answer']['session'])
    for i, subject in enumerate(sessions):
        lane = (1 + sum(subject.encode())) % 2
        other = sessions[1 - i]
        assert (1 + sum(other.encode())) % 2 != lane
        reload_fields = dict(key=f'reload-{i}', session=subject, configuration={}, reload_skills=True)
        assert call('configure', **reload_fields)['answer']['status'] == 'accepted'
        assert call('configure', **reload_fields)['answer']['replayed']
        child = h2_fixture.codex_wait_configuration(root)
        child.pop('workspace')
        child.pop('connection')
        child['parent'] = subject
        child_kind = ('configure', 'message')[i]
        fields = dict(session='', key=f'child-{i}', configuration=child)
        text = dict(state='value', value='child intake')
        if child_kind == 'message':
            fields['text'] = text
        with contextlib.ExitStack() as clients:
            with park(mysql, lane=lane) as waiting:
                number = len(routes)
                pending = clients.enter_context(request(child_kind, **fields))
                host_process.wait_for(waiting, 'child reservation parked on parent')
                answer = call('configure', session=other, key=f'free-child-{i}', configuration=dict(label='free'))
                assert answer['answer']['status'] == 'accepted', answer
                assert call('message', session=other, key=f'free-message-{i}', text=text)['answer']['status'] == 'accepted'
                assert call('inspect', session=other)['session']['reference'] == other
                assert not diagnostics.matching('connection_resources_released', subject=str(number))
            head, body = h2_fixture.control.read_http_response(pending, timeout=6)
            assert b' 200 ' in head, (head, body)
            created = json.loads(body)['answer']
            assert created['status'] == 'accepted' and not created['replayed'], created
            replay = call(child_kind, **fields)['answer']
            assert replay['replayed'] and replay['session'] == created['session'], replay
        diagnostics.borrower_census(time.monotonic() + 6, routes)
        print(f'parked child {child_kind} on {lane}, unrelated configure, message and inspect completed before release', flush=True)
        for kind in ['configure', 'session_stop']:
            key = f'held-{i}-{kind}'
            fields = dict(session=subject, key=key)
            if kind == 'configure':
                fields['configuration'] = dict(label=key)
            with park(mysql, lane=lane) as waiting:
                number = len(routes)
                with request(kind, **fields) as held:
                    host_process.wait_for(waiting, 'client blocked at its own COMMIT')
                    held.shutdown(socket.SHUT_RDWR)
                print(f'parked {kind} on {lane}', flush=True)
                for op in ['configure', 'inspect', 'session_stop']:
                    args = dict(session=other)
                    if op != 'inspect':
                        args['key'] = f'free-{i}-{kind}-{op}'
                    if op == 'configure':
                        args['configuration'] = dict(label=args['key'])
                    answer = call(op, **args)
                    if op == 'inspect':
                        assert answer['session']['reference'] == other
                    else:
                        assert answer['answer']['status'] == 'accepted', answer
                assert not diagnostics.matching('connection_resources_released', subject=str(number))
            assert call(kind, **fields)['answer']['replayed']
            assert mysql.sql(f"SELECT count(*) FROM {mysql.database}.command WHERE command_key='{key}'").strip() == '1'
            diagnostics.borrower_census(time.monotonic() + 6, routes)
            print(f'{kind} replay and release verified', flush=True)

    owner = next(session for session in sessions if (1 + sum(session.encode())) % 2 == 0)
    contested = 'contested-create'
    reload_key = 'empty-reload-0'
    assert all((1 + sum(key.encode())) % 2 == 1 for key in (contested, reload_key))
    with contextlib.ExitStack() as clients:
        with park(mysql, session=owner) as waiting:
            stop = clients.enter_context(request('session_stop', session=owner, key=contested))
            host_process.wait_for(waiting, 'Stop holding the creation key')
            number = len(routes)
            creation = clients.enter_context(request('configure', session='', key=contested,
                                                     configuration=h2_fixture.codex_wait_configuration(root)))
            diagnostics.wait('connection_request_configure', subject=str(number))
            for replayed in (False, True):
                answer = call('configure', session='', key=reload_key, configuration={}, reload_skills=True)['answer']
                assert answer['status'] == 'rejected' and answer['code'] == 'unknown_session', answer
                assert answer['replayed'] is replayed, answer
            assert not diagnostics.matching('connection_resources_released', subject=str(number))
        head, body = h2_fixture.control.read_http_response(stop, timeout=6)
        assert b' 200 ' in head and json.loads(body)['answer']['status'] == 'accepted', (head, body)
        head, body = h2_fixture.control.read_http_response(creation, timeout=6)
        assert b' 409 ' in head, (head, body)
    diagnostics.borrower_census(time.monotonic() + 6, routes)


def main(url, client):
    rui = Path(sys.argv[1]).resolve()
    mysql = loop_cost.Mysql(url, client)
    with contextlib.ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        interface = stack.enter_context(tempfile.TemporaryDirectory(dir='/var/tmp'))
        store = root / 'store'
        store.mkdir(mode=0o700)
        (root / '.git').mkdir()
        mysql.create(rui)
        stack.callback(mysql.drop)
        env = dict(os.environ, RUI_LOOP_COST_MYSQL_URL=mysql.url)
        env.pop('HOME', None)
        for name, value in [('store.mysql.url', 'env:RUI_LOOP_COST_MYSQL_URL'), ('interface.dir', interface)]:
            subprocess.run([rui, 'host', 'set', '--store', store, name, value], env=env, check=True)
        host, ready = host_process.start_ready_process([
            rui, 'host', 'serve', '--store', store, '--test-phase-trace', '--set', 'providers={}', '--set',
            'providers.codex.endpoint=https://localhost:1/responses', '--set', 'providers.codex.unauthenticated=true'],
            env=env, timeout=30, observations='control_peers')
        stack.callback(host_process.stop_process, host, timeout=6)
        exercise(mysql, ready, host_process.HostDiagnostics(host), root)
        subprocess.run([rui, 'host', 'pause', '--store', store], env=env, check=True, timeout=10)
        assert host.wait(timeout=6) == 0


if __name__ == '__main__':
    server = [os.environ.get(name) for name in ('RUI_MYSQL_URL', 'RUI_MYSQL_CLIENT')]
    host_process.enter()
    main(*server)
