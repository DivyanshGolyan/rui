import os
import signal
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import NamedTuple

THREADS_PER_CORE = 2
MEMORY_PER_VCPU = 2 << 30
KINDS = ('slurm', 'systemd', 'none')
CGROUP_ROOT = Path('/sys/fs/cgroup')
CPU_ROOT = Path('/sys/devices/system/cpu')


class Refused(Exception):
    pass


@dataclass(frozen=True)
class Size:
    vcpus: int

    @property
    def cores(self):
        return self.vcpus // THREADS_PER_CORE

    @property
    def memory_bytes(self):
        return self.vcpus * MEMORY_PER_VCPU

    @property
    def label(self):
        return f'{self.vcpus}vcpu/{self.memory_bytes >> 30}GiB'

    def record(self):
        return {'vcpus': self.vcpus, 'memory_bytes': self.memory_bytes}


SIZES = (Size(2), Size(4))


class Limits(NamedTuple):
    memory_max: int | None
    swap_max: int | None
    cpus: tuple
    cores: tuple


def parse_cpus(text):
    cpus = set()
    for part in text.strip().split(','):
        if part:
            first, _, last = part.partition('-')
            cpus.update(range(int(first), int(last or first) + 1))
    return tuple(sorted(cpus))


def siblings_of(cpu, cpu_root=CPU_ROOT):
    return parse_cpus((Path(cpu_root) / f'cpu{cpu}/topology/thread_siblings_list').read_text())


def whole_cores(allowed, siblings, count):
    chosen = set()
    for cpu in sorted(allowed, reverse=True):
        core = siblings(cpu)
        if len(core) == THREADS_PER_CORE and set(core) <= set(allowed):
            chosen.add(core)
        if len(chosen) == count:
            return tuple(sorted(thread for core in chosen for thread in core))
    raise Refused(f'fewer than {count} physical cores with {THREADS_PER_CORE} allowed threads '
                  f'among CPUs {sorted(allowed)}')


def wrap(command, pidfile):
    return ['/bin/sh', '-c', 'echo $$ >"$0"; exec "$@"', str(pidfile), *command]


def launch_command(kind, size, command, pidfile, cpus=(), unit=None):
    wrapped = wrap(command, pidfile)
    if kind == 'none':
        return wrapped
    if kind == 'systemd':
        return ['systemd-run', '--scope', '--quiet', f'--unit={unit}', '-p', f'MemoryMax={size.memory_bytes >> 20}M',
                '-p', 'MemorySwapMax=0', '-p', f"AllowedCPUs={','.join(map(str, cpus))}", '--', *wrapped]
    if kind == 'slurm':
        return ['srun', '--exact', '-N1', '-n1', f'-c{size.vcpus}', f'--mem={size.memory_bytes >> 20}M', '--cpu-bind=cores',
                '--kill-on-bad-exit', '--quiet', '--', *wrapped]
    raise ValueError(f'unknown box {kind!r}')


def cgroup_of(text, root=CGROUP_ROOT):
    for line in text.splitlines():
        if line.startswith('0::'):
            return Path(root) / line[3:].lstrip('/')
    raise Refused('the adapter is not in a cgroup v2 group')


def read_value(path):
    try:
        text = Path(path).read_text().strip()
    except FileNotFoundError:
        return None
    return None if text == 'max' else int(text)


def lineage(group, root=CGROUP_ROOT):
    root = Path(root)
    while group != root and root in group.parents:
        yield group
        group = group.parent


def limit_group(leaf, size, root=CGROUP_ROOT):
    found = {group: read_value(group / 'memory.max') for group in (*lineage(leaf, root), Path(root))}
    limited = [group for group in lineage(leaf, root) if found[group] == size.memory_bytes]
    tighter = any(limit is not None and limit < size.memory_bytes for limit in found.values())
    if tighter or not limited:
        shown = {str(group): limit for group, limit in found.items()}
        wrong = 'a cgroup around the adapter limits memory below' if tighter else 'no cgroup around the adapter limits memory to'
        raise Refused(f'{wrong} {size.memory_bytes} bytes: {shown}')
    return limited[-1]


def read_limits(leaf, size, root=CGROUP_ROOT, cpu_root=CPU_ROOT, swaps=Path('/proc/swaps')):
    group = limit_group(leaf, size, root)
    swap = read_value(group / 'memory.swap.max')
    if not (group / 'memory.swap.max').exists() and len(Path(swaps).read_text().splitlines()) <= 1:
        swap = 0
    cpusets = (path / 'cpuset.cpus.effective' for path in lineage(leaf, root))
    cpus = next((parse_cpus(path.read_text()) for path in cpusets if path.exists()), ())
    cores = tuple(sorted({siblings_of(cpu, cpu_root) for cpu in cpus}))
    return group, Limits(read_value(group / 'memory.max'), swap, cpus, cores)


def check_limits(limits, size):
    wrong = []
    if limits.memory_max != size.memory_bytes:
        wrong.append(f'memory.max is {limits.memory_max}, not {size.memory_bytes}')
    if limits.swap_max != 0:
        wrong.append(f'memory.swap.max is {limits.swap_max}, not 0')
    whole = (len(limits.cores) == size.cores and all(len(core) == THREADS_PER_CORE for core in limits.cores)
             and sorted(thread for core in limits.cores for thread in core) == list(limits.cpus))
    if not whole:
        wrong.append(f'CPUs {list(limits.cpus)} are not every thread of {size.cores} physical core(s) '
                     f'(their cores {[list(core) for core in limits.cores]})')
    if wrong:
        raise Refused('; '.join(wrong))


def set_affinity(pid, cpus):
    seen = set()
    while True:
        threads = {int(name) for name in os.listdir(f'/proc/{pid}/task')} - seen
        if not threads:
            return
        for thread in threads:
            try:
                os.sched_setaffinity(thread, cpus)
            except ProcessLookupError:
                pass
        seen |= threads


def members(group):
    pids = []
    for path in Path(group).rglob('cgroup.procs'):
        try:
            pids += map(int, path.read_text().split())
        except OSError:
            pass
    return pids


def kill(pids, sig=signal.SIGKILL):
    for pid in pids:
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass


def systemd_oom(unit):
    shown = subprocess.run(['systemctl', 'show', unit, '-p', 'Result', '--value'], capture_output=True, text=True)
    return shown.stdout.strip() == 'oom-kill'


def systemd_remove(unit):
    for verb in ('stop', 'reset-failed'):
        subprocess.run(['systemctl', verb, unit], capture_output=True, timeout=60)
