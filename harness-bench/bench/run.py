import ctypes
import json
import os
import platform
import queue
import re
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import NamedTuple

from bench import box, sample, verdict, workload
from bench.ledger import NS
from bench.plan import write_plan

ROOT = Path(__file__).resolve().parents[1]
MODEL = 'model-a-served'
REFUSED_FILESYSTEMS = ('btrfs', 'tmpfs', 'ramfs')
INFRASTRUCTURE_PHASES = ('internal', 'serve', 'ledger', 'runner', 'start', 'plan')
LISTEN_S = 120
READY_S = 180
FINISH_S = 180
LEVEL_S = 120
HISTORY_S = 600
HISTORY_PER_AGENT_S = 2
MARGIN_S = 60
MAX_REPEATS = workload.MAX_REPEATS
EXIT_S = 150
SETTLE_EXIT_S = 10
STOP_S = 10
LOG_TAIL_LINES = 20
RESULT_FORMAT = 8
LEDGER_VERSION = 2
PR_SET_CHILD_SUBREAPER = 36


class UsageError(Exception):
    pass


class HarnessFailed(Exception):
    pass


class Invalid(Exception):
    pass


def load_manifest(name):
    directory = Path(name).resolve() if os.sep in name else ROOT / 'harnesses' / name
    path = directory / 'manifest.json'
    if not path.is_file():
        known = sorted(found.parent.name for found in (ROOT / 'harnesses').glob('*/manifest.json'))
        raise UsageError(f'unknown harness {name!r}; known: {", ".join(known)}')
    manifest = json.loads(path.read_text())
    manifest['directory'] = directory
    if not isinstance(manifest.get('embedded'), bool):
        raise UsageError(f'the {name} manifest needs "embedded": true or false')
    return manifest


def profile_args(manifest, work):
    path = (manifest['directory'] / manifest.get('profile', 'harness.json')).resolve()
    return ['--harness', str(path), '--work-dir', str(work)]


def fill(argv, values):
    def value(match):
        if match[1] not in values:
            raise UsageError(f'the manifest needs --set {match[1]}=VALUE')
        return values[match[1]]
    return [re.sub(r'\{([a-z_]+)\}', value, word) for word in argv]


def mount_field(path):
    path = path.replace(b'\\', br'\134')
    return path.replace(b' ', br'\040').replace(b'\t', br'\011').replace(b'\n', br'\012')


def filesystem(path, mountinfo):
    path = mount_field(os.path.realpath(os.fsencode(path)))
    best, kind = b'', None
    for line in mountinfo.split(b'\n'):
        if not line:
            continue
        fields = line.split(b' ')
        mount = fields[4]
        if (path == mount or path.startswith(mount.rstrip(b'/') + b'/')) and len(mount) >= len(best):
            best, kind = mount, fields[fields.index(b'-') + 1]
    return os.fsdecode(kind) if kind is not None else None


def host_description(state_root):
    model = next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                  if line.startswith('model name')), platform.machine())
    memory = next(int(line.split()[1]) * 1024 for line in Path('/proc/meminfo').read_text().splitlines()
                  if line.startswith('MemTotal'))
    mountinfo = Path('/proc/self/mountinfo').read_bytes()
    return {'kernel': platform.release(), 'cpu': model, 'cpus': os.cpu_count(), 'memory_bytes': memory,
            'state_filesystem': filesystem(state_root, mountinfo)}


def check_rollup(text):
    if text is None:
        raise UsageError('/proc/self/smaps_rollup is missing or cannot be read; memory cannot be measured')
    missing = [name for name in ('Pss_Anon', 'Pss_Shmem') if f'\n{name}:' not in text]
    if missing:
        raise UsageError(f"/proc/self/smaps_rollup lacks {', '.join(missing)}; this kernel is too old")


def git_commit():
    def git(*args):
        return subprocess.run(['git', '-C', str(ROOT), *args], capture_output=True, text=True).stdout.strip()
    commit = git('rev-parse', 'HEAD')
    return commit + '-dirty' if commit and git('status', '--porcelain', '--', '.') else commit or None


def build(argv, cwd, what):
    built = subprocess.run(argv, cwd=cwd, capture_output=True, text=True)
    if built.returncode:
        raise UsageError(f'building {what} failed:\n{built.stdout}{built.stderr}')


def programs(manifest, bin_dir, settings):
    bin_dir.mkdir(parents=True, exist_ok=True)
    values = {**manifest.get('defaults', {}), **settings, 'harness': str(manifest['directory']),
              'loadgen': str(bin_dir / 'loadgen'), 'adapter': str(bin_dir / f"{manifest['name']}-adapter")}
    if not Path(values['loadgen']).exists():
        build(['go', 'build', '-o', values['loadgen'], './cmd/loadgen'], ROOT / 'loadgen', 'loadgen')
    if manifest['build'] and not Path(values['adapter']).exists():
        argv, cwd = manifest['build']
        build(fill(argv, values), manifest['directory'] / cwd, f"the {manifest['name']} adapter")
    return values


def environment(home):
    env = {key: value for key, value in os.environ.items() if not key.lower().endswith('_proxy')}
    env['HOME'] = str(home)
    return env


def harness_programs(manifest, values):
    return [os.path.realpath(word) if os.sep in word else word
            for word in fill(manifest.get('harness_programs', []), values)]


def version_of(manifest, values, env):
    argv = fill(manifest['version_command'], values)
    try:
        found = subprocess.run(argv, capture_output=True, text=True, env=env, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise UsageError(f'{argv[0]}: {error}')
    if found.returncode:
        raise UsageError(f'{argv} exited {found.returncode}: {found.stderr.strip()}')
    return found.stdout.strip()


class Child:
    def __init__(self, name, argv, events, log, cwd, env=None, watch_exit=False):
        self.name, self.events = name, events
        with open(log, 'wb') as errors:
            self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors,
                                         cwd=cwd, env=env, start_new_session=True)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()
        if watch_exit:
            self.watcher = threading.Thread(target=self.watch, daemon=True)
            self.watcher.start()

    def watch(self):
        code = self.proc.wait()
        self.reader.join(SETTLE_EXIT_S)
        self.events.put((f'{self.name}-exit', code))

    def read(self):
        for line in self.proc.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            if isinstance(message, dict):
                self.events.put((self.name, message))
        self.events.put((self.name, None))

    def send(self, **message):
        try:
            self.proc.stdin.write((json.dumps(message) + '\n').encode())
            self.proc.stdin.flush()
        except (BrokenPipeError, ValueError):
            pass

    def wait(self, timeout):
        try:
            return self.proc.wait(timeout)
        except subprocess.TimeoutExpired:
            return None

    def stop(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(self.proc.pid, sig)
            except ProcessLookupError:
                pass
            self.wait(STOP_S)
        self.reader.join(STOP_S)
        try:
            self.proc.stdin.close()
        except BrokenPipeError:
            pass
        if not self.reader.is_alive():
            self.proc.stdout.close()


def own_descendants():
    return set(sample.descendants(sample.all_processes(), os.getpid()))


def kill_leftovers(before):
    deadline = time.monotonic() + STOP_S
    while (left := own_descendants() - before) and time.monotonic() < deadline:
        box.kill(left)
        for pid in left:
            try:
                os.waitpid(pid, 0)
            except ChildProcessError:
                pass


class Measurement(NamedTuple):
    kills: int
    sampling_error: str | None = None
    lookup_error: str | None = None


class Run:
    def __init__(self, box_kind, root, out, header, values, env, say, programs=(), size=box.DEFAULT_SIZE, embedded=False):
        self.size, self.embedded = size, embedded
        self.kind, self.root, self.out, self.say = box_kind, root, out, say
        self.programs = programs
        self.header, self.values, self.env = header, values, env
        self.agents = header['agents']
        self.events = queue.Queue()
        self.loadgen = self.adapter = self.sampler = self.group = self.limits = None
        self.socket_dir = self.unit = self.adapter_code = None
        self.pidfile = root / 'adapter.pid'
        self.allowed = os.sched_getaffinity(0)
        self.generator_cpus = self.allowed
        self.stage = 'start'
        self.playing = self.dead = self.exited_before_ready = False
        self.levels = []
        self.current = None

    def expect(self, kind, timeout, sealed=False, ignore=()):
        deadline = time.monotonic() + timeout
        while True:
            try:
                source, message = self.events.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                if kind == 'ready' and self.adapter.proc.poll() is not None:
                    self.adapter.watcher.join()
                    continue
                error = Invalid if kind == 'listening' else HarnessFailed
                raise error(f'no {kind!r} message within {timeout:.0f} s') from None
            if source == 'adapter-exit':
                self.adapter_code = message
                if not sealed:
                    self.adapter_gone(kind, message)
            elif source == 'loadgen':
                if message is None:
                    self.dead = True
                    raise Invalid(f'the load generator exited before {kind!r}')
                if message['type'] == kind:
                    return message
                if message['type'] == 'failed':
                    self.generator_failed(message)
                if message['type'] not in ('seeding', *ignore):
                    raise Invalid(f'the load generator sent {message["type"]!r} instead of {kind!r}')
            elif source == 'adapter' and kind == 'ready' and message and message.get('type') == 'ready':
                return message

    def adapter_gone(self, kind, code):
        if not self.pidfile.exists():
            raise Invalid(f'the {self.kind} box did not start the adapter (exit {code})')
        self.dead = True
        reason = f'adapter exited with code {code} before {kind!r}'
        self.loadgen.send(type='abort', reason=reason)
        if kind == 'ready':
            self.exited_before_ready = True
            tail = (self.out / 'adapter.log').read_text(errors='replace').splitlines()[-LOG_TAIL_LINES:]
            raise Invalid('\n'.join([f'{reason}; adapter.log ends:', *tail]))
        deadline = time.monotonic() + SETTLE_EXIT_S
        while True:
            try:
                source, message = self.events.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                break
            if source == 'loadgen' and message is None:
                raise Invalid(f'the load generator exited before {kind!r}; {reason}')
            if source == 'loadgen' and message['type'] == 'failed':
                if message.get('phase') != 'runner':
                    reason += f'; generator: {message.get("phase")}: {message.get("reason")}'
                    if message.get('phase') in INFRASTRUCTURE_PHASES:
                        raise Invalid(reason)
                break
        raise HarnessFailed(reason)

    def generator_failed(self, message):
        self.dead = True
        where = ''.join(f' {key} {message[key]}' for key in ('level', 'agent', 'turn', 'call') if key in message)
        reason = f'{message.get("phase")}:{where} {message.get("reason")}'
        error = Invalid if message.get('phase') in INFRASTRUCTURE_PHASES else HarnessFailed
        raise error(reason)

    def start(self):
        count = len(self.allowed) if self.kind == 'none' else len(self.allowed) - box.VCPUS
        if count < 1:
            raise Invalid(f'the {self.kind} box leaves no CPU for the load generator')
        self.loadgen = Child('loadgen', [
            self.values['loadgen'], 'run', '--plan', str(self.out / 'plan'), *self.values['profile_args'],
            '--out', str(self.out / 'ledger'), '--cpus', str(count)], self.events, self.out / 'loadgen.log', self.root)
        listening = self.expect('listening', LISTEN_S)
        if listening.get('version') != LEDGER_VERSION:
            raise UsageError(f"{self.values['loadgen']} writes ledger version {listening.get('version')}, "
                             f'not {LEDGER_VERSION}; delete it so that it is rebuilt')
        return listening

    def start_adapter(self, listening, argv):
        self.socket_dir = tempfile.mkdtemp(prefix='hb-', dir='/tmp')
        socket = f'{self.socket_dir}/s'
        config = self.root / 'config.json'
        config.write_text(json.dumps({
            'model_url': listening['url'], 'ca_file': listening['ca_file'], 'model': MODEL,
            'work_dir': str(self.root / 'work'), 'state_dir': str(self.root / 'state'), 'socket': socket,
            'agents': self.agents}))
        cpus = ()
        if self.kind == 'systemd':
            cpus = box.whole_cores(self.allowed, box.siblings_of)
            self.unit = f'harness-bench-{os.getpid()}-{time.monotonic_ns()}.scope'
        command = box.launch_command(self.kind, [*argv, '--config', str(config)], self.pidfile,
                                     cpus, self.unit, self.size)
        self.adapter = Child('adapter', command, self.events, self.out / 'adapter.log', self.root,
                             self.env, watch_exit=True)
        self.expect('ready', READY_S)
        return socket

    def enter_box(self):
        adapter = int(self.pidfile.read_text())
        if self.kind != 'none':
            leaf = box.cgroup_of(Path(f'/proc/{adapter}/cgroup').read_text())
            group, self.limits = box.read_limits(leaf, size=self.size)
            box.check_limits(self.limits, self.size)
            members = box.members(group)
            if adapter not in members:
                raise box.Refused(f'{group} does not hold the adapter')
            if {os.getpid(), self.loadgen.proc.pid} & members:
                raise box.Refused(f'{group} holds the runner or the load generator as well as the adapter')
            self.group = group
            self.generator_cpus = self.allowed - set(self.limits.cpus)
            if not self.generator_cpus:
                raise Invalid('no CPU outside the box for the load generator')
            box.set_affinity(self.loadgen.proc.pid, self.generator_cpus)
            box.set_affinity(os.getpid(), self.generator_cpus)
        self.sampler = sample.Sampler(self.out / 'samples.ndjson', adapter, (self.loadgen.proc.pid,), self.group,
                                      self.programs)

    def drive(self, argv):
        listening = self.start()
        socket = self.start_adapter(listening, argv)
        self.enter_box()
        self.stage = 'open'
        self.loadgen.send(type='attach', users={'socket': socket})
        self.expect('prepared', 120 + self.agents)
        self.loadgen.send(type='go')
        self.playing = True
        self.play()

    def play(self):
        levels = self.header['levels']
        settle_s, window_s = self.header['settle_ns'] / NS, self.header['max_window_ns'] / NS
        for index, agents in enumerate(levels):
            self.stage = f'level {index}'
            self.current = {'level': index, 'agents': agents, 'started_ns': time.monotonic_ns(),
                            'kills_before': self.sampler.oom_kills, 'start': self.sampler.sample('level')}
            if index:
                self.loadgen.send(type='next')
            opening = self.expect('level', LEVEL_S)
            if opening['level'] != index or opening['agents'] != agents:
                raise Invalid(f'the load generator opened level {opening["level"]} with {opening["agents"]} agents')
            if not index:
                self.sampler.timing_started()
            before = levels[index - 1] if index else 0
            history_s = HISTORY_S + HISTORY_PER_AGENT_S * (agents - before)
            invalid = []
            for attempt in range(1 + MAX_REPEATS):
                self.expect('measuring', history_s + settle_s)
                begin = self.sampler.sample('begin')
                measured = self.expect('measured', window_s + MARGIN_S)
                end = self.sampler.sample('end')
                rows = measurement_rows(self.out / 'ledger', measured)
                entry = self.judged(measured, rows, begin, end)
                if entry['outcome'] != 'invalid' or attempt == MAX_REPEATS:
                    break
                invalid.append(entry['reasons'])
                self.loadgen.send(type='repeat')
            entry['invalid_attempts'] = invalid
            self.add(entry)
            if entry['outcome'] != 'pass':
                return

    def judged(self, measured, rows, begin, end):
        current = self.current
        memory = self.memory()
        judgement = verdict.judge(measured, rows, memory, size=self.size)
        return {'level': current['level'], 'agents': current['agents'], **judgement, 'memory': memory,
                **level_rates(measured, begin, end), 'pressure': pressure_of(begin, end),
                'begin_ns': measured['begin_ns'], 'end_ns': measured['end_ns'], 'health': measured.get('health')}

    def memory(self):
        current = self.current
        since = [row for row in list(self.sampler.rows) if row['t_ns'] >= current['started_ns']]
        before = (current['start'] or {}).get('memory_peak', 0)
        kills = self.sampler.oom_kills - current['kills_before']
        return memory_of(since, current['agents'], self.embedded, kills, before)

    def add(self, entry):
        self.levels.append(entry)
        self.current = None
        self.say(entry)

    def break_level(self, outcome, reason):
        if self.current is None:
            index = len(self.levels)
            self.current = {'level': index, 'agents': self.header['levels'][index], 'started_ns': 0,
                            'kills_before': 0, 'start': None}
        used, reasons = {}, [reason]
        if self.sampler:
            try:
                self.sampler.sample('broke')
                used['memory'] = self.memory()
            except sample.Failed as error:
                outcome = 'invalid'
                if str(error) != reason:
                    reasons.append(str(error))
        observed = self.measurement()
        if observed.lookup_error:
            reasons.append(observed.lookup_error)
        self.add({'level': self.current['level'], 'agents': self.current['agents'],
                  **verdict.broken(outcome, reasons, observed.kills), **used})
        return observed.kills

    def finish(self):
        self.stage = 'drain'
        self.loadgen.send(type='stop')
        self.expect('drained', self.header['drain_ns'] / NS + MARGIN_S, ignore=('level', 'measuring', 'measured'))
        self.sampler.sample('drained')
        self.stage = 'seal'
        self.loadgen.send(type='seal')
        finished = self.expect('finished', FINISH_S, sealed=True)
        if self.loadgen.wait(FINISH_S) != 0:
            raise Invalid('the load generator did not exit cleanly')
        calls = finished.get('calls')
        if finished.get('status') != 'ok' or type(calls) is not int or calls < 0:
            raise Invalid('the load generator did not confirm a successful seal and call count')
        return calls

    def wait_adapter(self):
        self.adapter_code = self.adapter.wait(EXIT_S)
        if self.adapter_code != 0:
            raise HarnessFailed(f'adapter did not stop cleanly after the last close (exit {self.adapter_code})')

    def oom_kills(self):
        kills = self.sampler.oom_kills if self.sampler else 0
        if kills:
            return kills
        if self.unit:
            return int(box.systemd_oom(self.unit))
        if self.kind != 'slurm':
            return 0
        try:
            log = (self.out / 'adapter.log').read_text(errors='replace')
        except FileNotFoundError:
            return 0
        return int(slurm_oom(log))

    def measurement(self, confirmed_kills=0, sampling_error=None):
        try:
            kills = self.oom_kills()
        except (box.Refused, OSError, subprocess.SubprocessError, ValueError) as error:
            reason = f'checking for memory kills: {type(error).__name__}: {error}'
            return Measurement(confirmed_kills, sampling_error, reason)
        return Measurement(max(confirmed_kills, kills), sampling_error)

    def close(self, confirmed_kills, before):
        errors = []

        def cleanup(what, action, *args):
            try:
                return action(*args)
            except Exception as error:
                errors.append(f'{what}: {type(error).__name__}: {error}')

        if self.adapter and self.adapter_code is None:
            timeout = SETTLE_EXIT_S if self.stage != 'start' else 0
            self.adapter_code = cleanup('waiting for adapter', self.adapter.wait, timeout)
        try:
            sampling_error = self.sampler.stop() if self.sampler else None
        except Exception as error:
            sampling_error = sample.failure(error)
        if self.unit:
            measured = self.measurement(confirmed_kills, sampling_error)
        if self.adapter:
            cleanup('stopping adapter', self.adapter.stop)
        if self.group:
            cleanup(f'clearing {self.group}', lambda: box.kill(box.members(self.group)))
        if self.loadgen:
            cleanup('stopping load generator', self.loadgen.stop)
        if self.unit:
            for verb in ('stop', 'reset-failed'):
                cleanup(f'systemctl {verb}', box.systemctl, verb, self.unit)
        else:
            measured = self.measurement(confirmed_kills, sampling_error)
        if self.socket_dir:
            cleanup('removing socket directory', shutil.rmtree, self.socket_dir)
        cleanup('restoring CPU affinity', os.sched_setaffinity, 0, self.allowed)
        cleanup('stopping descendants', kill_leftovers, before)
        return measured, errors


def slurm_oom(log):
    return any(line.startswith(('slurmstepd:', 'srun:')) and re.search(r'oom.?kill|out of memory', line, re.IGNORECASE)
               or re.match(r'\[[\d:.T-]+\] error: .*\boom_kill event', line)
               for line in log.splitlines())


def attempt(action, *args):
    try:
        return action(*args), None
    except HarnessFailed as error:
        return None, ('fail', str(error))
    except (Invalid, box.Refused, sample.Failed) as error:
        return None, ('invalid', str(error))
    except OSError as error:
        return None, ('invalid', f'{type(error).__name__}: {error}')


def read_ndjson(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line]


def valid_step(row, agents):
    if not isinstance(row, dict) or type(row.get('agent')) is not int or not 0 <= row['agent'] < agents:
        return False
    kind = row.get('kind', '')
    if kind is not None and (not isinstance(kind, str) or not kind):
        return False
    if kind in (None, 'message') and row.get('sleep_ns') != 0:
        return False
    if 'sent_ns' not in row and (kind == 'message' or 'next_ns' in row):
        return False
    return (type(row.get('history', False)) is bool and 'sleep_ns' in row and
            all(type(row[key]) is int and 0 <= row[key] < 2**63
                for key in ('sleep_ns', 'sent_ns', 'next_ns') if key in row))


def measurement_rows(ledger, measured):
    name = measured.get('rows')
    if not isinstance(name, str) or not name:
        raise Invalid('the load generator reported no measurement file')
    try:
        rows = read_ndjson(ledger / name)
    except ValueError as error:
        raise Invalid(f'{name} contains invalid measurement data: {error}') from error
    replies = 0
    for number, row in enumerate(rows, 1):
        if not valid_step(row, measured['agents']):
            raise Invalid(f'{name} has an invalid measurement at row {number}')
        replies += verdict.reply_in_window(row, measured['begin_ns'], measured['end_ns'])
    calls = measured.get('calls')
    if type(calls) is not int or replies != calls:
        raise Invalid(f'{name} records {replies} replies in the window, the load generator reported {calls}')
    return rows


def call_rows(lines, agents, expected):
    opened, first_answers = set(), {}
    count = 0
    for count, line in enumerate(lines, 1):
        row = json.loads(line)
        if (not isinstance(row, dict) or row.get('kind', '') not in (None, 'shell', 'read', 'edit', 'shell_open') or
                row.get('proof') not in ('none', 'unproven', 'verified') or
                type(row.get('cutoff', False)) is not bool or
                any(type(row.get(key)) is not int or row[key] < 0 for key in ('agent', 'turn', 'call')) or
                row['agent'] >= agents):
            raise ValueError(f'invalid call at row {count}')
        agent = row['agent']
        if row['kind'] == 'shell_open':
            if (agent in opened or row.get('history') is not True or row['turn'] or row['call'] or
                    row.get('cutoff') or row['proof'] != 'verified'):
                raise ValueError(f'invalid shell setup at row {count}')
            opened.add(agent)
            continue
        if row.get('history') is True:
            if (row['kind'] is not None or row.get('cutoff') or row['proof'] != 'none' or
                    row['call'] > 1 or (row['turn'] and row['call'])):
                raise ValueError(f'invalid history answer at row {count}')
            if row['turn'] == 0:
                if agent in first_answers:
                    raise ValueError(f'duplicate first history answer at row {count}')
                first_answers[agent] = row['call']
        yield row
    if opened != {agent for agent, call in first_answers.items() if call == 1}:
        raise ValueError('shell setup and history answers do not match')
    if count != expected:
        raise ValueError(f'found {count} calls, the load generator reported {expected}')


def ledger_edits(ledger, sealed_calls, agents, edits):
    health = None
    path = ledger / 'run.json'
    try:
        record = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(record, dict):
            raise ValueError('expected a run record')
        health = record.get('health')
        if sealed_calls is None:
            return health, None, []
        if (record.get('status') != 'ok' or type(record.get('calls')) is not int or
                record['calls'] != sealed_calls):
            raise ValueError(f'expected a successful run with {sealed_calls} calls')
        path = ledger / 'calls.ndjson'
        with path.open(encoding='utf-8') as lines:
            latest = workload.latest_edits(edits, call_rows(lines, agents, sealed_calls))
        return health, latest, []
    except (OSError, ValueError) as error:
        return health, None, [f'{path.name}: {error}'] if sealed_calls is not None else []


def check_files(work, expected):
    wrong, errors = [], []
    for agent, path, data in expected:
        name = f'agent-{agent}/{path}'
        try:
            found = (work / name).read_bytes()
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            found = None
        except OSError as error:
            errors.append(f'{name}: {type(error).__name__}: {error}')
            continue
        if found != data:
            wrong.append(name)
    return wrong, errors


def memory_of(rows, agents, embedded, oom_kills, peak_before=0):
    sampled = max((row.get('memory_current', 0) for row in rows), default=0)
    peak = max((row.get('memory_peak', 0) for row in rows), default=0)
    peak = peak if peak > peak_before else sampled
    last = rows[-1] if rows else {}
    by_group = {name: {'peak_bytes': max((row['own_bytes_by_group'][name] for row in rows), default=0),
                       'current_bytes': last.get('own_bytes_by_group', {}).get(name, 0)} for name in sample.GROUPS}
    own = max((sum(row['own_bytes_by_group'].values()) for row in rows), default=0)
    holding = ('adapter', 'harness') if embedded else ('harness',)
    harness = max((sum(row['own_bytes_by_group'][name] for name in holding) for row in rows), default=0)
    return {'peak_bytes': peak, 'current_bytes': last.get('memory_current', 0), 'own_bytes': own,
            'harness_bytes': harness, 'per_agent_bytes': harness // agents, 'own_bytes_by_group': by_group,
            'oom_kills': oom_kills}


def growth(begin, end, key):
    if not begin or not end or key not in begin or key not in end:
        return None
    return end[key] - begin[key]


def pressure_of(begin, end):
    found = {}
    for kind in ('cpu', 'memory', 'io'):
        key = f'{kind}_pressure'
        if begin and end and key in begin and key in end:
            found[kind] = {name: end[key][name] - begin[key][name]
                           for name in end[key] if name.endswith('_total_us')}
    return found


def level_rates(measured, begin, end):
    window_s = (measured['end_ns'] - measured['begin_ns']) / NS
    calls_per_s = measured['calls'] / window_s if window_s > 0 else None
    interval_s = (end['t_ns'] - begin['t_ns']) / NS if begin and end else None
    writes = growth(begin, end, 'io_write_bytes')
    cpu = vcpus = per_call = writes_per_s = None
    if interval_s is not None and interval_s > 0:
        cpu = {name: (end['cpu_s'][name] - begin['cpu_s'][name]) / interval_s for name in sample.GROUPS}
        vcpus = sum(cpu.values())
        if calls_per_s:
            per_call = {name: rate * 1000 / calls_per_s for name, rate in {**cpu, 'total': vcpus}.items()}
        if writes is not None:
            writes_per_s = writes / interval_s
    return {'window_s': window_s, 'calls_per_s': calls_per_s, 'counter_interval_s': interval_s,
            'vcpus_used': vcpus, 'vcpus_by_group': cpu, 'cpu_ms_per_call': per_call,
            'disk_write_bytes': writes, 'disk_write_bytes_per_s': writes_per_s}


def concluded(levels, wrong, planned, errors=()):
    if wrong:
        return {'outcome': 'fail', 'passed': 0, 'broke_at': planned[0], 'broke_rule': 'correct', 'invalid_at': None,
                'reasons': [f'{len(wrong)} files differ from the plan, first {wrong[:5]}', *errors], 'files_wrong': True}
    if errors:
        return {'outcome': 'invalid', 'passed': 0, 'broke_at': None, 'broke_rule': None, 'invalid_at': levels[-1]['agents'],
                'reasons': errors, 'files_wrong': False}
    broke = next((one for one in levels if one['outcome'] == 'fail'), None)
    invalid = next((one for one in levels if one['outcome'] == 'invalid'), None)
    passed = max((one['agents'] for one in levels if one['outcome'] == 'pass'), default=0)
    ended = broke or invalid
    return {'outcome': ended['outcome'] if ended else 'pass', 'passed': passed,
            'broke_at': broke['agents'] if broke else None,
            'broke_rule': broke['failed'][0] if broke else None,
            'invalid_at': invalid['agents'] if invalid else None,
            'reasons': ended['reasons'] if ended else [], 'files_wrong': False}


def run(harness, levels, seed, box_kind, out, settings=None, state_root=None, bin_dir=None, keep=False,
        timing=None, say=lambda level: None, size=box.DEFAULT_SIZE, hold=False):
    if box_kind not in box.KINDS:
        raise UsageError(f'unknown box {box_kind!r}')
    if box_kind == 'systemd' and os.geteuid() != 0:
        raise UsageError('the systemd box needs root')
    rollup = Path('/proc/self/smaps_rollup')
    try:
        check_rollup(sample.optional_text(rollup))
    except OSError as error:
        raise UsageError(f'{rollup} cannot be read: {error}') from error
    try:
        measured = {'window': workload.HOLD_S, 'max_window': workload.HOLD_S} if hold else {}
        header, rows = workload.plan(levels, seed, **{**measured, **(timing or {})})
    except ValueError as error:
        raise UsageError(str(error))
    manifest = load_manifest(harness)
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    bin_dir = Path(bin_dir).resolve() if bin_dir else out / 'bin'
    if any(path != bin_dir for path in out.iterdir()):
        raise UsageError(f'{out} is not empty; every run needs a fresh directory')
    state_root = Path(state_root).resolve() if state_root else out / 'state'
    state_root.mkdir(parents=True, exist_ok=True)
    host = host_description(state_root)
    unofficial = []
    if box_kind == 'none':
        unofficial.append('the none box sets no limit')
    if timing:
        unofficial.append('shortened times')
    if host['state_filesystem'] in REFUSED_FILESYSTEMS:
        if not unofficial:
            raise UsageError(f"--state-root is on {host['state_filesystem']}; use a real disk")
        unofficial.append(f"state on {host['state_filesystem']}")
    values = programs(manifest, bin_dir, settings or {})

    root = Path(tempfile.mkdtemp(prefix='run-', dir=state_root))
    for name in ('work', 'state', 'home'):
        (root / name).mkdir()
    values['profile_args'] = profile_args(manifest, root / 'work')
    env = environment(root / 'home')
    version = version_of(manifest, values, env)
    (out / 'plan').mkdir()
    edits = {}
    digest = write_plan(out / 'plan', header, workload.noting_edits(rows, edits))
    for agent, path, data in workload.files(header['agents'], seed):
        target = root / 'work' / f'agent-{agent}' / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)

    ctypes.CDLL(None, use_errno=True).prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)
    before = own_descendants()
    session = Run(box_kind, root, out, header, values, env, say, harness_programs(manifest, values), size,
                  manifest['embedded'])
    confirmed_kills = 0
    sealed_calls = drain_fault = None
    try:
        _, fault = attempt(session.drive, fill(manifest['adapter'], values))
        if fault:
            confirmed_kills = session.break_level(*fault)
        if session.playing and not session.dead:
            sealed_calls, drain_fault = attempt(session.finish)
            if drain_fault is None:
                _, drain_fault = attempt(session.wait_adapter)
    finally:
        measurement, cleanup_errors = session.close(confirmed_kills, before)

    reached = session.levels
    provisional = reached[-1]
    reached[-1] = verdict.settle(provisional, drain_fault, measurement, session.adapter_code)
    opened = max(one['agents'] for one in reached)
    health, latest, errors = ledger_edits(out / 'ledger', sealed_calls, opened, edits)
    wrong = []
    if latest is not None:
        wrong, errors = check_files(root / 'work', workload.files(opened, seed, latest))
    result = {
        'format': RESULT_FORMAT, 'harness': manifest['name'], 'version': version, 'seed': seed, 'levels_planned': header['levels'],
        'hold': hold,
        'embedded': manifest['embedded'],
        'official': not unofficial, 'unofficial_reasons': unofficial,
        **concluded(reached, wrong, header['levels'], errors),
        'exited_before_ready': session.exited_before_ready,
        'files_checked': latest is not None and not errors, 'drain_error': drain_fault and drain_fault[1],
        'stage_reached': session.stage,
        'settle_s': header['settle_ns'] / NS, 'window_s': header['window_ns'] / NS,
        'min_calls': header['min_calls'], 'max_window_s': header['max_window_ns'] / NS,
        'process_groups': sample.RULE,
        'size': size.record,
        'box': {'kind': box_kind, 'cpus': list(session.limits.cpus) if session.limits else None,
                'memory_max': session.limits.memory_max if session.limits else None,
                'swap_max': session.limits.swap_max if session.limits else None,
                'generator_cpus': sorted(session.generator_cpus)},
        'adapter_exit': session.adapter_code, 'run_health': health,
        'persistence': manifest['persistence'], 'settings': manifest['settings'],
        'host': host, 'commit': git_commit(), 'plan_digest': digest, 'levels': reached,
    }
    if cleanup_errors:
        result['cleanup_errors'] = cleanup_errors

    def discard_files():
        if keep or result['broke_rule'] == 'correct' or result['outcome'] == 'invalid':
            return
        shutil.rmtree(root)
        if state_root == out / 'state':
            state_root.rmdir()
        shutil.rmtree(out / 'plan')

    (out / 'result.json').write_text(json.dumps(result, indent=1) + '\n')
    try:
        if reached[-1] != provisional:
            say(reached[-1])
    except BaseException as error:
        try:
            discard_files()
        except OSError as cleanup:
            error.add_note(f'cleanup failed: {type(cleanup).__name__}: {cleanup}')
        raise
    discard_files()
    return result
