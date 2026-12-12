"""Run a focused Store check or compare two committed builds on one disposable Linux VM."""
import json
import os
import re
import secrets
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

import loop_cost

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'integration'))
import live_engines
import mysql_server


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip()


def revisions(head, base, test):
    if bool(base) == bool(test.strip()):
        raise ValueError('supply either an ancestor SHA or one Store test substring')
    refs = {'base': base, 'head': head} if base else {'head': head}
    if not all(re.fullmatch('[0-9a-f]{40}', sha) for sha in refs.values()):
        raise ValueError('use full commit SHAs')
    if not git('branch', '-r', '--list', 'origin/*', '--contains', head):
        raise ValueError('head must be on a repository branch')
    if base and git('merge-base', base, head) != base:
        raise ValueError('base must be an ancestor of head')
    return refs


def store_test(head, test, results, name, socket, password):
    mysql_server.start(name, socket, password, '--network', 'none', command=mysql_server.UNIT_SERVER_COMMAND)
    mysql_server.wait_ready(name)
    record = results / 'mysql.txt'
    env = {**os.environ, live_engines.REQUIRE: 'sqlite,mysql', live_engines.MYSQL_SOCKET: mysql_server.socket_path(socket),
           live_engines.MYSQL_ROOT_PASSWORD: password, live_engines.MYSQL_RECORD: str(record)}
    subprocess.run(['zig', 'build', 'test-store', '-j1', '--summary', 'all', f'-Dtest-filter={test}'],
                   cwd=head, env=env, check=True)
    counts = live_engines.parse_record(record.read_text())
    print(counts)
    if not counts.get('conformance'):
        raise ValueError('no MySQL conformance case passed')


def validate(run, engine):
    if (run['engine'], run['profile'], run['agents'], run['turns'], run['calls']) != (engine, 'bench', 1000, 2, 8000):
        raise ValueError('expected the full 8,000-call bench workload')
    if run['loop_cpu_s'] <= 0:
        raise ValueError('missing loop CPU measurement')
    if engine == 'mysql' and min(run['server']['cpu_ms'], run['server']['statements'], run['commits']) <= 0:
        raise ValueError('missing CPU, statement or commit measurements')


def benchmark(trees, results, name, socket, password):
    loop_cost.cpu_halves()
    for tree in trees.values():
        subprocess.run(['zig', 'build', '-j1', '-Doptimize=ReleaseSafe'], cwd=tree, check=True)
    port, ca = mysql_server.start_tls(name, socket, password, '--env', 'MYSQL_ROOT_HOST=%',
                                      command=('--require-secure-transport=ON', '--sync-binlog=1',
                                               '--innodb-flush-log-at-trx-commit=1', '--performance-schema-digests-size=30000'))
    url = f'mysql://root:{password}@127.0.0.1:{port}/?ssl-ca={ca}'
    client = ['docker', 'exec', '-i', name, 'mysql', '-uroot', f'-p{password}', '-N']
    server = loop_cost.Mysql(url, shlex.join(client))
    settings = server.sql('SELECT @@sync_binlog,@@innodb_flush_log_at_trx_commit,@@log_bin,@@performance_schema')
    if settings.split() != ['1'] * 4:
        raise ValueError('expected durable MySQL with Performance Schema')
    failures = []
    for engine in ('sqlite', 'mysql'):
        runs = {}
        for side, tree in trees.items():
            out = results / f'{engine}-{side}.json'
            args = ['python3', '-B', 'tests/ci/loop_cost.py', 'measure', '--engine', engine,
                    '--rui', 'zig-out/bin/rui', '--out', out]
            if engine == 'mysql':
                server.sql('TRUNCATE performance_schema.events_statements_summary_by_digest')
                args.extend(['--mysql-url', url, '--mysql-sql', shlex.join(client)])
            subprocess.run(args, check=True, cwd=tree)
            if engine == 'mysql' and int(server.sql("SHOW GLOBAL STATUS LIKE 'Performance_schema_digest_lost'").split()[1]):
                raise ValueError('MySQL lost statement digests')
            runs[side] = json.loads(out.read_text())
            validate(runs[side], engine)
        comparison = loop_cost.compare([runs['base']], [runs['head']])
        report = '\n'.join(comparison.lines)
        print(report)
        (results / f'{engine}.txt').write_text(report + '\n')
        if comparison.regressed:
            failures.append(engine)
    if failures:
        raise SystemExit('Loop cost regressed on ' + ', '.join(failures))


def main(head, base, test, output):
    refs = revisions(head, base, test)
    results = Path(output).resolve()
    results.mkdir()
    (results / 'revisions.json').write_text(json.dumps(refs | {'filter': test}) + '\n')
    trees = {side: results.parent / f'store-{side}' for side in refs}
    for side, sha in refs.items():
        git('worktree', 'add', '--detach', trees[side], sha)
    password = secrets.token_hex(16)
    print(f'::add-mask::{password}', flush=True)
    name = f'rui-store-{os.getpid()}'
    with tempfile.TemporaryDirectory() as socket:
        try:
            if base:
                benchmark(trees, results, name, socket, password)
            else:
                store_test(trees['head'], test, results, name, socket, password)
        finally:
            subprocess.run(['docker', 'rm', '--force', '--volumes', name], check=False, capture_output=True)


if __name__ == '__main__':
    main(*sys.argv[1:])
