
from dataclasses import dataclass
import re

from docs_only import ChangeKind
from qualification import pack_promotion_callers, pair_promotion_clients, pair_promotion_processes, shards, split_build


_UNSET = object()
from select_tests import ISOLATED_EXECUTION_TARGETS, PROMOTION_CORE_TARGETS, PROMOTION_EXTRA_TARGETS, live_mysql_suites, normalize

MAIN_UNIT_CACHE_TARGETS = frozenset({"test", "test-native", "test-store"})


@dataclass(frozen=True)
class Plan:
    outputs: dict
    selection: dict


def plan(selection: dict, *, event_name: str, draft: bool, promotion: bool,
         change_kind: ChangeKind, compile_only: bool = False, linux_targets=_UNSET, native_targets=_UNSET,
         full_selection: bool = False, carried=()) -> Plan:
    if promotion and compile_only:
        raise ValueError('A promotion runs its suites; a compile-only build runs none')
    p = dict(selection)
    kind = change_kind if event_name == 'pull_request' else ChangeKind.NORMAL
    if any(p[key] for key in ('targets', 'native_targets', 'native_required', 'mac_required', 'upgrade_required',
                              'server_targets', 'cache_execution_checks', 'typecheck_macos', 'linux_memory_checks',
                              'manual_checks')) or p.get('unit_compile_required', False):
        kind = ChangeKind.NORMAL
    p['change_kind'] = kind.value
    draft_run = event_name == 'pull_request' and draft
    p['draft_run'] = draft_run
    if event_name != 'pull_request' or promotion:
        p['policy_skips'] = []
    ready_pr = event_name == 'pull_request' and not draft_run
    compile_instead = p.get('compile_instead', []) if ready_pr else []
    focused_diagnostic = event_name == 'workflow_dispatch' and not (full_selection or promotion or compile_only)
    quarantine = ('promotion' if promotion
                  else 'admission' if p['retry'] else 'off')
    if draft_run or kind == ChangeKind.DOCUMENTATION:
        p['targets'] = []
        p['native_targets'] = []
        p['server_targets'] = []
        p['cache_execution_checks'] = False
        p['typecheck_macos'] = False
        p['linux_memory_checks'] = False
        p['retry'] = False
        quarantine = 'off' if draft_run else quarantine
    elif compile_only:
        p['targets'] = ['check', 'test-logic']
        p['native_targets'] = []
        p['server_targets'] = []
        p['cache_execution_checks'] = False
        p['typecheck_macos'] = True
        p['linux_memory_checks'] = False
        p['retry'] = False
        quarantine = 'off'
    elif promotion:
        core = set(PROMOTION_CORE_TARGETS)
        p['targets'] = sorted(normalize(set(p['targets']) | core) | PROMOTION_EXTRA_TARGETS)
        p['targets'] = sorted(set(p['targets']) | live_mysql_suites(p['targets'], p['mysql_suites']))
        p['native_targets'] = sorted(normalize(set(p['native_targets']) | core))
        p['typecheck_macos'] = False
        p['retry'] = False
    elif ready_pr:
        if compile_instead:
            p['fast_targets'] = [target for target in p['fast_targets'] if target == 'deep-modules']
            p['reasons'] = ['Generated statement table alone: compile rui and the unit binaries, run deep-modules and no suite']
        p['carried'] = sorted(set(carried) & set(p['fast_targets']))
        p['targets'] = [target for target in p['fast_targets'] if target not in p['carried']]
        p['native_targets'] = []
        p['cache_execution_checks'] = False
        p['typecheck_macos'] = False
        p['linux_memory_checks'] = False
        p['retry'] = False
    else:
        p['native_targets'] = []
        if focused_diagnostic:
            p['targets'] = list(p['fast_targets'])
            p['retry'] = False
            quarantine = 'off'
    for field, targets in (('targets', linux_targets), ('native_targets', native_targets)):
        if targets is _UNSET:
            continue
        if event_name != 'workflow_dispatch' or promotion or compile_only:
            raise ValueError('Diagnostic targets require a manual acceptance run')
        if (not isinstance(targets, list) or not targets
                or any(not isinstance(target, str) or not re.fullmatch(r'[a-z][a-z0-9-]*', target)
                       for target in targets)
                or len(set(targets)) != len(targets)):
            raise ValueError('Diagnostic targets must be a nonempty array of distinct target names')
        p[field] = list(targets)
        p['retry'] = False
        quarantine = 'off'
    if focused_diagnostic or linux_targets is not _UNSET:
        p['cache_execution_checks'] = False
        p['typecheck_macos'] = False
        p['linux_memory_checks'] = False
    p['native_required'] = bool(p['native_targets'])
    pr_job = ((ready_pr and kind == ChangeKind.NORMAL)
              or (focused_diagnostic and linux_targets is _UNSET and native_targets is _UNSET and bool(p['targets'])))
    compile_targets = list(p['targets'])
    if pr_job and p.get('unit_compile_required', False):
        if not {'test', 'check', 'check-full'} & set(compile_targets):
            compile_targets = sorted(set(compile_targets) | {'test'})
    if compile_instead:
        compile_targets = sorted(set(compile_targets) | set(compile_instead))
    p['linux_compile_targets'] = compile_targets
    live_mysql = pr_job and bool(p.get('mysql_migration', False)) and 'test-store' in p['targets']
    pr_fused = (ready_pr and pr_job and bool(p['targets']) and compile_targets == p['targets']
                and not ISOLATED_EXECUTION_TARGETS.intersection(p['targets'])
                and not live_mysql)
    linux_matrix = shards([] if pr_job else p['targets'], mysql_suites=p['mysql_suites'])
    if promotion:
        linux_matrix = pair_promotion_clients(linux_matrix)
        linux_matrix = pair_promotion_processes(pack_promotion_callers(linux_matrix))
    outputs = dict(
        pr_job=pr_job,
        pr_fused=pr_fused,
        pr_mysql_migration=live_mysql,
        pr_mysql_tests=' '.join(p.get('mysql_tests', [])) if live_mysql else '',
        pr_setup_targets=sorted(set(p['targets']) | set(compile_targets)) if pr_job else [],
        pr_unit_cache=pr_job and bool(compile_targets) and set(compile_targets) <= MAIN_UNIT_CACHE_TARGETS,
        change_kind=kind.value,
        draft_run=draft_run,
        targets=p['targets'],
        carried=p.get('carried', []),
        linux_compile_targets=compile_targets,
        native_targets=p['native_targets'],
        linux_matrix=linux_matrix,
        linux_split=not pr_job and split_build(compile_targets),
        macos_matrix=shards(p['native_targets'], 'macos', mysql_suites=p['mysql_suites'],
                            split_native_full=promotion or native_targets is not _UNSET),
        native=p['native_required'],
        retry=p['retry'],
        quarantine=quarantine,
        linux_memory=p['linux_memory_checks'],
        cache_execution=p['cache_execution_checks'],
        typecheck_macos=p['typecheck_macos'],
        policy_skips=p['policy_skips'],
        loadgen=p.get('loadgen', False),
        compile_only=compile_only,
    )
    return Plan(outputs, p)
