"""Measure actual MySQL statements behind exact archived Store tests."""
import json
import os
from pathlib import Path
import secrets
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path('tests/ci').resolve()))
sys.path.insert(0, str(Path('tests/integration').resolve()))
import mysql_server
import unit_test_metadata

TESTS = (
    'store.tests.obligation.test.obligation frontier spans ending feed and Message transfers in either order',
    'store.tests.effort.test.effort provenance excludes refused Operations across unrelated revisions',
    'store.tests.model_admission.test.model admission work excludes usage-covered accepted tool and instruction history, in rounds',
    'store.tests.activity.test.a hosted search whose saved facts cannot have come from a settlement reads as a corrupt Store',
)
SELECT_EVENTS = '''SELECT EVENT_NAME, COUNT_STAR, ROUND(SUM_TIMER_WAIT/1000000000000,6)
FROM performance_schema.events_statements_summary_global_by_event_name
WHERE COUNT_STAR>0 AND EVENT_NAME LIKE 'statement/sql/%' ORDER BY SUM_TIMER_WAIT DESC'''
SELECT_DIGESTS = '''SELECT SUBSTRING_INDEX(DIGEST_TEXT,' ',4) AS statement_kind,
SUM(COUNT_STAR) AS calls, ROUND(SUM(SUM_TIMER_WAIT)/1000000000000,6) AS seconds
FROM performance_schema.events_statements_summary_by_digest
WHERE DIGEST_TEXT IS NOT NULL AND COALESCE(SCHEMA_NAME,'') <> 'performance_schema'
GROUP BY statement_kind ORDER BY SUM(SUM_TIMER_WAIT) DESC LIMIT 24'''


def run_test(binary, index, env, workdir):
    payload = struct.pack('<IIIII', 5, 4, index, 0, 0)
    start = time.monotonic()
    result = subprocess.run([binary, '--listen=-'], input=payload, capture_output=True,
                            timeout=360, env=env, cwd=workdir, check=True)
    responses = []
    offset = 0
    while offset < len(result.stdout):
        tag, length = struct.unpack_from('<II', result.stdout, offset)
        assert tag in (0, 4, 5), tag
        offset += 8
        if tag == 4:
            responses.append(struct.unpack_from('<IQ', result.stdout, offset))
        offset += length
    assert offset == len(result.stdout) and responses == [(index, 0)], responses
    return round(time.monotonic() - start, 3), result.stderr.decode()


def query(server, sql):
    return mysql_server.docker('exec', '-i', server, 'sh', '-c',
        'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql --user=root --batch --skip-column-names',
        input=sql, capture_output=True, timeout=20).stdout.splitlines()


def main():
    binary, destination = (Path(argument).resolve() for argument in sys.argv[1:])
    save = destination.parent
    with tempfile.TemporaryDirectory(prefix='rui-store-profile-', dir='/tmp') as directory:
        temporary = Path(directory)
        socket = temporary / 'socket'
        socket.mkdir()
        server = 'rui-store-probe-' + secrets.token_hex(5)
        password = secrets.token_hex(16)
        try:
            mysql_server.start(server, str(socket), password, *mysql_server.UNIT_SERVER,
                               command=mysql_server.UNIT_SERVER_COMMAND)
        except subprocess.CalledProcessError as error:
            raise RuntimeError((error.stderr or 'MySQL start failed').replace(password, '[redacted]')) from None
        try:
            mysql_server.wait_ready(server)
            env = dict(os.environ, RUI_TEST_REQUIRE_ENGINES='sqlite,mysql',
                       RUI_TEST_MYSQL_ROOT_PASSWORD=password, RUI_TEST_MYSQL_SOCKET=str(socket / 'mysqld.sock'),
                       RUI_TEST_MYSQL_RECORD=str(temporary / 'receipt'))
            names = unit_test_metadata.query(binary, environ=env)
            metrics = []
            for number, name in enumerate(TESTS):
                matches = [index for index, entry in enumerate(names) if entry == name]
                assert len(matches) == 1, (name, matches)
                query(server, 'TRUNCATE performance_schema.events_statements_summary_by_digest; '
                              'TRUNCATE performance_schema.events_statements_summary_global_by_event_name;')
                workdir = temporary / f'test-{number}'
                workdir.mkdir()
                seconds, details = run_test(binary, matches[0], env, workdir)
                (save / f'test-{number}.log').write_text(details)
                receipt = (temporary / 'receipt').read_text().strip()
                record = dict(name=name, seconds=seconds, receipt=receipt,
                              statements=query(server, SELECT_EVENTS), digest_groups=query(server, SELECT_DIGESTS))
                print(json.dumps(record), flush=True)
                metrics.append(record)
                destination.write_text(json.dumps(metrics, indent=2) + '\n')
        finally:
            mysql_server.docker('rm', '-f', server, capture_output=True, timeout=40)


if __name__ == '__main__':
    main()
