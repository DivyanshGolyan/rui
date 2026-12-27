import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
from collections import Counter
from pathlib import Path

import loop_cost
import mixed_workload

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'integration'))
import live_engines
import mysql_server


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip()


def revisions(head, base, test, workload):
    if bool(base) == bool(test.strip()):
        raise ValueError('supply either an ancestor SHA or one Store test substring')
    if workload not in ('bench', *mixed_workload.TIMED):
        raise ValueError('expected bench or mixed workload')
    if not base and workload != 'bench':
        raise ValueError('timed workloads require a base SHA')
    refs = {'base': base, 'head': head} if base else {'head': head}
    if not all(re.fullmatch('[0-9a-f]{40}', sha) for sha in refs.values()):
        raise ValueError('use full commit SHAs')
    if not git('branch', '-r', '--list', 'origin/*', '--contains', head):
        raise ValueError('head must be on a repository branch')
    if base and git('merge-base', base, head) != base:
        raise ValueError('base must be an ancestor of head')
    return refs


def store_test(head, test, results, name, socket, password):
    port, ca = mysql_server.start_tls(name, socket, password, '--env', 'MYSQL_ROOT_HOST=%',
                                      command=mysql_server.UNIT_SERVER_COMMAND)
    record = results / 'mysql.txt'
    env = {**os.environ, live_engines.REQUIRE: 'sqlite,mysql', live_engines.MYSQL_SOCKET: mysql_server.socket_path(socket),
           live_engines.MYSQL_ROOT_PASSWORD: password, live_engines.MYSQL_RECORD: str(record),
           live_engines.MYSQL_PORT: port, live_engines.MYSQL_CA: ca}
    subprocess.run(['zig', 'build', 'test-store', '-j1', '--summary', 'all', f'-Dtest-filter={test}'],
                   cwd=head, env=env, check=True)
    check_record(record)


def check_record(record):
    counts = live_engines.parse_record(record.read_text())
    print(counts)
    if not counts.get('conformance'):
        raise ValueError('no MySQL conformance case passed')


def validate(run, engine, lost=0, workload='bench', agents=None):
    if lost:
        raise ValueError('MySQL lost statement digests')
    agents = agents or mixed_workload.agents_for(workload)
    if (run['engine'], run['profile'], run['agents']) != (engine, workload, agents):
        raise ValueError(f'expected {agents:,} agents running {workload} on {engine}')
    if workload in mixed_workload.TIMED:
        window = run.get('window') or {}
        calls = window.get('calls')
        if workload == mixed_workload.ISOLATED:
            counts = window.get('responses', {})
            if (set(counts) != {'bash', 'answer'} or min(counts.values()) <= 0
                    or abs(counts['bash'] - counts['answer']) > 1 or window.get('flush_overlaps')):
                raise ValueError('expected alternating no-delay Bash and answer responses')
        if (run['turns'] is not None or window.get('seconds') != mixed_workload.SECONDS
                or type(calls) is not int or type(run['calls']) is not int or not 0 < calls <= run['calls']
                or not 0 < window.get('agents', 0) <= run['agents']
                or window.get('calls_per_s') != calls / mixed_workload.SECONDS
                or sum(window.get('responses', {}).values()) != calls
                or Counter({k: v['n'] for k, v in window['turnaround_ms'].items()}) + Counter(window.get('flush_overlaps', {}))
                != {k: v for k, v in window['responses'].items() if k != 'answer'}):
            raise ValueError(f'expected a complete {mixed_workload.SECONDS}-second mixed workload')
    elif (run['turns'], run['calls']) != (2, 8000):
        raise ValueError('expected the full 8,000-call bench workload')
    if run['loop_cpu_s'] <= 0:
        raise ValueError('missing loop CPU measurement')
    if engine == 'mysql' and min(run['server']['cpu_ms'], run['server']['statements'], run['commits']) <= 0:
        raise ValueError('missing CPU, statement or commit measurements')


ADDED_RTT_MS = ('0', '0.1', '0.15', '0.2', '0.5', '1')


def metrics_settings(choice, base, workload='bench'):
    if workload.endswith('-trace') and choice == 'off':
        raise ValueError('mixed tracing requires MySQL metrics')
    if choice == 'off':
        return {}
    if not base or choice not in ADDED_RTT_MS:
        raise ValueError(f'MySQL metrics require a base SHA and added RTT of {", ".join(ADDED_RTT_MS)} ms')
    host, mysql = loop_cost.cpu_halves()
    return {'added_rtt_ms': float(choice), 'host_cpus': sorted(host), 'mysql_cpus': sorted(mysql)}


def ping_rtt_ms(address):
    if not shutil.which('ping'):
        return None
    return ping_summary(subprocess.check_output(['ping', '-n', '-q', '-c', '20', '-i', '0.2', address], text=True))


def ping_summary(output):
    low, average, high = re.search(r'^rtt min/avg/max/mdev = ([\d.]+)/([\d.]+)/([\d.]+)/', output, re.M).groups()
    return {'min': float(low), 'avg': float(average), 'max': float(high)}


def configure_mysql(name, settings):
    pid, network, address = subprocess.check_output([
        'docker', 'inspect', '--format',
        '{{.State.Pid}} {{.NetworkSettings.SandboxKey}} {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}', name,
    ], text=True).split()
    base_rtt = ping_rtt_ms(address)
    if int(pid) <= 0 or sorted(os.sched_getaffinity(int(pid))) != settings['mysql_cpus']:
        raise ValueError('MySQL CPU affinity does not match the requested allocation')
    tc = ['sudo', '-n', 'nsenter', f'--net={network}', 'sh', '-ec',
          'ns=$(readlink /proc/self/ns/net); '
          'test "$ns" != "$0" || { echo "Refusing host network" >&2; exit 1; }; exec tc "$@"',
          os.readlink('/proc/self/ns/net')]
    delay = int(settings['added_rtt_ms'] * 1000)
    subprocess.run([*tc, 'qdisc', 'add', 'dev', 'eth0', 'root', 'netem', 'delay', f'{delay}us'], check=True)
    state = json.loads(subprocess.check_output([*tc, '-j', 'qdisc', 'show', 'dev', 'eth0'], text=True))
    print(settings, verified_netem(state, delay), flush=True)
    print({'ping_rtt_ms': {'base': base_rtt, 'with_netem': ping_rtt_ms(address)}}, flush=True)


def verified_netem(state, delay):
    root = next((q for q in state if q['kind'] == 'netem' and q.get('root')), None)
    reported_us = root['options'].get('delay', {}).get('delay', 0) * 1_000_000 if root else None
    if reported_us is None or not abs(reported_us - delay) <= 1:
        raise ValueError(f'expected MySQL netem delay {delay}us, got {state}')
    return root


def metric_directories(socket, sides):
    metrics = {}
    for side in sides:
        directory = Path(socket).resolve().parent / f'metrics-{side}'
        directory.mkdir(mode=0o700)
        metrics[side] = str(directory) + '/'
    return metrics


RDS_2_VCPU_8_GIB_SIZING = ('--innodb-buffer-pool-size=6G', '--innodb-redo-log-capacity=1G',
                           '--innodb-buffer-pool-instances=1', '--innodb-page-cleaners=1', '--innodb-read-io-threads=4')
PRODUCTION_BUFFER_POOL_BYTES = 6 * 2**30


def check_buffer_pool(value):
    if value.split() != [str(PRODUCTION_BUFFER_POOL_BYTES)]:
        raise ValueError('expected the 6 GiB production InnoDB buffer pool')


def benchmark(trees, results, name, socket, password, settings, workload='bench', agents=None):
    metrics = metric_directories(socket, trees) if settings else {}
    docker_args = []
    if settings:
        docker_args = ['--cpuset-cpus', ','.join(map(str, settings['mysql_cpus']))]
    else:
        loop_cost.cpu_halves()
    for side, tree in trees.items():
        build = ['zig', 'build', '-j1', '-Doptimize=ReleaseSafe']
        if settings:
            build.append(f'-Dstore-metrics-prefix={metrics[side]}')
        subprocess.run(build, cwd=tree, check=True)
    port, ca = mysql_server.start_tls(name, socket, password, *docker_args, '--env', 'MYSQL_ROOT_HOST=%',
                                      command=('--require-secure-transport=ON', '--sync-binlog=1',
                                               '--innodb-flush-log-at-trx-commit=1', '--performance-schema-digests-size=30000',
                                               *RDS_2_VCPU_8_GIB_SIZING))
    if settings:
        configure_mysql(name, settings)
    url = f'mysql://root:{password}@127.0.0.1:{port}/?ssl-ca={ca}'
    client = ['docker', 'exec', '-i', name, 'mysql', '-uroot', f'-p{password}', '-N']
    server = loop_cost.Mysql(url, shlex.join(client))
    durability = server.sql('SELECT @@sync_binlog,@@innodb_flush_log_at_trx_commit,@@log_bin,@@performance_schema')
    if durability.split() != ['1'] * 4:
        raise ValueError('expected durable MySQL with Performance Schema')
    check_buffer_pool(server.sql('SELECT @@innodb_buffer_pool_size'))
    failures = []
    engines = ('mysql',) if settings else ('sqlite', 'mysql')
    for engine in engines:
        runs = {}
        for side, tree in trees.items():
            out = results / f'{engine}-{side}.json'
            args = [sys.executable, '-B', Path(loop_cost.__file__).resolve(), 'measure', '--engine', engine,
                    '--rui', 'zig-out/bin/rui', '--out', out]
            if engine == 'mysql':
                server.sql('TRUNCATE performance_schema.events_statements_summary_by_digest')
                args.extend(['--mysql-url', url, '--mysql-sql', shlex.join(client)])
            if settings:
                args.extend(['--mysql-metrics-dir', metrics[side]])
            if workload in mixed_workload.TIMED:
                args.extend(['--profile', workload, '--agents', str(agents)])
            subprocess.run(args, check=True, cwd=tree)
            lost = int(server.sql("SHOW GLOBAL STATUS LIKE 'Performance_schema_digest_lost'").split()[1]) if engine == 'mysql' else 0
            runs[side] = json.loads(out.read_text())
            if settings:
                runs[side].update(settings)
                out.write_text(json.dumps(runs[side]) + '\n')
                cost = runs[side].get('mysql_cost', {})
                if min(cost.get('round_trips', 0), cost.get('sql_bytes', 0)) <= 0:
                    raise ValueError(f'{side} missing MySQL round trips or SQL bytes')
            validate(runs[side], engine, lost, workload, agents)
        comparison = loop_cost.compare([runs['base']], [runs['head']])
        report = '\n'.join(comparison.lines)
        print(report)
        (results / f'{engine}.txt').write_text(report + '\n')
        if workload == 'bench' and comparison.regressed:
            failures.append(engine)
    if failures:
        raise SystemExit('Loop cost regressed on ' + ', '.join(failures))


def main(head, base, test, output, mysql_added_rtt_ms='off', workload='bench', agents=''):
    refs = revisions(head, base, test, workload)
    settings = metrics_settings(mysql_added_rtt_ms, base, workload)
    results = Path(output).resolve()
    results.mkdir()
    inputs = refs | settings | {'filter': test, 'driver': git('rev-parse', 'HEAD')}
    if workload in mixed_workload.TIMED:
        agents = int(agents or mixed_workload.agents_for(workload))
        if workload == mixed_workload.ISOLATED and agents != 1:
            raise ValueError('the isolated workload runs one agent')
        inputs |= {'workload': workload, 'agents': agents}
    elif agents:
        raise ValueError('an agent count needs a mixed workload')
    (results / 'revisions.json').write_text(json.dumps(inputs) + '\n')
    trees = {side: results.parent / f'store-{side}' for side in refs}
    for side, sha in refs.items():
        git('worktree', 'add', '--detach', trees[side], sha)
    password = secrets.token_hex(16)
    print(f'::add-mask::{password}', flush=True)
    name = f'rui-store-{os.getpid()}'
    with mysql_server.fixture_socket(name) as socket:
        if 'base' in refs:
            benchmark(trees, results, name, socket, password, settings, workload, agents or None)
        else:
            store_test(trees['head'], test, results, name, socket, password)


if __name__ == '__main__':
    main(*sys.argv[1:])
