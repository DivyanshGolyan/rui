import json
import os
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from typing import NamedTuple

from bench import box
from bench.ledger import NS

GROUPS = ('adapter', 'harness', 'commands')
RULE = ('adapter is the process the box started; harness is every other process alive when the first level started, '
        'or running the same executable as one of those or a program in the manifest\'s harness_programs; '
        'commands are all the rest; an adapter or harness process keeps its CPU time after it exits, '
        'except what it spent after its last sample, which counts as commands')
TICKS = os.sysconf('SC_CLK_TCK')
SAMPLE_NS = NS
EVENTS_WAIT_S = 0.1


class Failed(Exception):
    pass


def failure(error):
    return f'sampling failed: {type(error).__name__}: {error}'


class Process(NamedTuple):
    pid: int
    ppid: int
    exe: str
    own_s: float
    reaped_s: float
    start_ticks: int = 0


def parse_stat(text):
    head, _, tail = text.rpartition(')')
    fields = tail.split()
    utime, stime, cutime, cstime = (int(value) / TICKS for value in fields[11:15])
    return int(head.split(' ', 1)[0]), int(fields[1]), utime + stime, cutime + cstime, int(fields[19])


def read_stat(pid):
    try:
        pid, ppid, own, reaped, start = parse_stat(Path(f'/proc/{pid}/stat').read_text())
    except (FileNotFoundError, ProcessLookupError):
        return None
    return Process(pid, ppid, '', own, reaped, start)


def identify(process):
    try:
        exe = os.readlink(f'/proc/{process.pid}/exe')
    except (FileNotFoundError, ProcessLookupError):
        return process
    return process._replace(exe=exe)


def all_processes():
    found = (read_stat(int(name)) for name in os.listdir('/proc') if name.isdigit())
    return {process.pid: process for process in found if process}


def descendants(table, root):
    children = {}
    for process in table.values():
        children.setdefault(process.ppid, []).append(process.pid)
    found, stack = [], [root]
    while stack:
        for child in children.get(stack.pop(), ()):
            found.append(child)
            stack.append(child)
    return found


def classify(processes, adapter, harness_pids, harness_exes, harness_programs=()):
    groups = {name: [] for name in GROUPS}
    for process in processes:
        if process.pid == adapter:
            groups['adapter'].append(process)
        elif (harness_pids is None or process.pid in harness_pids or process.exe and process.exe in harness_exes
              or process.exe in harness_programs or os.path.basename(process.exe) in harness_programs):
            groups['harness'].append(process)
        else:
            groups['commands'].append(process)
    return groups


class CpuAccount:
    def __init__(self):
        self.seen = {}

    def spent(self, groups, usage_s=None):
        present, command_s = set(), 0.0
        for name, processes in groups.items():
            for process in processes:
                key = process.pid, process.start_ticks
                present.add(key)
                if name != 'commands':
                    self.seen[key] = name, process.own_s
                elif not process.exe and key in self.seen:
                    self.seen[key] = self.seen[key][0], process.own_s
                    command_s += process.reaped_s
                else:
                    self.seen.pop(key, None)
                    command_s += process.own_s + process.reaped_s
        spent = {name: sum(own for group, own in self.seen.values() if group == name)
                 for name in ('adapter', 'harness')}
        if usage_s is None:
            command_s += sum(process.reaped_s for process in groups['adapter'] + groups['harness'])
            command_s -= sum(own for key, (group, own) in self.seen.items()
                             if group == 'harness' and key not in present)
        else:
            command_s = usage_s - spent['adapter'] - spent['harness']
        spent['commands'] = max(0.0, command_s)
        return spent


def parse_keyed(text):
    return {key: int(value) for key, value in (line.split() for line in text.splitlines())}


def parse_pressure(text):
    found = {}
    for line in text.splitlines():
        kind, *pairs = line.split()
        values = dict(pair.split('=') for pair in pairs)
        found[f'{kind}_avg10'] = float(values['avg10'])
        found[f'{kind}_total_us'] = int(values['total'])
    return found


def parse_write_bytes(text):
    return sum(int(pair[7:]) for pair in text.split() if pair.startswith('wbytes='))


def parse_rollup(text):
    values = {line.split(':')[0]: int(line.split()[1]) * 1024 for line in text.splitlines()[1:]}
    return values['Pss'], values['Pss_Anon'] + values['Pss_Shmem'], values['Private_Dirty']


def rollup(pid):
    try:
        return parse_rollup(Path(f'/proc/{pid}/smaps_rollup').read_text())
    except (FileNotFoundError, ProcessLookupError):
        return 0, 0, 0


def optional_text(path):
    try:
        return path.read_text()
    except FileNotFoundError:
        return None


def cgroup_sample(group):
    with box.while_present(group):
        memory = parse_keyed((group / 'memory.stat').read_text())
        cpu = parse_keyed((group / 'cpu.stat').read_text())
        row = {'memory_current': int((group / 'memory.current').read_text()), 'anon': memory['anon'], 'file': memory['file']}
        row.update({key: cpu[key] for key in ('usage_usec', 'user_usec', 'system_usec')})
        if (text := optional_text(group / 'memory.peak')) is not None:
            row['memory_peak'] = int(text)
        for kind in ('cpu', 'memory', 'io'):
            if (text := optional_text(group / f'{kind}.pressure')) is not None:
                row[f'{kind}_pressure'] = parse_pressure(text)
        if (text := optional_text(group / 'io.stat')) is not None:
            row['io_write_bytes'] = parse_write_bytes(text)
        return row


class Sampler:
    def __init__(self, path, adapter, excluded=(), group=None, harness_programs=()):
        self.adapter, self.excluded, self.group = adapter, set(excluded), group
        self.harness_programs = set(harness_programs)
        self.rows = []
        self.harness_pids, self.harness_exes = None, set()
        self.cpu = CpuAccount()
        self.oom_kills = 0
        self.error = None
        self.lock = threading.Lock()
        self.stopping = threading.Event()
        self.file = open(path, 'w', encoding='utf-8')
        self.thread = threading.Thread(target=self.loop, daemon=True)
        self.thread.start()

    def processes(self):
        if self.group:
            found = (read_stat(pid) for pid in box.members(self.group))
        else:
            table = all_processes()
            skipped = set(self.excluded)
            for pid in self.excluded:
                skipped.update(descendants(table, pid))
            found = (table[pid] for pid in descendants(table, os.getpid()) if pid not in skipped)
        return [identify(process) for process in found if process]

    @contextmanager
    def observation(self):
        with self.lock:
            if self.error is not None:
                raise Failed(self.error)
            try:
                yield
            except Exception as error:
                self.error = failure(error)
                raise Failed(self.error) from error

    def timing_started(self):
        with self.observation():
            alive = [process for process in self.processes() if process.pid != self.adapter]
            self.harness_pids = {process.pid for process in alive}
            self.harness_exes = {process.exe for process in alive if process.exe}

    def sample(self, mark=None):
        with self.observation():
            return self.take(mark)

    def take(self, mark):
        row = {'t_ns': time.monotonic_ns()}
        if mark:
            row['mark'] = mark
        if self.group:
            events = self.read_events()
            if events is None:
                return None
            row.update(events)
        groups = classify(self.processes(), self.adapter, self.harness_pids, self.harness_exes,
                          self.harness_programs)
        if not any(groups.values()):
            return None
        if self.group:
            counters = cgroup_sample(self.group)
            if counters is None:
                return None
            row.update(counters)
        memory = {name: [rollup(process.pid) for process in groups[name]] for name in GROUPS}
        usage = row['usage_usec'] / 1e6 if self.group else None
        row['cpu_s'] = self.cpu.spent(groups, usage)
        row['own_bytes_by_group'] = {name: sum(one[1] for one in memory[name]) for name in GROUPS}
        row['processes'] = {name: len(groups[name]) for name in GROUPS}
        if not self.group:
            every = [one for name in GROUPS for one in memory[name]]
            row['memory_current'] = sum(one[0] for one in every)
            row['anon'] = sum(one[2] for one in every)
        self.rows.append(row)
        self.file.write(json.dumps(row, separators=(',', ':')) + '\n')
        return row

    def read_events(self):
        with box.while_present(self.group):
            events = parse_keyed((self.group / 'memory.events').read_text())
            self.oom_kills = max(self.oom_kills, events['oom_kill'])
            return {'oom': events['oom'], 'oom_kill': events['oom_kill']}

    def loop(self):
        due = time.monotonic_ns()
        while not self.stopping.is_set():
            now = time.monotonic_ns()
            try:
                if now >= due:
                    self.sample()
                    due = now + SAMPLE_NS
                elif self.group:
                    with self.observation():
                        self.read_events()
            except Failed:
                return
            wait = (due - time.monotonic_ns()) / NS
            self.stopping.wait(max(0.0, min(wait, EVENTS_WAIT_S)))

    def stop(self):
        self.stopping.set()
        self.thread.join()
        try:
            self.file.close()
        except OSError as error:
            self.error = self.error or failure(error)
        return self.error
