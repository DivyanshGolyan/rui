import json
import os
import threading
import time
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


def read_process(pid):
    try:
        pid, ppid, own, reaped, start = parse_stat(Path(f'/proc/{pid}/stat').read_text())
    except (FileNotFoundError, ProcessLookupError):
        return None
    try:
        exe = os.readlink(f'/proc/{pid}/exe')
    except OSError:
        exe = ''
    return Process(pid, ppid, exe, own, reaped, start)


def all_processes():
    found = (read_process(int(name)) for name in os.listdir('/proc') if name.isdigit())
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
    if not values:
        return 0, 0, 0
    return values['Pss'], values['Pss_Anon'] + values['Pss_Shmem'], values['Private_Dirty']


def rollup(pid):
    try:
        return parse_rollup(Path(f'/proc/{pid}/smaps_rollup').read_text())
    except (FileNotFoundError, ProcessLookupError):
        return 0, 0, 0


def read_text(path):
    try:
        return Path(path).read_text()
    except OSError:
        return None


def cgroup_sample(group):
    row = {}
    for key, name in (('memory_current', 'memory.current'), ('memory_peak', 'memory.peak')):
        text = read_text(group / name)
        if text is not None:
            row[key] = int(text)
    if (text := read_text(group / 'memory.stat')) is not None:
        stat = parse_keyed(text)
        row.update(anon=stat['anon'], file=stat['file'])
    if (text := read_text(group / 'memory.events')) is not None:
        events = parse_keyed(text)
        row.update(oom=events['oom'], oom_kill=events['oom_kill'])
    if (text := read_text(group / 'cpu.stat')) is not None:
        stat = parse_keyed(text)
        row.update({key: stat[key] for key in ('usage_usec', 'user_usec', 'system_usec')})
    for kind in ('cpu', 'memory', 'io'):
        if (text := read_text(group / f'{kind}.pressure')) is not None:
            row[f'{kind}_pressure'] = parse_pressure(text)
    if (text := read_text(group / 'io.stat')) is not None:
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
        self.wake = threading.Event()
        self.stopping = False
        self.file = open(path, 'w', encoding='utf-8')
        self.thread = threading.Thread(target=self.loop, daemon=True)
        self.thread.start()

    def processes(self):
        if self.group:
            found = (read_process(pid) for pid in box.members(self.group))
            return [process for process in found if process]
        table = all_processes()
        skipped = set(self.excluded)
        for pid in self.excluded:
            skipped.update(descendants(table, pid))
        return [table[pid] for pid in descendants(table, os.getpid()) if pid not in skipped]

    def timing_started(self):
        with self.lock:
            alive = [process for process in self.processes() if process.pid != self.adapter]
            self.harness_pids = {process.pid for process in alive}
            self.harness_exes = {process.exe for process in alive if process.exe}

    def sample(self, mark=None):
        with self.lock:
            if self.error is None:
                try:
                    return self.take(mark)
                except Exception as error:
                    self.error = error
            raise Failed(f'sampling failed: {type(self.error).__name__}: {self.error}') from self.error

    def take(self, mark):
        row = {'t_ns': time.monotonic_ns()}
        if mark:
            row['mark'] = mark
        groups = classify(self.processes(), self.adapter, self.harness_pids, self.harness_exes,
                          self.harness_programs)
        if not any(groups.values()):
            return None
        if self.group:
            row.update(cgroup_sample(self.group))
            self.oom_kills = max(self.oom_kills, row.get('oom_kill', 0))
        memory = {name: [rollup(process.pid) for process in groups[name]] for name in GROUPS}
        usage = row.get('usage_usec')
        row['cpu_s'] = self.cpu.spent(groups, None if usage is None else usage / 1e6)
        row['own_bytes_by_group'] = {name: sum(one[1] for one in memory[name]) for name in GROUPS}
        row['processes'] = {name: len(groups[name]) for name in GROUPS}
        if not self.group:
            every = [one for name in GROUPS for one in memory[name]]
            row['memory_current'] = sum(one[0] for one in every)
            row['anon'] = sum(one[2] for one in every)
        self.rows.append(row)
        self.file.write(json.dumps(row, separators=(',', ':')) + '\n')
        return row

    def watch_events(self):
        if self.group and (text := read_text(self.group / 'memory.events')) is not None:
            self.oom_kills = max(self.oom_kills, parse_keyed(text)['oom_kill'])

    def loop(self):
        due = time.monotonic_ns()
        while not self.stopping:
            now = time.monotonic_ns()
            self.watch_events()
            if now >= due:
                try:
                    self.sample()
                except Failed:
                    return
                due = now + SAMPLE_NS
            wait = (due - time.monotonic_ns()) / NS
            self.wake.wait(max(0.0, min(wait, EVENTS_WAIT_S)))

    def stop(self):
        self.stopping = True
        self.wake.set()
        self.thread.join()
        self.file.close()
