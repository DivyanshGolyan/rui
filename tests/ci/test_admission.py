import ast
from functools import cache
from itertools import product
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import shlex
import unittest

import build_files
from dependency_replay import sqlite_bump, with_entry
from select_tests import BROAD_HELPER_IMPORTERS, FIXTURES, PR_OWN_FILE_TARGETS, dependency_entries, select, shared_helper_importers
import steps
from strict_paths import STRICT, strict


ROOT = Path(__file__).resolve().parents[2]
CHECK = ROOT / '.github/workflows/check.yml'
POLICY = ROOT / '.github/actions/policy/action.yml'
POLICY_CHECKS = ROOT / '.github/actions/policy/checks.sh'
BESIDE = ROOT / '.github/actions/policy/beside.sh'
UPGRADE = ROOT / '.github/workflows/previous-release-upgrade.yml'
PROMOTE = ROOT / '.github/workflows/promote.yml'
RELEASE = ROOT / '.github/workflows/release.yml'
RELEASE_BUILD = ROOT / '.github/workflows/release-build.yml'
RELEASE_PLATFORM = ROOT / '.github/workflows/release-platform.yml'
RENDERER = ROOT / '.github/workflows/renderer-contracts.yml'
TIER = ROOT / '.github/workflows/qualification-tier.yml'
LINUX_PARTS = ROOT / 'tests/ci/require_linux_parts.sh'


def job(text, name):
    match = re.search(rf'(?ms)^  {name}:\n(.*?)(?=^  [a-z_]+:|\Z)', text)
    if not match:
        raise AssertionError(f'missing job {name}')
    return match[1]


def permissions_of(body):
    block = body.split('\n    permissions:\n', 1)[1]
    return dict(re.findall(r'(?m)^      ([a-z-]+): (read|write)$', block.split('\n    uses:', 1)[0].split('\n    runs-on:', 1)[0]))


def step_script(text, name):
    marker = f'      - name: {name}\n'
    if marker not in text:
        raise AssertionError(f'missing step {name}')
    step = text.split(marker, 1)[1].split('\n      - ', 1)[0] + '\n'
    match = re.search(r'(?m)^        run: \|\n((?:          .*\n|\n)+)', step)
    if not match:
        raise AssertionError(f'missing shell for {name}')
    return textwrap.dedent(match[1])


def documentation_env():
    return dict(CHANGE_KIND='documentation', POLICY_RESULT='skipped', MACOS_RESULT='skipped',
                NATIVE='false', TARGETS='[]', NATIVE_TARGETS='[]',
                LINUX_MATRIX='{"include": []}', MACOS_MATRIX='{"include": []}',
                LINUX_SPLIT='false', LINUX_MEMORY='false')


def local_imports(roots):
    found, pending = set(), list(roots)
    while pending:
        name = pending.pop()
        if name in found or not (ROOT / 'tests/ci' / name).is_file():
            continue
        found.add(name)
        for node in ast.walk(ast.parse((ROOT / 'tests/ci' / name).read_text())):
            modules = ([alias.name for alias in node.names] if isinstance(node, ast.Import)
                       else [node.module] if isinstance(node, ast.ImportFrom) and node.module and not node.level else [])
            pending.extend(module.split('.')[0] + '.py' for module in modules)
    return sorted(found)


@cache
def plan_sources():
    names = ['tests/ci/' + name for name in local_imports((
        'select_tests.py', 'ci_plan.py', 'docs_only.py', 'qualification.py', 'pr_shape.py', 'screens_comment.py'))]
    names += [path.relative_to(ROOT).as_posix() for path in build_files.files()]
    names += ['src/store/schema.zig', 'src/store/migrations.zig']
    return {name: (ROOT / name).read_text() for name in names} | {
        'src/logic_tests.zig': 'const cores = .{\n    .{ "history_memo.zig", @import("history_memo.zig") },\n};\n',
        'src/history_memo.zig': '',
        'src/cli.zig': '',
        'src/store.zig': '',
        'src/tests.zig': '',
        'src/os/descriptor_limit.zig': '',
        'tests/integration/host_status_integration.py': 'import mysql_case\n',
        'tests/integration/mysql_case.py': 'import live_engines\nsocket = env.get(live_engines.MYSQL_SOCKET)\n',
        'tests/integration/live_engines.py': 'MYSQL_SOCKET = "RUI_TEST_MYSQL_SOCKET"\n',
    }


class PlanFixture:
    def __enter__(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.root = Path(self.scratch.name)
        self.repo = self.root / 'repo'
        self.repo.mkdir()
        self.git('init', '-q', '-b', 'main')
        self.write('.git/info/exclude', 'selection.json\n__pycache__/\n')
        for name, source in plan_sources().items():
            self.write(name, source)
        self.write('README.md', 'Base. Another sentence on one line.\n')
        self.base = self.commit()
        return self

    def __exit__(self, *args):
        self.scratch.cleanup()

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.repo, stderr=subprocess.PIPE,
                                       text=True).strip()

    def write(self, name, content):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def commit(self):
        self.git('add', '-A')
        self.git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'fixture')
        return self.git('rev-parse', 'HEAD')

    def run(self, base=None, candidate=None, event='pull_request', draft=False, promotion=False, compile_only=False,
            native_targets=None, full_selection=False):
        self.output = self.root / 'output'
        self.output.write_text('')
        script = step_script(job(CHECK.read_text(), 'plan'), 'Select existing targets')
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1', BASE=base or self.base, DRAFT=str(draft).lower(), EVENT_NAME=event,
                   PROMOTION=str(promotion).lower(), COMPILE_ONLY=str(compile_only).lower(),
                   FULL_SELECTION=str(full_selection).lower(),
                   GITHUB_REF_NAME='5/merge', CANDIDATE_REF=candidate or self.git('rev-parse', 'HEAD'),
                   GITHUB_OUTPUT=str(self.output), GITHUB_STEP_SUMMARY=str(self.root / 'summary'),
                   NATIVE_TARGETS=json.dumps(native_targets) if native_targets is not None else '')
        return subprocess.run(['bash', '-c', script], cwd=self.repo, env=env,
                              capture_output=True, text=True)

    def plan(self, test, **kwargs):
        result = self.run(**kwargs)
        test.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return dict(line.split('=', 1) for line in self.output.read_text().splitlines())


class AdmissionTest(unittest.TestCase):
    def test_screen_check_is_selected_by_plan_and_precedes_acceptance(self):
        text = CHECK.read_text()
        plan = job(text, 'plan')
        admission = job(text, 'admission')
        self.assertIn('screens_required: ${{ steps.shape.outputs.screens_required }}', plan)
        self.assertIn('- name: Require PR Shape\n        id: shape', plan)
        self.assertIn('python3 tests/ci/pr_shape.py "$BASE"', plan)
        preflight_name = '- name: Require named screens before starting Linux'
        preflight = plan.split(preflight_name, 1)[1].split('\n      - ', 1)[0]
        self.assertIn("github.event_name == 'pull_request' && !github.event.pull_request.draft", preflight)
        self.assertIn("steps.shape.outputs.screens_required == 'true'", preflight)
        self.assertIn('run: python3 tests/ci/pr_shape.py --screens-named', preflight)
        self.assertLess(plan.index('- name: Require PR Shape'), plan.index(preflight_name))
        self.assertEqual(admission.count("if: ${{ needs.plan.result == 'success' && needs.plan.outputs.screens_required == 'true' }}"), 1)
        self.assertIn('sparse-checkout: |\n            tests/ci\n', admission)
        self.assertIn("ref: ${{ needs.plan.outputs.candidate_local != '' && github.sha || needs.plan.outputs.candidate_ref }}", admission)
        self.assertIn('run: python3 tests/ci/pr_shape.py --screens', admission)
        self.assertLess(admission.index('- name: Require screen evidence'),
                        admission.index('- name: Require candidate acceptance'))
        screen_step = admission.split('- name: Require screen evidence', 1)[1].split('\n      - ', 1)[0]
        for name in ('PR_BODY', 'PR_NUMBER', 'GITHUB_REPOSITORY', 'GH_TOKEN'):
            self.assertIn(name + ':', preflight)
            self.assertIn(name + ':', screen_step)

    def test_cold_native_compile_budget_does_not_extend_runtime_deadlines(self):
        text = CHECK.read_text()

        def budget(body):
            return int(re.search(r'(?m)^    timeout-minutes: (\d+)$', body)[1])

        def step_budget(body, name):
            step = body.split(f'      - name: {name}\n', 1)[1].split('\n      - ', 1)[0]
            return int(re.search(r'(?m)^        timeout-minutes: (\d+)$', step)[1])

        release = job(RELEASE_PLATFORM.read_text(), 'archive')
        self.assertGreaterEqual(budget(job(text, 'linux_build')), budget(release))
        self.assertGreaterEqual(budget(job(text, 'macos_build')), budget(release))
        qualify = job((ROOT / '.github/workflows/qualify-macos.yml').read_text(), 'compile')
        self.assertIn("    timeout-minutes: ${{ needs.plan.outputs.platform == 'linux' && 15 || 60 }}", qualify)
        self.assertIn('    timeout-minutes: ${{ inputs.promotion && 300 || 35 }}', job(text, 'linux_suites'))
        linux_suite = job(text, 'linux_suites')
        self.assertIn('timeout-minutes: ${{ matrix.groups && 160 || 35 }}', linux_suite)
        self.assertIn('timeout --kill-after=15s 35m python3 -B tests/ci/run_selected.py', linux_suite)
        self.assertIn('    timeout-minutes: ${{ inputs.promotion && 300 || 60 }}', job(text, 'macos_suites'))
        self.assertEqual(step_budget(job(text, 'macos_suites'), 'Run required native targets'), 45)
        upgrade = job(UPGRADE.read_text(), 'upgrade')
        self.assertIn("    timeout-minutes: ${{ inputs.batch-base && 300 || 45 }}", upgrade)
        self.assertEqual(step_budget(upgrade, 'Start detached, then install, save real work, reinstall and '
                                     'restart the same Store'), 45)
        self.assertEqual(budget(job(text, 'linux_build_unit')), 15)
        self.assertNotIn('macos_build_unit', text)

    def test_main_ruleset_requires_admission_and_prs_with_only_an_admin_pr_bypass(self):
        ruleset = json.loads((ROOT / '.github/main-ruleset.json').read_text())
        self.assertEqual(ruleset['target'], 'branch')
        self.assertEqual(ruleset['enforcement'], 'active')
        self.assertEqual(ruleset['bypass_actors'],
                         [{'actor_id': 5, 'actor_type': 'RepositoryRole', 'bypass_mode': 'pull_request'}])
        self.assertEqual(ruleset['conditions']['ref_name'], {'include': ['refs/heads/main'], 'exclude': []})
        rules = {rule['type']: rule for rule in ruleset['rules']}
        self.assertIn('pull_request', rules)
        self.assertIn('non_fast_forward', rules)
        self.assertIn('deletion', rules)
        checks = rules['required_status_checks']['parameters']
        self.assertFalse(checks['strict_required_status_checks_policy'])
        self.assertEqual(checks['required_status_checks'], [{'context': 'admission', 'integration_id': 15368}])

    def admission(self, **changes):
        env = dict(CHANGE_KIND='normal', DRAFT='false', PLAN_RESULT='success', POLICY_RESULT='success',
                   MACOS_RESULT='success', PR_JOB='false',
                   NATIVE='true', CACHE_SELECTED='false', CACHE_RESULT='skipped')
        env.update(changes)
        script = step_script(job(CHECK.read_text(), 'admission'), 'Require candidate acceptance')
        return subprocess.run(['bash', '-c', script], env=dict(os.environ, **env),
                              capture_output=True, text=True)

    def test_single_pr_job_admits_only_with_policy_folded_into_it(self):
        self.assertEqual(self.admission(PR_JOB='true', POLICY_RESULT='skipped', NATIVE='false',
                                        MACOS_RESULT='skipped').returncode, 0)
        for pr_job, policy in (('true', 'success'), ('true', 'failure'), ('false', 'skipped'),
                               ('', 'success'), ('unknown', 'skipped')):
            with self.subTest(pr_job=pr_job, policy=policy):
                self.assertNotEqual(self.admission(PR_JOB=pr_job, POLICY_RESULT=policy).returncode, 0)

    def test_all_green_and_only_unselected_cache_skip_pass(self):
        self.assertEqual(self.admission().returncode, 0)
        self.assertEqual(self.admission(CACHE_SELECTED='true', CACHE_RESULT='success').returncode, 0)

    def test_each_required_part_rejects_pending_cancelled_failed_skipped_or_missing(self):
        for part in ('PLAN_RESULT', 'POLICY_RESULT', 'MACOS_RESULT'):
            for result in ('queued', 'pending', 'in_progress', 'cancelled', 'failure', 'skipped', ''):
                with self.subTest(part=part, result=result):
                    self.assertNotEqual(self.admission(**{part: result}).returncode, 0)

    def test_draft_or_reduced_native_run_never_admits(self):
        for value in ('true', ''):
            self.assertNotEqual(self.admission(DRAFT=value).returncode, 0)
        for value in ('', 'unknown'):
            self.assertNotEqual(self.admission(NATIVE=value).returncode, 0)

    def test_mac_admits_only_its_exact_selection(self):
        for native in ('false', 'true'):
            env = dict(NATIVE=native, MACOS_RESULT='success' if native == 'true' else 'skipped')
            with self.subTest(native=native):
                self.assertEqual(self.admission(**env).returncode, 0)
            for result in ('success', 'skipped', 'failure', 'cancelled', 'in_progress', ''):
                if result == env['MACOS_RESULT']:
                    continue
                with self.subTest(native=native, result=result):
                    self.assertNotEqual(self.admission(**dict(env, MACOS_RESULT=result)).returncode, 0)

    def test_cache_selection_has_no_unknown_or_unexpected_skips(self):
        for selected, results in (
                ('true', ('skipped', 'cancelled', 'failure', 'queued', 'in_progress', '')),
                ('false', ('success', 'cancelled', 'failure', 'queued', 'in_progress', '')),
                ('', ('success', 'skipped')), ('unexpected', ('success', 'skipped'))):
            for result in results:
                with self.subTest(selected=selected, result=result):
                    self.assertNotEqual(self.admission(CACHE_SELECTED=selected, CACHE_RESULT=result).returncode, 0)

    def test_unknown_or_missing_kind_never_admits(self):
        for kind in ('', 'docs', 'NORMAL', 'unknown'):
            with self.subTest(kind=kind):
                self.assertNotEqual(self.admission(CHANGE_KIND=kind).returncode, 0)
                self.assertNotEqual(self.admission(**dict(documentation_env(), CHANGE_KIND=kind)).returncode, 0)

    def test_documentation_admission_rejects_every_inconsistent_control_or_result(self):
        env = documentation_env()
        self.assertEqual(self.admission(**env).returncode, 0)
        expected = dict(env, DRAFT='false', PLAN_RESULT='success',
                        CACHE_SELECTED='false', CACHE_RESULT='skipped')
        for key, good in expected.items():
            if key.endswith('_RESULT'):
                alternatives = ('success', 'skipped', 'failure', 'cancelled', 'queued', 'pending', 'in_progress', '')
            elif key in ('TARGETS', 'NATIVE_TARGETS'):
                alternatives = ('', '["check"]', '[ ]', 'null')
            elif key.endswith('_MATRIX'):
                alternatives = ('', '{}', '{"include": [{"targets": ["check"]}]}', 'null')
            else:
                alternatives = ('', 'true', 'false', 'unknown')
            for value in alternatives:
                if value == good:
                    continue
                with self.subTest(key=key, value=value):
                    self.assertNotEqual(self.admission(**dict(env, **{key: value})).returncode, 0)
        script = step_script(job(CHECK.read_text(), 'admission'), 'Require candidate acceptance')
        for key in expected:
            missing = dict(expected)
            del missing[key]
            with self.subTest(missing=key):
                self.assertNotEqual(subprocess.run(['bash', '-c', script], env=missing,
                    capture_output=True, text=True).returncode, 0)

    def test_documentation_linux_requires_exact_skips_and_controls(self):
        script = LINUX_PARTS.read_text()
        env = dict(DRAFT_RUN='false', CHANGE_KIND='documentation', PLAN_RESULT='success', POLICY_RESULT='skipped',
                   TARGETS='[]', COMPILE_TARGETS='[]', SPLIT='false', BUILD_RESULT='skipped',
                   UNIT_RESULT='skipped', NATIVE_RESULT='skipped', PR_JOB='false', PR_RESULT='skipped',
                   TYPECHECK='false', TYPECHECK_RESULT='skipped', COMPILE_ONLY='false', EARLY_UNITS_RESULT='skipped')

        def run(values):
            return subprocess.run(['bash', '-euc', script], env=values,
                                  capture_output=True, text=True).returncode

        self.assertEqual(run(env), 0)
        for key, good in env.items():
            values = ('success', 'skipped', 'failure', 'cancelled', 'queued', 'pending', 'in_progress', '') if key.endswith('_RESULT') else ('', 'unknown', 'true', '["check"]')
            for value in values:
                if value == good or (key == 'DRAFT_RUN' and value == 'true'):
                    continue
                with self.subTest(key=key, value=value):
                    self.assertNotEqual(run(dict(env, **{key: value})), 0)
            missing = dict(env)
            del missing[key]
            with self.subTest(missing=key):
                self.assertNotEqual(run(missing), 0)

    def test_linux_legacy_default_cannot_admit_an_explicit_unknown_kind(self):
        script = LINUX_PARTS.read_text()
        env = dict(DRAFT_RUN='false', PLAN_RESULT='success', POLICY_RESULT='success', TARGETS='[]', COMPILE_TARGETS='[]', SPLIT='false',
                   BUILD_RESULT='skipped', UNIT_RESULT='skipped',
                   NATIVE_RESULT='skipped', TYPECHECK='false', TYPECHECK_RESULT='skipped',
                   PR_JOB='false', PR_RESULT='skipped', COMPILE_ONLY='false',
                   PROMOTION_HEAD='', EARLY_UNITS_RESULT='skipped')
        self.assertEqual(subprocess.run(['bash', '-euc', script], env=env).returncode, 0)
        for kind in ('', 'docs', 'unknown'):
            with self.subTest(kind=kind):
                self.assertNotEqual(subprocess.run(['bash', '-euc', script],
                    env=dict(env, CHANGE_KIND=kind), capture_output=True).returncode, 0)

    def test_documentation_routing_is_plan_owned_without_new_heavy_checks(self):
        text = CHECK.read_text()
        policy = job(text, 'policy')
        self.assertIn('needs: plan', policy)
        self.assertIn("needs.plan.outputs.change_kind == 'normal'", policy)
        self.assertIn("needs.plan.outputs.draft_run == 'false'", policy)
        self.assertIn('draft_run: ${{ steps.select.outputs.draft_run }}', job(text, 'plan'))
        for name in ('policy', 'linux'):
            self.assertNotIn('github.event.pull_request.draft', job(text, name))
        for name in ('macos_build', 'macos_suites', 'macos'):
            self.assertIn("needs.plan.outputs.native == 'true'", job(text, name))
        for name in ('plan', 'linux', 'admission'):
            body = job(text, name)
            for forbidden in ('sentence_lines', 'pip install', 'npm ', 'actions/setup-node',
                              'uses: ./.github/actions/setup', 'actionlint', 'unittest discover'):
                self.assertNotIn(forbidden, body)
        self.assertNotIn('paths-ignore', text)

    def test_policy_runs_live_client_locality_with_trusted_main_history(self):
        workflow = CHECK.read_text()
        standalone = job(workflow, 'policy')
        self.assertIn('fetch-depth: 0', standalone)
        self.assertIn('uses: ./.github/actions/policy\n', standalone)
        pull_request = job(workflow, 'pr_linux')
        self.assertIn("fetch-depth: ${{ github.event_name == 'pull_request' && '2' || '0' }}", pull_request)
        self.assertIn('fetch-tags: true', pull_request)
        self.assertLess(pull_request.index('run: git update-ref refs/remotes/origin/main HEAD^1'),
                        pull_request.index('Compile only the binaries the selected targets need'))
        self.assertIn("github.base_ref != 'main' && github.event.pull_request.base.sha", pull_request)
        self.assertIn("if: ${{ env.RUI_STACK_BASE_SHA != '' }}\n        run: python3 -B tests/ci/release_numbers.py",
                      pull_request)
        self.assertLess(pull_request.index('run: python3 -B tests/ci/release_numbers.py'),
                        pull_request.index('Compile only the binaries the selected targets need'))
        self.assertIn('      run: bash .github/actions/policy/checks.sh\n', POLICY.read_text())

    def test_policy_beside_the_compile_keeps_its_status_and_blocks_selected_tests(self):
        workflow = job(CHECK.read_text(), 'pr_linux')
        compile_step = step_script(workflow, 'Compile only the binaries the selected targets need')
        gate = 'Require successful policy checks before testing'
        gate_script = step_script(workflow, gate)
        self.assertLess(workflow.index(gate), workflow.index('Wait for MySQL 8.4\n'))
        self.assertLess(workflow.index(gate), workflow.index('Run selected targets, stopping'))
        self.assertNotIn('continue-on-error', workflow.split('- name: Check formatting\n', 1)[1].split('\n      - ', 1)[0])
        gate_if = re.search(r'(?m)^        if: \$\{\{ (.*) \}\}$',
                            workflow.split(f'      - name: {gate}\n', 1)[1].split('\n      - ', 1)[0])[1]

        def gate_runs(policy, compiled, fused=False):
            expression = gate_if.replace('success()', repr(compiled)).replace('&&', ' and ')
            expression = expression.replace('steps.compile.outputs.policy', repr(policy))
            expression = expression.replace('needs.plan.outputs.pr_fused', repr(str(fused).lower()))
            return eval(expression, {})

        self.assertTrue(gate_runs('', True))
        self.assertFalse(gate_runs('', True, fused=True))

        plan = {'linux_compile_targets': '["test-logic"]', 'policy_skips': '["test_unchanged"]'}
        step_env = re.search(r'(?ms)^      - name: Compile only the binaries the selected targets need\n.*?^        run:',
                             workflow)[0]
        env = {key: plan[output] for key, output in
               re.findall(r'(?m)^          ([A-Z_]+): \$\{\{ needs\.plan\.outputs\.(\w+) \}\}$', step_env)}
        policies = {'passes': 'exit 0', 'fails': 'exit 3', 'killed by a signal': 'kill -KILL $$'}
        compiles = {'passes': 0, 'fails': 5}
        for (policy, ending), (compiled, code) in product(policies.items(), compiles.items()):
            with self.subTest(policy=policy, compile=compiled), tempfile.TemporaryDirectory() as root:
                root = Path(root)
                (root / '.github/actions/policy').mkdir(parents=True)
                (root / 'bin').mkdir()
                (root / '.github/actions/policy/beside.sh').write_text(BESIDE.read_text())
                fifo, calls, output = root / 'started', root / 'calls', root / 'output'
                os.mkfifo(fifo)
                (root / '.github/actions/policy/checks.sh').write_text(
                    f'echo "checks SKIPS=$SKIPS" >> "{calls}"\necho "policy log line"\n'
                    f'echo started > "{fifo}"\n{ending}\n')
                (root / 'bin/python3').write_text(
                    f'#!/bin/sh\necho "python3 $*" >> "{calls}"\nread line < "{fifo}"\n'
                    f'[ "$line" = started ] || exit 9\necho "compile log line"\nexit {code}\n')
                (root / 'bin/zig').write_text(f'#!/bin/sh\necho "zig $*" >> "{calls}"\n')
                for tool in ('python3', 'zig'):
                    (root / 'bin' / tool).chmod(0o755)
                result = subprocess.run(['bash', '-euo', 'pipefail', '-c', compile_step], cwd=root,
                                        capture_output=True, text=True, timeout=120,
                                        env=dict(os.environ, **env, PATH=f"{root / 'bin'}:{os.environ['PATH']}",
                                                 RUNNER_TEMP=str(root), GITHUB_OUTPUT=str(output)))
                self.assertEqual(result.returncode, code, result.stdout + result.stderr)
                expected = ['checks SKIPS=["test_unchanged"]', 'python3 -B tests/ci/build_artifact.py compile ["test-logic"]']
                if code == 0:
                    expected.append('zig build --fetch=all')
                self.assertEqual(sorted(calls.read_text().splitlines()), sorted(expected))
                self.assertIn('policy log line', result.stdout)
                self.assertIn('compile log line', result.stdout)
                outputs = dict(line.split('=', 1) for line in output.read_text().splitlines())
                self.assertEqual(gate_runs(outputs.get('policy', ''), code == 0), code == 0 and policy != 'passes')
                if code == 0 and policy != 'passes':
                    failed = subprocess.run(['bash', '-euc', gate_script], capture_output=True, text=True,
                                            env=dict(POLICY=outputs['policy']))
                    self.assertNotEqual(failed.returncode, 0)

    def test_combined_pr_runs_the_benchmark_policy_only_when_selected(self):
        worker = job(CHECK.read_text(), 'pr_linux')
        settings, steps = worker.split('\n    steps:\n', 1)
        for fused, loadgen in product((False, True), repeat=2):
            with self.subTest(fused=fused, loadgen=loadgen), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                name = ('Run selected targets and compile their prerequisites in one Zig graph' if fused
                        else 'Compile only the binaries the selected targets need')
                step = steps.split(f'- name: {name}\n', 1)[1].split('\n      - ', 1)[0]
                targets = json.dumps(['test-logic'] if fused else [])
                plan = dict(loadgen=json.dumps(loadgen), policy_skips='[]', quarantine='off',
                            targets=targets, linux_compile_targets=targets)
                env = {key: plan[output] for key, output in re.findall(
                    r'(?m)^ +([A-Z_]+): \$\{\{ needs\.plan\.outputs\.(\w+) \}\}$', settings + '\n' + step)}
                (root / 'actionlint').mkdir()
                for tool, body in {
                    'actionlint/actionlint': ':', 'zig': ':', 'go': 'echo "called go $*"',
                    'python3': 'case "$*" in *harness-bench/bench*) echo "called benchmark tests"; exit 33;; esac',
                }.items():
                    (root / tool).write_text('#!/bin/sh\n' + body + '\n')
                    (root / tool).chmod(0o755)
                output = root / 'output'
                env.update(PATH=f"{root}:{os.environ['PATH']}", RUNNER_TEMP=directory, TMPDIR=directory,
                           RUI_POLICY_TMPDIR='', GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(root / 'summary'))
                result = subprocess.run(['bash', '-ec', step_script(worker, name)], cwd=ROOT, env=env,
                                        capture_output=True, text=True)
                for call in ('called go vet', 'called go test', 'called benchmark tests'):
                    self.assertEqual(call in result.stdout, loadgen, result.stdout + result.stderr)
                self.assertEqual(output.read_text().strip(), 'policy=failure' if loadgen else 'policy=success')
                self.assertEqual(result.returncode, 1 if fused and loadgen else 0, result.stdout + result.stderr)

    def test_every_policy_check_runs_after_another_fails_and_any_failure_fails_the_suite(self):
        calls = ['python3 -B tests/ci/caller_errors.py', 'python3 -B tests/ci/flake_sources.py',
                 'python3 -B tests/ci/client_locality.py', 'python3 -B tests/ci/deep_modules_allowance.py',
                 'python3 -B tests/ci/loop_debt.py', 'python3 -B tests/ci/comments.py',
                 'python3 -B tests/ci/script_columns.py',
                 'python3 -B tests/ci/policy_suite.py --skips ["test_unchanged"]',
                 'python3 -m ruff check --select F821 tests', 'python3 -B tests/ci/typescript_policy.py',
                 'actionlint -shellcheck= -ignore ^unexpected key "cache-mode" for "workflow" section\\. .github/workflows/check.yml']
        names = ['Check caller error coverage and shrink-only pending causes',
                 'Check flake sources and shrink-only allowances',
                 'Check client locality and shrink-only exceptions',
                 'Check the deep-modules allowance does not grow past trusted main',
                 'Check per-call loop debt does not grow past trusted main',
                 'Check comments and the shrink-only allowance',
                 'Check that test scripts read no dropped Store table or column',
                 'Run tests/ci, less self-checks whose inputs are unchanged',
                 'Reject undefined fixture names before native builds',
                 "Check the TypeScript client's generated wire types and type-check it",
                 'Validate workflows with pinned-linter compatibility exceptions']
        cases = [(failing, []) for failing in [[]] + [[call] for call in calls] + [calls]]
        cases.append(([calls[0]], [calls[2]]))
        for failing, killed in cases:
            with self.subTest(failing=failing, killed=killed), tempfile.TemporaryDirectory() as root:
                root = Path(root)
                for directory in ('bin', 'clients/ts', '.github/workflows', 'actionlint'):
                    (root / directory).mkdir(parents=True)
                (root / '.github/workflows/check.yml').write_text('on: push\n')
                (root / 'failing').write_text(''.join(call + '\n' for call in failing))
                (root / 'killed').write_text(''.join(call + '\n' for call in killed))
                for tool in ('bin/python3', 'bin/npm', 'actionlint/actionlint'):
                    (root / tool).write_text(
                        '#!/bin/sh\ncall="$(basename "$0") $*"\necho "$call" >> "$CALLS"\n'
                        'echo "output from $call"\n'
                        'if grep -qxF -- "$call" "$KILLED"; then kill -TERM $$; fi\n'
                        'if grep -qxF -- "$call" "$FAILING"; then exit 3; fi\n')
                    (root / tool).chmod(0o755)
                result = subprocess.run(['bash', str(POLICY_CHECKS)], cwd=root, capture_output=True, text=True,
                                        env=dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}",
                                                 RUNNER_TEMP=str(root), SKIPS='["test_unchanged"]', LOADGEN='false',
                                                 CALLS=str(root / 'calls'), FAILING=str(root / 'failing'),
                                                 KILLED=str(root / 'killed')))
                self.assertEqual(sorted((root / 'calls').read_text().splitlines()), sorted(calls), result.stdout)
                self.assertEqual(result.returncode, 1 if failing or killed else 0, result.stdout + result.stderr)
                for name, call in zip(names, calls):
                    group = result.stdout.split('::group::' + name + '\n', 1)[1].split('::endgroup::', 1)[0]
                    self.assertIn('output from ' + call, group)
                    self.assertEqual(('::error::' + name + ' failed') in result.stdout, call in failing + killed)
                if killed:
                    self.assertIn('exit 143', result.stdout)

    def test_policy_skips_only_the_named_unchanged_self_checks(self):
        script = 'python3 -B tests/ci/policy_suite.py --skips "$SKIPS"'
        self.assertIn(' ' + script + '\n', POLICY_CHECKS.read_text())
        self.assertIn('        SKIPS: ${{ inputs.skips }}\n', POLICY.read_text())
        self.assertIn('skips: ${{ needs.plan.outputs.policy_skips }}', job(CHECK.read_text(), 'policy'))
        modules = {
            'test_alpha': 'class Alpha(unittest.TestCase):\n    def test_one(self): pass\n    def test_two(self): pass\n',
            'test_beta': ('class Kept(unittest.TestCase):\n    def test_kept(self): pass\n'
                          'class Skipped(unittest.TestCase):\n    def test_skipped(self): self.fail()\n'),
            'test_gamma': 'class Gamma(unittest.TestCase):\n    def test_gamma(self): self.fail()\n',
            'test_gamma_more': 'class More(unittest.TestCase):\n    def test_more(self): pass\n',
        }
        with tempfile.TemporaryDirectory() as root:
            Path(root, 'tests/ci').mkdir(parents=True)
            Path(root, 'tests/ci/policy_suite.py').write_text((ROOT / 'tests/ci/policy_suite.py').read_text())
            for name, body in modules.items():
                path = Path(root, 'tests/ci', name + '.py')
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('import unittest\n' + body)

            def run(skips):
                return subprocess.run(['bash', '-euc', script], cwd=root, capture_output=True, text=True,
                                      env=dict(os.environ, SKIPS=json.dumps(skips)))
            passed = run(['test_beta.Skipped', 'test_gamma'])
            self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
            ran = set(re.findall(r'^(test_\w+) \(', passed.stderr, re.M))
            self.assertEqual(ran, {'test_one', 'test_two', 'test_kept', 'test_more'})
            for skips in ([], ['test_beta.Skipped'], ['test_gamma'], ['test_beta.Kept', 'test_gamma']):
                with self.subTest(skips=skips):
                    self.assertNotEqual(run(skips).returncode, 0)

    def test_admission_runs_for_every_uncancelled_pr_and_waits_for_required_parts(self):
        text = job(CHECK.read_text(), 'admission')
        self.assertIn("if: ${{ !cancelled() && github.event_name == 'pull_request' }}", text)
        required = ('plan', 'policy', 'macos', 'cache_execution', 'pr_linux', 'linux_build',
                    'linux_build_unit', 'linux_early_units', 'linux_suites', 'macos_typecheck')
        needs = re.search(r'(?m)^    needs: \[(.*?)\]$', text)[1].split(', ')
        self.assertCountEqual(needs, required)
        for name in required:
            self.assertIn('${{ needs.' + name + '.result }}', text)
        self.assertNotIn('needs.linux.result', text)
        self.assertIn('${{ github.event.pull_request.draft }}', text)

    def test_early_deep_modules_only_releases_other_targets_after_success(self):
        worker = job(CHECK.read_text(), 'pr_linux')
        name = 'Run deep-modules before the separate PR build'
        script = step_script(worker, name)
        self.assertLess(worker.index('zig build link-table-check'), worker.index(name))
        self.assertLess(worker.index(name), worker.index('Start MySQL 8.4'))
        gate = worker.split(f'- name: {name}\n', 1)[1].split('\n      - ', 1)[0]
        condition = re.search(r'(?m)^        if: \$\{\{ (.*) \}\}$', gate)[1]
        for event, fused, outstanding in product(('pull_request', 'workflow_dispatch'), (True, False), (True, False)):
            targets = ['deep-modules-test'] + (['deep-modules'] if outstanding else [])
            plan = dict(pr_fused=json.dumps(fused), targets=json.dumps(targets))
            expression = translate(condition.replace('github.event_name', repr(event)), 'plan', plan, {}, {})
            self.assertEqual(eval(expression, {'__builtins__': {}}), event == 'pull_request' and not fused and outstanding)
        selected = worker.split('id: selected\n', 1)[1].split('\n      - ', 1)[0]
        self.assertIn('TARGETS: ${{ steps.deep_modules.outputs.remaining || needs.plan.outputs.targets }}', selected)
        self.assertIn("steps.deep_modules.outputs.remaining != '[]'", selected)
        for status, rest in product((0, 1), ([], ['deep-modules-test', 'test-store', 'transport-h2-integration'])):
            with self.subTest(status=status, rest=rest), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / 'output'
                output.touch()
                env = dict(os.environ, GITHUB_OUTPUT=str(output), TARGETS=json.dumps(['deep-modules', *rest]),
                           QUARANTINE='admission')
                runner = f'python3() {{ echo "$@"; return {status}; }}\n'
                result = subprocess.run(['bash', '-c', runner + script], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, status, result.stdout + result.stderr)
                self.assertEqual(result.stdout, '-B tests/ci/run_selected.py ["deep-modules"] --in-place --quarantine admission\n')
                if status:
                    self.assertEqual(output.read_text(), '')
                else:
                    self.assertEqual(json.loads(output.read_text().removeprefix('remaining=')), rest)
                    gate_script = step_script(worker, 'Require successful policy checks before testing')
                    failed = subprocess.run(['bash', '-euc', gate_script], env=dict(POLICY='failure'),
                                            capture_output=True, text=True)
                    self.assertNotEqual(failed.returncode, 0)
                    self.assertEqual(failed.stdout.strip(), '::error::Policy checks: failure')

    def test_both_linux_pr_acceptance_paths_apply_the_quarantine_plan(self):
        worker = job(CHECK.read_text(), 'pr_linux')
        for name in (
            'Run selected targets and compile their prerequisites in one Zig graph',
            'Run selected targets, stopping at the first failure (SQLite; MySQL 8.4 when a migration step changed)',
        ):
            self.assertIn('--quarantine "$QUARANTINE"', step_script(worker, name))
            self.assertIn('--stop-at-first-failure', step_script(worker, name))
            section = worker.split('- name: ' + name, 1)[1].split('      - name:', 1)[0]
            self.assertIn('QUARANTINE: ${{ needs.plan.outputs.quarantine }}', section)
        self.assertEqual(CHECK.read_text().count('--stop-at-first-failure'), 2)

    def test_native_aggregate_requires_real_producers_and_every_suite(self):
        script = step_script(job(CHECK.read_text(), 'macos'), 'Require every selected Apple Silicon part')
        self.assertNotIn('UNIT', script)
        env = dict(PLAN_RESULT='success', BUILD_RESULT='success', NATIVE_RESULT='success')
        self.assertEqual(subprocess.run(['bash', '-euc', script], env=env).returncode, 0)
        for key in ('PLAN_RESULT', 'BUILD_RESULT', 'NATIVE_RESULT'):
            for result in ('failure', 'cancelled', 'in_progress', '', 'skipped'):
                with self.subTest(key=key, result=result):
                    self.assertNotEqual(subprocess.run(['bash', '-euc', script],
                        env=dict(env, **{key: result})).returncode, 0)

    def test_candidate_bundle_consumer_can_read_actions_artifacts(self):
        workflow = CHECK.read_text()
        worker = job(workflow, 'pr_linux')
        permissions = worker.split('    permissions:\n', 1)[1].split('    steps:', 1)[0]
        self.assertRegex(permissions, r'(?m)^      actions: read\b')
        self.assertRegex(worker, r'fresh_candidate\.py --bundle [^\n]+ --restore')

    def test_all_selected_checkouts_use_the_immutable_candidate(self):
        text = CHECK.read_text()
        jobs = re.findall(r'(?m)^  ([a-z_]+):$', text.split('\njobs:', 1)[1])
        for name in jobs:
            body = job(text, name)
            checkouts = re.findall(r'(?ms)^      - uses: actions/checkout@.*?(?=^      - |\Z)', body)
            for checkout in checkouts:
                with self.subTest(job=name):
                    expected = '${{ github.sha }}' if name in ('plan', 'policy') else '${{ needs.plan.outputs.candidate_ref }}'
                    if name == 'memory':
                        expected = '${{ inputs.promotion-head }}'
                    if name in ('pr_linux', 'admission'):
                        expected = "${{ needs.plan.outputs.candidate_local != '' && github.sha || needs.plan.outputs.candidate_ref }}"
                        self.assertIn('CANDIDATE_ARTIFACT: ${{ needs.plan.outputs.candidate_artifact }}', body)
                        self.assertIn('fresh_candidate.py --bundle "$RUNNER_TEMP/candidate.bundle" --restore', body)
                    self.assertIn('ref: ' + expected, checkout)
        self.assertIn('candidate_ref: ${{ steps.select.outputs.candidate_ref }}', job(text, 'plan'))
        self.assertIn('CANDIDATE_REF: ${{ steps.fresh.outputs.ref || github.sha }}', job(text, 'plan'))
        self.assertIn('python3 -B tests/ci/fresh_candidate.py', job(text, 'plan'))
        self.assertNotIn('refs/pull/', text)

    def test_upgrade_runs_both_platforms_in_promotion_and_never_on_prs(self):
        check = CHECK.read_text()
        promotion = job(check, 'upgrade')
        self.assertIn('uses: ./.github/workflows/previous-release-upgrade.yml', promotion)
        self.assertIn("inputs.promotion-head != ''", promotion)
        self.assertIn('platform: linux', promotion)
        macos = job(check, 'macos_upgrade')
        self.assertIn('uses: ./.github/workflows/previous-release-upgrade.yml', macos)
        self.assertIn("inputs.promotion-head != ''", macos)
        self.assertIn('platform: macos', macos)
        text = UPGRADE.read_text()
        self.assertNotIn('pull_request', text)
        self.assertIn('  workflow_call:', text)
        self.assertIn('      candidate-ref:', text)
        upgrade = job(text, 'upgrade')
        self.assertIn("inputs.platform == 'linux' && '[\"ubuntu-24.04\"]'", upgrade)
        self.assertIn("inputs.platform == 'macos' && '[\"macos-15\"]'", upgrade)
        self.assertIn("|| '[\"ubuntu-24.04\",\"macos-15\"]'", upgrade)
        self.assertIn("${{ inputs.platform || 'both' }}", text.split('jobs:', 1)[0])
        self.assertIn('ref: ${{ inputs.candidate-ref || github.sha }}', upgrade)
        stopped_option = '${STOPPED_RELEASE:+--candidate-release "$STOPPED_RELEASE"}'
        self.assertIn(f'previous_release_upgrade.py {stopped_option} . .', upgrade)
        previous_option = '${PREVIOUS_SOURCE_BUILD:+--previous-source-build "$PREVIOUS_SOURCE_BUILD"}'
        self.assertIn(f'previous_release_upgrade.py {stopped_option} {previous_option} "$RUNNER_TEMP/previous-release" .', upgrade)
        self.assertIn('git diff --quiet "$BATCH_BASE" HEAD -- install.sh release/publish.sh', upgrade)
        script = step_script(upgrade, 'Validate immutable candidate')
        for value, success in (('a' * 40, True), ('refs/pull/5/merge', False), ('main', False), ('', False)):
            with self.subTest(candidate=value):
                result = subprocess.run(['bash', '-c', script], env=dict(os.environ, CANDIDATE_REF=value))
                self.assertEqual(result.returncode == 0, success)


class StrictPathTest(unittest.TestCase):
    def test_strict_patterns_match_like_github_path_filters(self):
        self.assertEqual(strict([
            'src/store.zig', 'src/server.zig', 'src/execution_turn.zig', 'build.zig', 'build.zig.zon',
            'src/server_execution.zig', 'src/server_execution_slots.zig', 'src/server_host.zig',
            'install.sh', 'tests/integration/bash_integration.py', 'tests/integration/bash_recovery_integration.py',
            'src/cli.zig', 'src/store/Store.zig', 'src/store/domain/turn.zig', 'src/store/domain/x/y.zig',
            'tests/integration/host_process.py', 'build.zig.bak', 'docs/install.sh']), [
            'build.zig', 'build.zig.zon', 'install.sh', 'src/execution_turn.zig', 'src/server.zig',
            'src/server_execution.zig', 'src/server_execution_slots.zig', 'src/server_host.zig',
            'src/store.zig', 'src/store/Store.zig', 'src/store/domain/turn.zig', 'src/store/domain/x/y.zig',
            'tests/integration/bash_integration.py', 'tests/integration/bash_recovery_integration.py'])

    def test_selected_runs_mac_for_every_strict_path(self):
        available = set(build_files.steps())
        for pattern in STRICT:
            path = pattern.replace('*', '_x')
            self.assertEqual(strict([path]), [path])
            self.assertTrue(select([path], 'review', available)['native_required'], path)

class CandidatePlanTest(unittest.TestCase):
    def test_plan_input_snapshot_is_shared_but_worktrees_are_isolated(self):
        self.assertIs(plan_sources(), plan_sources())
        self.assertLess(sum(name.startswith(("src/", "tests/integration/")) for name in plan_sources()), 20)
        with PlanFixture() as first, PlanFixture() as second:
            first.write('src/history_memo.zig', 'changed in first fixture\n')
            self.assertEqual((second.repo / 'src/history_memo.zig').read_text(), '')
            self.assertEqual(plan_sources()['src/history_memo.zig'], '')

    def test_ready_prs_run_the_upgrade_only_for_what_it_exercises(self):
        available = set(build_files.steps())
        for path, required in (('src/store/migrations.zig', True), ('src/upgrade_process.zig', True),
                               ('install.sh', True), ('build.zig', True),
                               ('.github/workflows/previous-release-upgrade.yml', True),
                               ('tests/ci/historical_upgrade_artifact.py', True),
                               ('src/cli.zig', False), ('src/Overview.zig', False), ('src/store/Store.zig', False),
                               ('tests/ci/release.py', False), ('README.md', False)):
            with self.subTest(path=path):
                self.assertEqual(select([path], 'review', available)['upgrade_required'], required)
                self.assertFalse(select([path], 'development', available)['upgrade_required'])
        for path in ('tests/ci/test_previous_release_upgrade.py', '.github/workflows/cache-maintenance.yml'):
            with self.subTest(path=path):
                self.assertFalse(select([path], 'review', available)['upgrade_required'])

    def test_step_edits_run_the_upgrade_only_when_the_store_format_changes(self):
        available = set(build_files.steps())
        steps = 'src/store/migrations.zig'
        source = (ROOT / steps).read_text()
        appended = source.removesuffix('};\n') + '    .{ .sqlite = &.{"SELECT 1"}, .mysql = &.{"SELECT 1"} },\n};\n'
        for after, required in (
                (source + '// a note\n', False),
                (source.replace('pub const steps', '/// Each step.\npub const steps'), False),
                (appended, True),
                (source.replace('"DROP TABLE tool_record_51"', '"DROP TABLE  tool_record_51"'), True),
                (None, True)):
            with self.subTest(required=required):
                self.assertEqual(select([steps], 'review', available, contents={steps: (source, after)})
                                 ['upgrade_required'], required)
        self.assertFalse(select(['src/store/schema.zig'], 'review', available)['upgrade_required'],
                         "the Store format moves only with a step")

    def test_plan_reads_the_store_format_from_both_revisions(self):
        schema = 'src/store/migrations.zig'
        source = (ROOT / schema).read_text()
        for after, upgrade in (('// a note\n' + source, 'false'),
                               (source.replace('"DROP TABLE tool_record_51"', '"DROP TABLE  tool_record_51"'), 'true')):
            with self.subTest(upgrade=upgrade), PlanFixture() as fixture:
                fixture.write(schema, after)
                output = fixture.plan(self, candidate=fixture.commit())
                self.assertIn(f'"upgrade_required": {upgrade}', (fixture.root / 'summary').read_text())
                self.assertEqual(set(json.loads(output['linux_compile_targets'])) - set(json.loads(output['targets'])), {'test'})
                self.assertIn('test-store', json.loads(output['targets']))
                self.assertNotIn('test', json.loads(output['targets']))

    def assert_documentation_plan(self, output):
        self.assertEqual(output['change_kind'], 'documentation')
        self.assert_quick_plan(output)

    def assert_quick_plan(self, output):
        for key in ('targets', 'native_targets'):
            self.assertEqual(output[key], '[]', key)
        for key in ('linux_matrix', 'macos_matrix'):
            self.assertEqual(output[key], '{"include": []}', key)
        for key in ('native', 'retry', 'linux_split',
                    'linux_memory', 'cache_execution', 'typecheck_macos'):
            self.assertEqual(output[key], 'false', key)

    PR_TIER_NEVER = {'check', 'check-full', 'test', 'test-full'}
    PR_TIER_CASES = {
        'documentation': (['README.md'], set()),
        'tests/ci only': (['tests/ci/select_tests.py'], set()),
        'unreached source': (['src/future_owner.zig'], {'deep-modules', 'test-logic', 'test-native', 'test-store', 'test-http'}),
        'build hub': (['build.zig'], {'deep-modules', 'test-logic', 'test-build-translator'}),
        'compiler and cache setup': (['.github/actions/setup/action.yml'], {'test-logic'}),
        'CI artifact producer': (['tests/ci/build_artifact.py'], {'test-logic'}),
        'dependency pins': (['build.zig.zon', 'src/fetch_dependencies.sh'], {'deep-modules', 'test-logic', 'test-native', 'test-store'}),
        'vaxis repin': (['build.zig.zon'], {'deep-modules', 'test-logic', 'test-native', 'test-store', 'test-vaxis-clipboard'}),
        'vaxis owner manifest': (['tests/ci/vaxis_test_owners.json'], {'test-native', 'test-vaxis-clipboard'}),
        'vaxis owner verifier': (['tests/ci/verify_vaxis_test_owners.py'], {'test-native', 'test-vaxis-clipboard'}),
        'dependency fetch': (['src/fetch_dependencies.sh'], {'deep-modules', 'test-logic'}),
        'workflow and policy only': (['.github/workflows/check.yml', '.github/actions/policy/action.yml',
                                      'tests/ci/ci_plan.py'], set()),
        'producer and documentation': (['tests/ci/build_artifact.py', 'docs/verification/gates.md'], {'test-logic'}),
        'producer and core source': (['tests/ci/build_artifact.py', 'src/request_encoding.zig'],
                                     {'deep-modules', 'test-logic', 'test-native'}),
        'Store': (['src/store.zig'], {'deep-modules', 'test-native', 'test-store'}),
        'fixture script': (['tests/integration/overview_integration.py'], {'overview-integration'}),
        'shared helper': (['tests/integration/bash_fixture.py'], {
            'bash-integration', 'bash-lifecycle-integration', 'bash-owner-integration', 'bash-recovery-integration',
            'chatgpt-plan-integration', 'codex-integration', 'descriptor-capacity-integration',
            'dispatch-debug-integration', 'dispatch-integration', 'host-launch-integration', 'host-process-test',
            'host-stop-integration', 'read-image-integration',
            'request-wait-integration'}),
        'shared helper imported through a helper': (['tests/integration/tool_profile_fixture.py'], {'human-cli-integration'}),
        'shared helper of a live-MySQL fixture': (['tests/integration/mysql_server.py'], {'settings-integration', 'test-logic', 'test-store'}),
        'shared helper no fixture imports': (['tests/integration/proc_sample.py'], set()),
        'broad helper runs its own contract, not its importers': (['tests/integration/host_process.py'], {'host-process-test', 'ts-client'}),
        'fixture script that other fixtures import': (['tests/integration/settings_fixture.py'], {
            'host-launch-integration', 'host-status-integration', 'settings-integration',
            'upgrade-integration', 'test-logic', 'test-native'}),
        'slow fixture owner': (['src/Upgrade.zig'], {'deep-modules', 'upgrade-integration'}),
        'core owning no fixture': (['src/request_encoding.zig'], {'deep-modules', 'test-logic', 'test-native'}),
        'Host source under check': (['src/wire_version.zig'], {'deep-modules', 'test-logic', 'test-native'}),
        'mysql wire own file': (['tests/integration/mysql_wire_test.zig'], {'mysql-wire-integration', 'test-logic'}),
        'mysql wire non-own file': (['src/store/wire/mysql_connection.zig'],
                                    {'deep-modules', 'test-logic', 'test-native', 'test-store'}),
        'core with no fixture owner (Mac path)': (['src/client.zig'], {'deep-modules', 'test-logic', 'test-native'}),
    }

    _vaxis_before = (ROOT / 'build.zig.zon').read_text()
    _vaxis_entry = dependency_entries(_vaxis_before)['vaxis']
    _vaxis_after = with_entry(_vaxis_before, 'vaxis', '        .vaxis = .{\n'
                              f"            .url = {_vaxis_entry['url']},\n"
                              '            .hash = "vaxis-repinned",\n        },\n')
    PR_TIER_CONTENTS = {
        'dependency pins': {'build.zig.zon': sqlite_bump()},
        'vaxis repin': {'build.zig.zon': (_vaxis_before, _vaxis_after)},
    }

    def test_ready_candidate_runs_its_pr_tier_and_promotion_the_full_selection(self):
        from ci_plan import plan
        from docs_only import ChangeKind
        available = set(build_files.steps())
        for name, (paths, expected) in self.PR_TIER_CASES.items():
            with self.subTest(case=name):
                selected = select(paths, 'review', available, contents=self.PR_TIER_CONTENTS.get(name))

                kind = ChangeKind.DOCUMENTATION if name == 'documentation' else ChangeKind.NORMAL

                def run(event, draft=False, promotion=False, full_selection=False):
                    return plan(selected, event_name=event, draft=draft, promotion=promotion,
                                change_kind=kind, full_selection=full_selection).outputs
                ready = run('pull_request')
                self.assertEqual(set(ready['targets']), expected)
                self.assertFalse(set(ready['targets']) & self.PR_TIER_NEVER)
                self.assertEqual(ready['pr_job'], name != 'documentation', 'every ready normal PR is one job')
                self.assertEqual(ready['linux_matrix'], {'include': []})
                self.assertEqual(run('pull_request', draft=True)['targets'], [])
                self.assertEqual(run('workflow_dispatch')['targets'], selected['fast_targets'])
                self.assertEqual(run('workflow_dispatch', full_selection=True)['targets'], selected['targets'])
                promoted = set(run('workflow_dispatch', promotion=True)['targets'])
                self.assertLessEqual({'check-full', 'test-logic', 'admission-debug-integration'}, promoted)
                from select_tests import covers
                self.assertEqual([t for t in selected['targets'] if not covers(t, promoted)], [])

    def test_shared_helper_importers_follow_the_cap_and_deleted_helpers(self):
        class StubGraph:
            def __init__(self, targets=None, missing=None, reached=None):
                self.table, self.missing, self.reached = targets or {}, missing or {}, reached or {}

            def targets(self, path):
                return self.table.get(path)

        fixtures = sorted(set(FIXTURES) - PR_OWN_FILE_TARGETS)
        helper = 'tests/integration/shared_helper.py'
        other = 'tests/integration/other_helper.py'
        cases = {
            'exactly 29 importers fans out': ([helper], StubGraph({helper: set(fixtures[:29])}), set(fixtures[:29])),
            'exactly 30 importers adds none': ([helper], StubGraph({helper: set(fixtures[:30])}), set()),
            'two helpers whose union reaches the cap add none': (
                [helper, other], StubGraph({helper: set(fixtures[:15]), other: set(fixtures[15:30])}), set()),
            'two helpers under the cap add their union': (
                [helper, other], StubGraph({helper: set(fixtures[:14]), other: set(fixtures[14:28])}), set(fixtures[:28])),
            'a PR_OWN_FILE_TARGETS importer is removed': (
                [helper], StubGraph({helper: {'mysql-wire-integration', 'settings-integration'}}), {'settings-integration'}),
            'a non-.py file under tests/integration selects nothing': (
                ['tests/integration/check.sh'], StubGraph({'tests/integration/check.sh': {'overview-integration'}}), set()),
            'a .py file outside tests/integration selects nothing': (
                ['tests/ci/shared_helper.py'], StubGraph({'tests/ci/shared_helper.py': {'overview-integration'}}), set()),
            'a path the graph does not know selects nothing': ([helper], StubGraph(), set()),
            'a deleted helper keeps the fixture still importing it': (
                ['tests/integration/gone.py'],
                StubGraph(missing={'tests/integration/gone.py': {'tests/integration/host_status_integration.py'}},
                          reached={'host-status-integration': {'tests/integration/host_status_integration.py'},
                                   'settings-integration': {'tests/integration/settings_integration.py'}}),
                {'host-status-integration'}),
            'a deleted helper nothing imports selects nothing': (
                ['tests/integration/gone.py'], StubGraph(), set()),
        }
        for name, (paths, graph, expected) in cases.items():
            with self.subTest(case=name):
                self.assertEqual(shared_helper_importers(paths, graph), expected)
        self.assertEqual(BROAD_HELPER_IMPORTERS, 30)

    def test_executed_plan_uses_pinned_tree_and_recomputes_after_base_change(self):
        with PlanFixture() as fixture:
            fixture.write('src/history_memo.zig', 'changed owner\n')
            retarget = fixture.commit()
            fixture.write('README.md', 'Candidate. Same line.\n')
            candidate = fixture.commit()
            mixed = fixture.plan(self, base=fixture.base, candidate=candidate)
            docs = fixture.plan(self, base=retarget, candidate=candidate)
            self.assert_documentation_plan(docs)
            self.assertEqual(mixed['change_kind'], 'normal')
            self.assertEqual(mixed['native'], 'false')
            self.assertEqual(mixed['retry'], 'false')
            self.assertIn('test-logic', json.loads(mixed['targets']))
            self.assertNotEqual(mixed['targets'], docs['targets'])
            self.assertEqual(fixture.plan(self, base=fixture.base, candidate=candidate), mixed)
            fixture.git('checkout', '-q', '--detach', retarget)
            self.assertNotEqual(fixture.run(candidate=candidate).returncode, 0)

    def test_pr_plan_diffs_the_merge_commit_against_the_main_it_merged(self):
        pr_base = re.search(r"(?m)^          BASE: \$\{\{ github\.event_name == 'pull_request' && '([^']+)' \|\| inputs\.base \}\}$",
                            job(CHECK.read_text(), 'plan'))[1]
        with PlanFixture() as fixture:
            stale = fixture.base
            fixture.write('src/history_memo.zig', 'changed on main\n')
            main = fixture.commit()
            fixture.git('checkout', '-q', '-b', 'pr', stale)
            fixture.write('README.md', 'Candidate. Same line.\n')
            fixture.commit()
            fixture.git('checkout', '-q', '--detach', main)
            fixture.git('-c', 'user.name=t', '-c', 'user.email=t@t', 'merge', '-q', '--no-ff', '-m', 'merge', 'pr')
            self.assertEqual(fixture.plan(self, base=stale)['change_kind'], 'normal')
            self.assert_documentation_plan(fixture.plan(self, base=pr_base))

    def test_manual_native_targets_reach_existing_producers_and_matrix(self):
        with PlanFixture() as fixture:
            output = fixture.plan(self, event='workflow_dispatch', native_targets=['test-logic'])
            self.assertEqual(json.loads(output['native_targets']), ['test-logic'])
            self.assertEqual(output['native'], 'true')
            self.assertEqual(output['retry'], 'false')
            self.assertEqual(output['quarantine'], 'off')
            [row] = json.loads(output['macos_matrix'])['include']
            self.assertEqual(row['targets'], ['test-logic'])
            self.assertEqual(row['part'], 'all')

    def test_plan_step_serializes_the_value_owners_result(self):
        with PlanFixture() as fixture:
            fixture.write('tests/ci/ci_plan.py', """from types import SimpleNamespace

def plan(selection, *, event_name, draft, promotion, change_kind, compile_only, full_selection, carried):
    return SimpleNamespace(outputs=dict(owner='called', event=event_name, draft=draft,
        promotion=promotion, kind=change_kind.value, base=selection['base'], compile_only=compile_only,
        full_selection=full_selection),
        selection=dict(summary='from owner'))
""")
            candidate = fixture.commit()
            output = fixture.plan(self, candidate=candidate, draft=True)
            self.assertEqual(output, dict(owner='called', event='pull_request', draft='true',
                promotion='false', kind='normal', base=fixture.base, compile_only='false',
                candidate_ref=candidate, full_selection='false'))
            built = fixture.plan(self, candidate=candidate, event='push', compile_only=True)
            self.assertEqual((built['event'], built['compile_only']), ('push', 'true'))
            full = fixture.plan(self, candidate=candidate, event='workflow_dispatch', full_selection=True)
            self.assertEqual(full['full_selection'], 'true')
            summary = (fixture.root / 'summary').read_text()
            self.assertIn('"summary": "from owner"', summary)

    def test_plan_checks_whitespace_and_invalid_base(self):
        with PlanFixture() as fixture:
            fixture.write('README.md', 'Trailing whitespace.  \n')
            candidate = fixture.commit()
            failed = fixture.run(candidate=candidate)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn('trailing whitespace', failed.stdout)
            self.assertNotEqual(fixture.run(base='missing-ref', candidate=candidate).returncode, 0)

    def test_empty_deleted_and_asset_classification(self):
        with PlanFixture() as fixture:
            empty = fixture.plan(self)
            self.assertEqual(empty['change_kind'], 'normal')
            self.assertEqual(empty['native'], 'false')
            (fixture.repo / 'README.md').unlink()
            deleted = fixture.commit()
            self.assert_documentation_plan(fixture.plan(self, candidate=deleted))
            fixture.git('reset', '--hard', fixture.base)
            fixture.write('docs/images/screen.png', 'asset\n')
            asset = fixture.commit()
            output = fixture.plan(self, candidate=asset)
            self.assert_documentation_plan(output)

    def test_documentation_plan_flows_through_real_linux_and_admission_scripts(self):
        workflow = CHECK.read_text()
        linux = LINUX_PARTS.read_text()
        admission = step_script(job(workflow, 'admission'), 'Require candidate acceptance')
        with PlanFixture() as fixture:
            fixture.write('README.md', 'First sentence. Second sentence.\n')
            candidate = fixture.commit()
            output = fixture.plan(self, candidate=candidate)
            results = dict(plan='success', policy='skipped', linux='success', macos='skipped',
                           cache_execution='skipped', pr_linux='skipped',
                           linux_build='skipped', linux_build_unit='skipped',
                           linux_suites='skipped', macos_typecheck='skipped')
            for name, script in (('linux', linux), ('admission', admission)):
                result = self.aggregate(workflow, name, script, output, results)
                self.assertEqual(result.returncode, 0, result.stderr)

    @staticmethod
    def aggregate(workflow, name, script, output, results, draft=False, promotion_head=''):
        results = {'linux_early_units': 'skipped', **results}
        env = {}
        body = job(workflow, name)
        if name == 'admission':
            body = body.split('      - name: Require candidate acceptance\n', 1)[1].split('\n      - ', 1)[0]
        elif name == 'linux':
            body = body.split('      - name: Require every selected Linux part\n', 1)[1].split('\n      - ', 1)[0]
        for key, expression in re.findall(r'(?m)^          ([A-Z_]+): \$\{\{ (.*?) \}\}$', body):
            if expression.startswith('needs.plan.outputs.'):
                env[key] = output[expression.removeprefix('needs.plan.outputs.')]
            elif expression == 'github.event.pull_request.draft':
                env[key] = str(draft).lower()
            elif expression == 'github.token':
                continue
            elif expression == 'inputs.promotion-head':
                env[key] = promotion_head
            else:
                env[key] = results[expression.split('.')[1]]
        assert env
        return subprocess.run(['bash', '-euc', script], env=env, capture_output=True, text=True)

    def test_draft_quick_plan_cannot_replace_ready_acceptance(self):
        workflow = CHECK.read_text()
        linux = LINUX_PARTS.read_text()
        admission = step_script(job(workflow, 'admission'), 'Require candidate acceptance')
        path = 'build.zig'
        with PlanFixture() as fixture:
            before = (fixture.repo / path).read_text() if (fixture.repo / path).exists() else ''
            fixture.write(path, before + '\n// fixture change\n')
            candidate = fixture.commit()
            draft = fixture.plan(self, candidate=candidate, draft=True)
            self.assertEqual(draft['change_kind'], 'normal')
            self.assertEqual(draft['draft_run'], 'true')
            self.assert_quick_plan(draft)
            results = {name: 'skipped' for name in (
                'policy', 'macos', 'cache_execution', 'pr_linux',
                'linux_build', 'linux_build_unit', 'linux_suites', 'macos_typecheck')}
            results.update(plan='success', linux='success')
            self.assertEqual(self.aggregate(workflow, 'linux', linux, draft, results, draft=True).returncode, 0)
            refused = self.aggregate(workflow, 'admission', admission, draft, results, draft=True)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn('A draft never admits', refused.stdout)
            ready = fixture.plan(self, candidate=candidate)
            self.assertEqual(ready['change_kind'], 'normal')
            self.assertEqual(ready['draft_run'], 'false')
            self.assertTrue(json.loads(ready['targets']))
            self.assertEqual(ready['pr_job'], 'true')
            selected = dict(results, pr_linux='success')
            self.assertEqual(self.aggregate(workflow, 'linux', linux, ready, selected).returncode, 0)
            for part in ('pr_linux',):
                for value in ('skipped', 'failure', 'cancelled'):
                    with self.subTest(part=part, value=value):
                        self.assertNotEqual(self.aggregate(workflow, 'linux', linux, ready,
                            dict(selected, **{part: value})).returncode, 0)
            for part in ('policy', 'linux_build', 'linux_build_unit', 'linux_suites', 'macos_typecheck'):
                with self.subTest(ran_beside_the_single_job=part):
                    self.assertNotEqual(self.aggregate(workflow, 'linux', linux, ready,
                        dict(selected, **{part: 'success'})).returncode, 0)
            accepted = dict(selected,
                macos='success' if ready['native'] == 'true' else 'skipped',
                cache_execution='success' if ready['cache_execution'] == 'true' else 'skipped')
            result = self.aggregate(workflow, 'admission', admission, ready, accepted)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertNotEqual(self.aggregate(workflow, 'admission', admission, draft, results).returncode, 0)

    def test_a_branch_that_merged_main_gets_only_its_own_diffs_pr_tier(self):
        workflow = CHECK.read_text()
        linux = LINUX_PARTS.read_text()
        with PlanFixture() as fixture:
            fixture.git('checkout', '-qb', 'feature')
            fixture.write('README.md', 'Feature documentation.\n')
            fixture.commit()
            fixture.git('checkout', '-q', 'main')
            fixture.write('src/history_memo.zig', 'const new_main = true;\n')
            main = fixture.commit()
            fixture.git('checkout', '-q', 'feature')
            fixture.git('-c', 'user.name=t', '-c', 'user.email=t@t', 'merge', '--no-ff', '-qm', 'integrate main', 'main')
            branch = fixture.git('rev-parse', 'HEAD')
            fixture.git('checkout', '-qb', 'candidate', 'main')
            fixture.git('-c', 'user.name=t', '-c', 'user.email=t@t', 'merge', '--no-ff', '-qm', 'candidate merge', 'feature')
            candidate = fixture.git('rev-parse', 'HEAD')
            self.assertEqual(fixture.git('rev-parse', 'HEAD^1'), main)
            self.assertEqual(fixture.git('rev-parse', 'HEAD^2'), branch)
            output = fixture.plan(self, base=main, candidate=candidate)
            self.assertEqual(output['candidate_ref'], candidate)
            self.assertEqual(output['change_kind'], 'documentation')
            self.assertEqual(json.loads(output['targets']), [])
            self.assertEqual(json.loads(output['linux_compile_targets']), [])
            self.assertEqual(output['pr_job'], 'false')
            self.assertEqual(json.loads(output['pr_setup_targets']), [])
            self.assertEqual(output['linux_matrix'], '{"include": []}')
            results = dict(plan='success', policy='skipped', pr_linux='skipped', linux_build='skipped',
                           linux_build_unit='skipped', linux_suites='skipped', macos_typecheck='skipped')
            self.assertEqual(self.aggregate(workflow, 'linux', linux, output, results).returncode, 0)
            self.assertNotEqual(self.aggregate(workflow, 'linux', linux, output,
                dict(results, pr_linux='success')).returncode, 0)

    def test_linux_suite_scheduling_uses_execution_not_compile_selection(self):
        from ci_plan import plan
        from docs_only import ChangeKind
        from types import SimpleNamespace
        expression = re.search(r"(?m)^    if: \$\{\{ (.*) \}\}$", job(CHECK.read_text(), 'linux_suites'))[1]
        expression = expression.replace('inputs.release-version', "''").replace('&&', 'and').replace('||', 'or').replace('!cancelled()', 'not cancelled()')
        for targets in ([], ['test-native']):
            for required in (False, True):
                source = dict(select([], 'review', set(build_files.steps())), targets=targets,
                              fast_targets=targets, unit_compile_required=required)
                ready = plan(source, event_name='pull_request', draft=False,
                             promotion=False, change_kind=ChangeKind.NORMAL).outputs
                self.assertTrue(ready['pr_job'])
                output = plan(source, event_name='workflow_dispatch', draft=False,
                              promotion=False, change_kind=ChangeKind.NORMAL, full_selection=True).outputs
                encoded = {key: json.dumps(value) if not isinstance(value, str) else value
                           for key, value in output.items()}
                for build in ('success', 'skipped', 'failure'):
                    for unit in ('success', 'skipped', 'failure'):
                        for cancelled in (False, True):
                            with self.subTest(targets=targets, required=required, build=build,
                                              unit=unit, cancelled=cancelled):
                                needs = SimpleNamespace(plan=SimpleNamespace(outputs=SimpleNamespace(**encoded)),
                                    linux_build=SimpleNamespace(result=build),
                                    linux_build_unit=SimpleNamespace(result=unit))
                                scheduled = eval(expression, {'__builtins__': {}, 'needs': needs,
                                    'cancelled': lambda: cancelled, 'contains': lambda values, value: value in values,
                                    'fromJSON': json.loads})
                                self.assertEqual(scheduled, bool(targets) and not cancelled
                                                 and build == 'success' and unit in ('success', 'skipped'))

    def test_linux_producer_and_restore_share_compile_identity_not_execution_targets(self):
        workflow = CHECK.read_text()
        for name in ('linux_build', 'linux_build_unit'):
            self.assertIn('TARGETS: ${{ needs.plan.outputs.linux_compile_targets }}', job(workflow, name))
        suites = job(workflow, 'linux_suites')
        restore = suites.split('- name: Use the verified producer artifact or compile locally', 1)[1].split('      - ', 1)[0]
        self.assertIn('TARGETS: ${{ needs.plan.outputs.linux_compile_targets }}', restore)
        self.assertIn('TARGETS: ${{ toJSON(matrix.targets) }}', suites)

    def test_linux_qualification_joins_the_archive_or_one_shared_fallback(self):
        from types import SimpleNamespace

        workflow = CHECK.read_text()
        suites = job(workflow, 'linux_suites')
        fallback = job(workflow, 'linux_fallback')
        self.assertIn('linux_archive', job_needs(suites))
        self.assertIn('linux_fallback', job_needs(suites))
        self.assertEqual(job_needs(job(workflow, 'linux_early_units')), ['plan', 'linux_build_unit'])
        self.assertNotIn('linux_arm_archive', job_needs(suites))
        self.assertNotIn('darwin_archive', job_needs(suites))

        def condition(body, needs, version):
            expression = re.search(r"(?m)^    if: \$\{\{ (.*) \}\}$", body)[1]
            expression = (expression.replace('!cancelled()', 'True').replace('&&', 'and')
                          .replace('||', 'or').replace('inputs.release-version', repr(version)))
            return eval(expression, {'__builtins__': {}, 'needs': needs,
                                     'contains': lambda values, value: value in values, 'fromJSON': json.loads})

        plan = SimpleNamespace(outputs=SimpleNamespace(pr_job='false', compile_only='false', targets='["check-full"]'))
        for version, result, artifact, backup, runs_backup, runs_suites in (
            ('', 'skipped', '', 'skipped', False, True),
            ('0.80.0', 'success', '123', 'skipped', False, True),
            ('0.80.0', 'success', '', 'skipped', True, False),
            ('0.80.0', 'failure', '', 'skipped', True, False),
            ('0.80.0', 'failure', '', 'success', True, True),
        ):
            with self.subTest(version=version, result=result, artifact=artifact, backup=backup):
                needs = SimpleNamespace(plan=plan, linux_build=SimpleNamespace(result='success'),
                                        linux_build_unit=SimpleNamespace(result='success'),
                                        linux_archive=SimpleNamespace(result=result, outputs=SimpleNamespace(artifact=artifact)),
                                        linux_fallback=SimpleNamespace(result=backup))
                self.assertEqual(condition(fallback, needs, version), runs_backup)
                self.assertEqual(condition(suites, needs, version), runs_suites)

    def test_compile_only_plan_flows_through_the_real_linux_aggregate(self):
        workflow = CHECK.read_text()
        linux = LINUX_PARTS.read_text()
        with PlanFixture() as fixture:
            fixture.write('README.md', 'Main moved. Same line.\n')
            candidate = fixture.commit()
            output = fixture.plan(self, candidate=candidate, event='push', compile_only=True)
            self.assertEqual(output['compile_only'], 'true')
            self.assertEqual(json.loads(output['targets']), ['check', 'test-logic'])
            built = {name: 'skipped' for name in ('policy', 'macos', 'cache_execution', 'linux_suites', 'pr_linux')}
            built.update(plan='success', linux_build='success', linux_build_unit='success',
                         macos_typecheck='success')
            result = self.aggregate(workflow, 'linux', linux, output, built)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for part in ('plan', 'linux_build', 'linux_build_unit', 'macos_typecheck'):
                for value in ('skipped', 'failure', 'cancelled'):
                    with self.subTest(part=part, result=value):
                        self.assertNotEqual(self.aggregate(workflow, 'linux', linux, output,
                                                           dict(built, **{part: value})).returncode, 0)
            for part in ('policy', 'linux_suites'):
                with self.subTest(ran=part):
                    self.assertNotEqual(self.aggregate(workflow, 'linux', linux, output,
                                                       dict(built, **{part: 'success'})).returncode, 0)
            for part in ('policy', 'linux_suites'):
                self.assertIn("needs.plan.outputs.compile_only == 'false'", job(workflow, part).split('\n    if:', 1)[1].split('\n', 1)[0])

    def test_only_a_new_head_reopen_or_readiness_starts_a_candidate(self):
        on = CHECK.read_text().split('\npermissions:', 1)[0]
        events = re.search(r'types: \[(.*?)\]', on)[1].split(', ')
        self.assertEqual(set(events), {'opened', 'synchronize', 'reopened', 'ready_for_review'})


def job_needs(body):
    match = re.search(r'(?m)^    needs: (?:\[(.*?)\]|(\w+))$', body)
    return [name.strip() for name in (match[1] or match[2]).split(',')] if match else []


def translate(expression, root, outputs, results, variables):
    expression = re.sub(rf"needs\.{root}\.outputs\.(\w+)", lambda match: repr(outputs.get(match[1], '')), expression)
    expression = re.sub(r"needs\.\w+\.outputs\.\w+", "''", expression)
    expression = expression.replace('inputs.promotion-head', "''").replace('inputs.release-version', "''")
    expression = re.sub(r"vars\.(\w+)", lambda match: repr(variables.get(match[1], '')), expression)
    expression = re.sub(r"needs\.(\w+)\.result", lambda match: repr(results[match[1]]), expression)
    expression = re.sub(r"contains\(fromJSON\('(\[[^']*\])'\), ('[^']*')\)", r'(\2 in \1)', expression)
    expression = expression.replace('github.event.repository.private', 'False')
    expression = expression.replace('!cancelled()', 'True').replace('cancelled()', 'False')
    expression = expression.replace('always()', 'True').replace('failure()', 'False')
    expression = expression.replace('&&', ' and ').replace('||', ' or ')
    return re.sub(r'!(?!=)', ' not ', expression)


def jobs_running(workflow, outputs, event, root='plan', root_result='success', variables=None, names=None, settled=None):
    results = {root: root_result, **(settled or {})}
    runs = {root} if root_result == 'success' else set()
    text = workflow.split('\njobs:', 1)[1]

    def result(name):
        if name not in results:
            body = job(workflow, name)
            for dependency in job_needs(body):
                result(dependency)
            needs_ok = all(results[dependency] == 'success' for dependency in job_needs(body))
            condition = re.search(r'(?m)^    if: \$\{\{ (.*) \}\}$', body)
            if condition is None:
                ok = needs_ok
            else:
                expression = condition[1].replace('github.event_name', repr(event))
                value = bool(eval(translate(expression, root, outputs, results, variables or {}),
                                  {'__builtins__': {}}, {}))
                status = any(function in expression for function in ('always()', 'cancelled()', 'failure()', 'success()'))
                ok = value and (status or needs_ok)
            results[name] = 'success' if ok else 'skipped'
            if ok:
                runs.add(name)
        return results[name]

    for name in names or re.findall(r'(?m)^  ([a-z_]+):$', text):
        result(name)
    return runs


PROMOTE = ROOT / '.github/workflows/promote.yml'
PROMOTE_JOBS = ('qualify', 'release', 'website', 'dependency_lag', 'race_sweep')


class PromoteJobGraphTest(unittest.TestCase):
    def runs(self, batch, outputs, variables=None, settled=None):
        return jobs_running(PROMOTE.read_text(), outputs, 'workflow_dispatch', root='batch', root_result=batch,
                            variables=variables, names=PROMOTE_JOBS, settled=settled)

    def test_each_batch_result_runs_exactly_its_jobs(self):
        idle = {'size': '0', 'reuse': 'false', 'weekly': 'false', 'daily': 'false', 'scheduled': 'true'}
        cases = {
            'red HEAD, weekly and daily': ('failure', dict(idle, weekly='true', daily='true'), {'dependency_lag', 'race_sweep'}),
            'red HEAD, weekly only': ('failure', dict(idle, weekly='true'), {'dependency_lag'}),
            'red HEAD, daily only': ('failure', dict(idle, daily='true'), {'race_sweep'}),
            'red HEAD, neither': ('failure', idle, set()),
            'batch failed with no outputs': ('failure', {}, set()),
            'batch skipped': ('skipped', {}, set()),
            'stable holds HEAD': ('success', idle, {'batch'}),
            'stable holds HEAD, weekly': ('success', dict(idle, weekly='true'), {'batch', 'dependency_lag'}),
            'green record reused': ('success', dict(idle, size='2', reuse='true', run='41', version='0.80.0'),
                                    {'batch', 'release', 'website'}),
            'normal qualify': ('success', dict(idle, size='2'), {'batch', 'qualify', 'release', 'website'}),
        }
        for case, (batch, outputs, expected) in cases.items():
            with self.subTest(case=case):
                self.assertEqual(self.runs(batch, outputs), expected | ({'batch'} if batch == 'success' else set()))
        with self.subTest(case='paused scheduled releases still qualify main HEAD'):
            self.assertEqual(self.runs('success', dict(idle, size='2'), variables={'SCHEDULED_RELEASES': 'paused'}),
                             {'batch', 'qualify'})
        with self.subTest(case='paused scheduled releases hold a reused green record'):
            self.assertEqual(self.runs('success', dict(idle, size='2', reuse='true', run='41', version='0.80.0'),
                                       variables={'SCHEDULED_RELEASES': 'paused'}), {'batch'})
        with self.subTest(case='paused scheduled releases still let a manual promotion publish'):
            self.assertEqual(self.runs('success', dict(idle, size='2', reuse='true', run='41', version='0.80.0',
                                                       scheduled='false'),
                                       variables={'SCHEDULED_RELEASES': 'paused'}),
                             {'batch', 'release', 'website'})
        with self.subTest(case='a red qualification starts no website update'):
            self.assertEqual(self.runs('success', dict(idle, size='2'), settled={'qualify': 'failure'}), {'batch'})
        with self.subTest(case='a release that failed after publishing still starts the website update'):
            self.assertEqual(self.runs('success', dict(idle, size='2'), settled={'release': 'failure'}),
                             {'batch', 'qualify', 'website'})

    def test_the_website_job_starts_the_update_and_a_failed_start_only_marks_the_job(self):
        text = PROMOTE.read_text()
        website = job(text, 'website')
        self.assertIn('continue-on-error: true', website)
        self.assertIn('environment: website', website)
        self.assertIn('GH_TOKEN: ${{ secrets.WEBSITE_ACTIONS_TOKENS }}', website)
        start = 'workflow run browser-trial.yml --repo DivyanshGolyan/ruicode.com --ref main -f publish=true'
        for status in (0, 1):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as directory:
                called = Path(directory) / 'called'
                gh = Path(directory) / 'gh'
                gh.write_text(f'#!/bin/sh\necho "$*" >> {called}\nexit {status}\n')
                gh.chmod(0o755)
                ran = subprocess.run(['bash', '-e', '-c', step_script(text, 'Start the ruicode.com update')],
                                     env={'PATH': f'{directory}:/usr/bin:/bin'}, capture_output=True, text=True)
                self.assertEqual((ran.returncode, called.read_text()), (status, start + '\n'))
                self.assertEqual(f'then run: gh {start}' in ran.stdout, status == 1)


class JobGraphTest(unittest.TestCase):
    def runs(self, fixture, event='pull_request', **kwargs):
        output = fixture.plan(self, event=event, **kwargs)
        workflow = CHECK.read_text()
        draft = event == 'pull_request' and kwargs.get('draft', False)
        self.assertIn("github.event_name != 'pull_request' || !github.event.pull_request.draft", job(workflow, 'plan'))
        return jobs_running(workflow, output, event, root_result='skipped' if draft else 'success')

    def test_selected_checks_only_supersede_pushes_to_the_same_pr(self):
        from types import SimpleNamespace
        group = re.search(r'(?m)^concurrency:\n  group: (.*)\n  cancel-in-progress: true$', CHECK.read_text())[1]

        def key(number=None, sha='a', base='main', promotion=False, compile_only=False):
            head = SimpleNamespace(sha=sha, repo=SimpleNamespace(full_name='o/r' if number else ''),
                                   ref='topic' if number else '')
            pull = SimpleNamespace(number=number, head=head, base=SimpleNamespace(ref=base))
            github = SimpleNamespace(event=SimpleNamespace(pull_request=pull), repository='o/r', sha=sha,
                                     event_name='pull_request' if number else 'workflow_dispatch',
                                     ref_name=f'{number}/merge' if number else 'main',
                                     workflow='Promote' if promotion else 'Selected checks')
            inputs = SimpleNamespace(promotion=promotion, compile_only=compile_only)

            def render(match):
                expression = translate(match[1], 'plan', {}, {}, {})
                return str(eval(expression, {'__builtins__': {}, 'github': github, 'inputs': inputs, 'format': str.format}))
            return re.sub(r'\$\{\{ (.*?) \}\}', render, group).casefold()

        self.assertNotEqual(key(5), key(6, base='stable'))
        self.assertEqual(key(5), key(5, sha='b'))
        self.assertEqual(key(), 'selected-workflow_dispatch-o/r-main')
        self.assertEqual(key(promotion=True), 'selected-workflow_dispatch-o/r-main-promotion-promote')
        self.assertEqual(key(compile_only=True), 'selected-workflow_dispatch-o/r-main-compile')

    def test_a_pull_request_push_runs_only_the_linux_part_and_admission(self):
        macos = {'macos_build', 'macos_suites', 'macos', 'linux'}
        with PlanFixture() as fixture:
            fixture.write('build.zig', plan_sources()['build.zig'] + '\n// fixture change\n')
            candidate = fixture.commit()
            ready = self.runs(fixture, candidate=candidate)
            self.assertEqual(ready, {'plan', 'pr_linux', 'admission'})
            draft = self.runs(fixture, candidate=candidate, draft=True)
            self.assertEqual(draft, {'admission'})
        with PlanFixture() as fixture:
            fixture.write('README.md', 'First sentence. Second sentence.\n')
            candidate = fixture.commit()
            documentation = self.runs(fixture, candidate=candidate)
            self.assertEqual(documentation, {'plan', 'admission'})
        for runs in (ready, draft, documentation):
            self.assertFalse(macos & runs)

    def test_the_mac_build_starts_only_after_a_successful_plan(self):
        for plan, starts in (('success', True), ('failure', False)):
            runs = jobs_running(CHECK.read_text(), {'native': 'true'}, 'workflow_call', root_result=plan,
                                names=['macos_build'])
            self.assertEqual('macos_build' in runs, starts, plan)

    def test_non_pull_request_events_keep_the_macos_jobs_and_the_linux_aggregate(self):
        with PlanFixture() as fixture:
            fixture.write('build.zig', plan_sources()['build.zig'] + '\n// fixture change\n')
            candidate = fixture.commit()
            dispatched = self.runs(fixture, event='workflow_dispatch', candidate=candidate,
                                   native_targets=['test-logic'])
            self.assertTrue({'macos_build', 'macos_suites', 'macos', 'linux'} <= dispatched)
            self.assertFalse({'admission', 'pr_linux'} & dispatched)
            focused = self.runs(fixture, event='workflow_dispatch', candidate=candidate)
            self.assertEqual(focused, {'plan', 'pr_linux', 'linux'})
            promoted = self.runs(fixture, event='workflow_call', candidate=candidate, promotion=True)
            self.assertTrue({'macos_build', 'macos_suites', 'linux'} <= promoted)
            self.assertFalse({'admission', 'pr_linux'} & promoted)
            compiled = self.runs(fixture, event='workflow_call', candidate=candidate, compile_only=True)
            self.assertTrue({'linux'} <= compiled)
            self.assertFalse({'admission', 'macos_build', 'macos_suites', 'macos'} & compiled)

    def test_pull_request_gates_are_declared_where_the_graph_test_reads_them(self):
        text = CHECK.read_text()
        linux, admission = job(text, 'linux'), job(text, 'admission')
        self.assertIn("github.event_name != 'pull_request'", linux)
        self.assertIn("if: ${{ !cancelled() && github.event_name == 'pull_request' }}", admission)
        def linux_step(body):
            step = body.split('- name: Require every selected Linux part', 1)[1].split('\n      - ', 1)[0]
            return re.findall(r'(?m)^          ([A-Z_]+): (.*)$', step), step.rsplit('run: ', 1)[1]
        self.assertEqual(linux_step(linux), linux_step(admission))
        self.assertEqual(linux_step(admission)[1].strip(), 'bash tests/ci/require_linux_parts.sh')
        self.assertNotIn('needs.linux.result', admission)


class ReleaseFlowTest(unittest.TestCase):
    def test_native_upgrade_keeps_its_original_lane_without_the_darwin_archive(self):
        workflow = CHECK.read_text()
        macos_upgrade = job(workflow, 'macos_upgrade')
        self.assertIn('release-artifact: ${{ needs.darwin_archive.outputs.artifact }}', macos_upgrade)
        self.assertIn("needs.darwin_archive.outputs.artifact != '' && contains(fromJSON(needs.plan.outputs.native_targets", macos_upgrade)
        suites = job(workflow, 'macos_suites')
        self.assertIn('DARWIN_RELEASE_ARTIFACT: ${{ needs.darwin_archive.outputs.artifact }}', suites)
        script = step_script(suites, 'Run required native targets')
        selection = re.search(r'(?ms)^if \[ -n "\$DARWIN_RELEASE_ARTIFACT" \]; then\n.*?^fi$', script)[0]
        targets = ['check-full', 'upgrade-integration', 'test-logic']
        for artifact, expected in (('', targets), ('123', ['check-full', 'test-logic'])):
            with self.subTest(artifact=artifact):
                selected = subprocess.check_output(['bash', '-euc', selection + '\nprintf "%s" "$TARGETS"'],
                                                   env=dict(os.environ, TARGETS=json.dumps(targets), DARWIN_RELEASE_ARTIFACT=artifact))
                self.assertEqual(json.loads(selected), expected)

    def test_successful_darwin_job_without_artifact_cannot_qualify_release(self):
        collector = job(CHECK.read_text(), 'release_checks')
        script = step_script(collector, 'Collect the required release results for the qualification verdict')
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'results'
            results = dict(REQUIRED='success success success', PLANNED='success success success success',
                           DARWIN_RESULT='success', VERSION='0.80.0', GITHUB_OUTPUT=str(output))
            for artifact in ('', '123'):
                with self.subTest(artifact=artifact):
                    output.unlink(missing_ok=True)
                    subprocess.run(['bash', '-euc', script], env=dict(results, DARWIN_ARTIFACT=artifact), check=True)
                    self.assertEqual('failure' not in output.read_text(), bool(artifact))

    def test_no_second_promotion_authority_or_global_issue_hold_remains(self):
        for name in ('.github/workflows/auto-land.yml', 'tests/ci/auto_land.py',
                     'tests/ci/stable_hold.py', 'tests/ci/test_stable_hold.py'):
            with self.subTest(path=name):
                self.assertFalse((ROOT / name).exists())
        for path in (ROOT / '.github/workflows').glob('*.yml'):
            with self.subTest(workflow=path.name):
                self.assertNotRegex(path.read_text(), r'auto_land|auto-land\.yml|stable_hold|completed_run')

    def test_only_promote_publishes_main(self):
        for workflow, expected in ((RELEASE, ['promote.yml']), (RELEASE_BUILD, ['check.yml']),
                                   (RELEASE_PLATFORM, ['check.yml']),
                                   (UPGRADE, ['check.yml']), (RENDERER, ['check.yml']),
                                   (TIER, ['promote.yml'])):
            release = workflow.read_text().split('\npermissions:', 1)[0]
            self.assertIn('  workflow_call:', release)
            for trigger in ('push:', 'workflow_dispatch:', 'workflow_run:', 'schedule:'):
                if workflow not in (UPGRADE, RENDERER) or trigger != 'workflow_dispatch:':
                    self.assertNotIn(trigger, release)
            callers = [path.name for path in (ROOT / '.github/workflows').glob('*.yml')
                       if f'uses: ./.github/workflows/{workflow.name}' in path.read_text()]
            self.assertCountEqual(callers, expected)
        promote = PROMOTE.read_text()
        self.assertEqual(re.findall(r'(?m)^  ([a-z_]+):', promote.split('\npermissions:', 1)[0]),
                         ['workflow_dispatch'])
        selected = CHECK.read_text().split('\npermissions:', 1)[0]
        self.assertIn('  pull_request:', selected)
        self.assertNotIn('  push:', selected)
        self.assertNotIn('workflow_run:', selected)

    def test_scheduled_promotion_qualifies_main_head_and_files_main_red(self):
        self.assertFalse((ROOT / '.github/workflows/main-qualifier.yml').exists())
        self.assertFalse((ROOT / '.github/workflows/main-build.yml').exists())
        text = PROMOTE.read_text()
        on = text.split('\npermissions:', 1)[0]
        self.assertRegex(on, r'(?m)^      slot:\n        description: .*\n        type: boolean\n        required: false\n        default: false$')
        self.assertRegex(text, r"(?m)^concurrency:\n  group: \$\{\{ inputs.bisect-step != '' && 'promote-bisect' \|\| 'promote' \}\}\n  cancel-in-progress: false$")
        batch = job(text, 'batch')
        self.assertIn("github.ref == 'refs/heads/main'", batch)
        self.assertNotIn('github.event_name', text)
        self.assertEqual(batch.count('SCHEDULED: ${{ steps.slot.outputs.scheduled }}'), 2)
        self.assertIn('scheduled: ${{ steps.slot.outputs.scheduled }}', batch)
        self.assertIn('SLOT: ${{ inputs.slot }}', batch)
        self.assertIn('main_qualified.py choose --main "$MAIN_SHA" --sha "$CHOSEN"', batch)
        self.assertEqual(batch.count('--scheduled'), 1)
        self.assertIn('$( [ "$SCHEDULED" = true ] && echo --scheduled )', batch)
        qualify = job(text, 'qualify')
        self.assertIn('uses: ./.github/workflows/qualification-tier.yml', qualify)
        self.assertIn("red-label: ${{ needs.batch.outputs.scheduled == 'true' && 'main-red' || 'promotion-red' }}", qualify)
        self.assertIn('${{ github.workflow }}', UPGRADE.read_text().split('\nconcurrency:', 1)[1].split('\n\n', 1)[0])
        self.assertIn('github.workflow', RENDERER.read_text().split('\nconcurrency:', 1)[1].split('\n\n', 1)[0])
        self.assertIn('github.workflow', CHECK.read_text().split('\nconcurrency:', 1)[1].split('\n\n', 1)[0])

    def test_only_slot_dispatches_are_scheduled_and_take_no_sha(self):
        script = step_script(job(PROMOTE.read_text(), 'batch'), 'Name whether this run is a scheduled slot')
        rows = (
            ('true', '', 'true'),
            ('false', '', 'false'),
            ('false', 'qualified', 'false'),
            ('true', 'qualified', None),
        )
        for slot, sha, expected in rows:
            with self.subTest(slot=slot, sha=sha), tempfile.NamedTemporaryFile('r') as output:
                ran = subprocess.run(['bash', '-c', script], capture_output=True, text=True,
                                     env=dict(os.environ, SLOT=slot, CHOSEN=sha,
                                              GITHUB_OUTPUT=output.name))
                if expected is None:
                    self.assertNotEqual(ran.returncode, 0)
                    self.assertIn('slot takes no sha', ran.stdout)
                else:
                    self.assertEqual(ran.returncode, 0, ran.stderr)
                    self.assertEqual(output.read(), f'scheduled={expected}\n')

    def test_native_release_gates_require_their_producer_only_for_release_runs(self):
        check = CHECK.read_text()
        for gate in ('upgrade', 'renderer'):
            self.assertIn('release-artifact: ${{ needs.linux_archive.outputs.artifact }}', job(check, gate))
        for body, sha in ((UPGRADE.read_text(), 'candidate-ref'), (RENDERER.read_text(), 'ref'),
                          (job(check, 'memory'), 'promotion-head')):
            step = body.split('id: release\n', 1)[1].split('\n      - ', 1)[0]
            self.assertIn("if: ${{ inputs.release-version != '' }}", step)
            self.assertIn('VERSION: ${{ inputs.release-version }}', step)
            self.assertIn('SHA: ${{ inputs.' + sha + ' }}', step)
            if sha != 'promotion-head':
                self.assertIn('ARTIFACT_ID: ${{ inputs.release-artifact }}', step)
            self.assertIn('run: python3 -B tests/ci/native_release_gate.py', step)
            self.assertIn('RUI_UNDER_TEST: ${{ steps.release.outputs.rui }}', body)

    def test_memory_gates_the_release_archive_and_never_skips(self):
        memory = job(CHECK.read_text(), 'memory')
        self.assertEqual(job_needs(memory), ['linux_archive'])
        self.assertIn("inputs.release-version == '' || needs.linux_archive.result == 'success'", memory)
        self.assertIn('ref: ${{ inputs.promotion-head }}', memory)
        self.assertIn('targets: \'["host-memory"]\'', memory)
        self.assertIn('ARTIFACT_ID: ${{ needs.linux_archive.outputs.artifact }}', memory)
        self.assertIn('VERSION: ${{ inputs.release-version }}', memory)
        self.assertIn('RUI_HOST_MEMORY_NOTES: ${{ runner.temp }}/host-memory.md', memory)
        self.assertIn('python3 -B tests/ci/steps.py --output-root "$RUNNER_TEMP/memory"', memory)
        self.assertIn('\'host-memory=zig build host-memory --summary all ${RUI_UNDER_TEST:+"-Drui-under-test=$RUI_UNDER_TEST"}\'', memory)
        upload = memory.split('Retain the Host memory table', 1)[1]
        self.assertIn('if: ${{ always() }}', upload)
        self.assertIn('name: rui-host-memory', upload)
        self.assertIn('path: ${{ runner.temp }}/host-memory.md', upload)
        self.assertEqual(permissions_of(memory), {'contents': 'read', 'actions': 'read'})

    def test_one_tier_owns_qualification_and_its_verdict(self):
        text = TIER.read_text()
        on = text.split('\npermissions:', 1)[0]
        self.assertEqual(re.findall(r'(?m)^  ([a-z_]+):', on), ['workflow_call'])
        self.assertEqual(re.findall(r'(?m)^      ([a-z-]+):\n        description', on), ['base', 'head', 'red-label', 'version'])
        self.assertEqual(re.findall(r'(?m)^  ([a-z_]+):', text.split('\njobs:\n', 1)[1]),
                         ['release_plan', 'selected', 'qualified', 'report'])
        self.assertNotRegex(text, r'/release\.yml|id-token|actions: write')
        selected = job(text, 'selected')
        self.assertIn('uses: ./.github/workflows/check.yml', selected)
        self.assertIn('promotion: true', selected)
        self.assertIn('promotion-head: ${{ inputs.head }}', selected)
        self.assertIn('base: ${{ inputs.base }}', selected)
        check = CHECK.read_text()
        release_plan = job(text, 'release_plan')
        self.assertEqual(permissions_of(release_plan), {'contents': 'write'})
        self.assertIn("github.ref == 'refs/heads/main'", release_plan)
        self.assertEqual(job_needs(selected), ['release_plan'])
        build = job(check, 'release_build')
        archives = ['linux_archive', 'linux_arm_archive', 'darwin_archive']
        self.assertEqual(job_needs(build), archives)
        self.assertIn('uses: ./.github/workflows/release-build.yml', build)
        self.assertIn('sha: ${{ inputs.promotion-head }}', build)
        for name, workflow, prerequisites in (
                ('upgrade', 'previous-release-upgrade.yml', ['linux_archive']),
                ('macos_upgrade', 'previous-release-upgrade.yml', ['plan', 'darwin_archive']),
                ('renderer', 'renderer-contracts.yml', archives)):
            body = job(check, name)
            self.assertIn(f'uses: ./.github/workflows/{workflow}', body)
            self.assertIn('${{ inputs.promotion-head }}', body)
            self.assertIn('batch-base: ${{ inputs.base }}', body)
            self.assertEqual(job_needs(body), prerequisites)
            self.assertIn('release-version: ${{ inputs.release-version }}', body)
        outcomes = job(check, 'release_checks')
        for gate in (*archives, 'release_build', 'upgrade', 'macos_upgrade', 'renderer', 'memory'):
            self.assertIn(gate, job_needs(outcomes))
            self.assertIn(f'${{{{ needs.{gate}.result }}}}', outcomes)
        qualified = job(text, 'qualified')
        self.assertEqual(job_needs(qualified), ['release_plan', 'selected'])
        self.assertIn('if: ${{ always() }}', qualified)
        self.assertEqual(permissions_of(qualified), {'contents': 'read', 'statuses': 'write'})
        script = step_script(qualified, 'Record the verdict on HEAD')
        self.assertIn('main_qualified.py verdict $RESULTS', script)
        self.assertIn('main_qualified.py record --sha "$HEAD_SHA" --state "$state" --run-id "$GITHUB_RUN_ID" --version "$VERSION"',
                      script)
        self.assertIn("${{ needs.selected.outputs.release-qualification || 'skipped' }}", qualified)
        self.assertIn('run: test "$STATE" = success', qualified.split('Require every selected qualification tier', 1)[1])
        report = job(text, 'report')
        self.assertIn('if: ${{ failure() }}', report)
        self.assertIn('WORKFLOW: ${{ github.workflow }}', report)
        self.assertIn('report_issue.py --workflow "$WORKFLOW" --run-id "$GITHUB_RUN_ID" --sha "$HEAD_SHA" --label "$RED_LABEL"',
                      report)
        workflows = {path.name: path.read_text() for path in (ROOT / '.github/workflows').glob('*.yml')}
        authorities = {
            'calls the release build': r'uses: \./\.github/workflows/release-build\.yml',
            'calls the upgrade check': r'uses: \./\.github/workflows/previous-release-upgrade\.yml',
            'calls the renderer contracts': r'uses: \./\.github/workflows/renderer-contracts\.yml',
            'runs Selected checks as a promotion': r'promotion: true',
            'derives a verdict': r'main_qualified\.py verdict',
            'records a final verdict': r'main_qualified\.py record [^\n]*--state "\$state"',
        }
        for what, pattern in authorities.items():
            with self.subTest(authority=what):
                self.assertEqual([name for name, body in sorted(workflows.items()) if re.search(pattern, body)],
                                 ['check.yml' if what.startswith('calls the') else 'qualification-tier.yml'])

    def test_promotion_publishes_only_after_every_tier_on_the_same_sha(self):
        text = PROMOTE.read_text()
        self.assertEqual(re.findall(r'(?m)^  ([a-z_]+):', text.split('\njobs:\n', 1)[1]), ['batch', 'qualify', 'release', 'website', 'dependency_lag', 'race_sweep', 'bisect'])
        self.assertIn("github.ref == 'refs/heads/main'", job(text, 'batch'))
        self.assertIn('main_qualified.py choose --main "$MAIN_SHA" --sha "$CHOSEN"', job(text, 'batch'))
        qualify = job(text, 'qualify')
        for line in ('uses: ./.github/workflows/qualification-tier.yml',
                     "if: ${{ needs.batch.outputs.size != '0' && needs.batch.outputs.reuse != 'true' }}",
                     'base: ${{ needs.batch.outputs.base }}', 'head: ${{ needs.batch.outputs.head }}',
                     "red-label: ${{ needs.batch.outputs.scheduled == 'true' && 'main-red' || 'promotion-red' }}"):
            self.assertIn(line, qualify)
        self.assertEqual(permissions_of(qualify), {'contents': 'write', 'actions': 'read', 'pull-requests': 'read',
                                                   'checks': 'read', 'statuses': 'write', 'issues': 'write'})
        release = job(text, 'release')
        self.assertIn('needs: [batch, qualify]', release)
        self.assertIn("if: ${{ !cancelled() && needs.batch.result == 'success' && needs.batch.outputs.size != '0' && "
                      "(needs.batch.outputs.reuse == 'true' || needs.qualify.result == 'success') && "
                      "!(needs.batch.outputs.scheduled == 'true' && vars.SCHEDULED_RELEASES == 'paused') }}", release)
        self.assertIn('sha: ${{ needs.batch.outputs.head }}', release)
        self.assertIn("version: ${{ needs.batch.outputs.reuse == 'true' && needs.batch.outputs.version"
                      " || needs.qualify.outputs.version }}", release)
        self.assertIn('value: ${{ jobs.release_plan.outputs.version }}', TIER.read_text())
        self.assertIn('artifact-run: ${{ needs.batch.outputs.run }}', release)
        publication = RELEASE.read_text()
        publish = job(publication, 'publish')
        self.assertIn('gh run download "$ARTIFACT_RUN"', publish)
        self.assertNotIn('gh run download "$GITHUB_RUN_ID"', publication)
        self.assertIn('npm_digests: ${{ steps.release.outputs.npm_digests }}', publish)
        npm = job(publication, 'npm_publish')
        self.assertNotIn('gh run download', npm)
        self.assertIn('gh release download "v$VERSION"', npm)
        self.assertIn('VERSION: ${{ inputs.version }}', npm)
        self.assertIn('DIGESTS: ${{ needs.publish.outputs.npm_digests }}', npm)
        self.assertNotRegex(publication, r'zig build|\.github/actions/setup')
        self.assertIn('rui-digests/SHA256SUMS', publication)
        self.assertIn('sha256sum --check --strict SHA256SUMS', publication)
        self.assertIn('name: rui-digests', RELEASE_BUILD.read_text())

    SUSPECTS = 'python3 -B tests/ci/promotion.py suspects --base "$BASE" --head "$HEAD_SHA"'

    @staticmethod
    def step_list(body):
        script = body.split('python3 -B tests/ci/steps.py', 1)[1].split('\n      - ', 1)[0]
        return [steps.parse(argument) for argument in shlex.split(script.replace('\\\n', ' '))
                if not argument.startswith('--') and '=' in argument and not argument.startswith('$')]

    def test_every_failed_promotion_step_ranks_only_its_jobs_record(self):
        check = CHECK.read_text()
        jobs = [('linux_suites', job(check, 'linux_suites'), 'run_selected.py'),
                ('macos_suites', job(check, 'macos_suites'), 'run_selected.py'),
                ('upgrade', job(UPGRADE.read_text(), 'upgrade'), 'steps.py'),
                ('contracts', job(RENDERER.read_text(), 'contracts'), 'steps.py'),
                ('memory', job(check, 'memory'), 'steps.py'),
                ('linux_early_units', job(check, 'linux_early_units'), 'run_selected.py')]
        for name, body, recorder in jobs:
            with self.subTest(job=name):
                self.assertNotIn('Bisect the promotion batch', body)
                suspects = body.split('      - name: Name the promotion suspects of each failed step\n', 1)[1]
                suspects = suspects.split('\n      - ', 1)[0]
                self.assertIn(f'        run: {self.SUSPECTS}', suspects)
                self.assertNotIn('steps.', suspects)
                self.assertNotIn('FAILED', suspects)
                self.assertIn(f'tests/ci/{recorder}', body.split('Name the promotion suspects', 1)[0])

    def test_promotion_step_lists_name_each_check_once_with_a_fresh_output(self):
        upgrade = self.step_list(job(UPGRADE.read_text(), 'upgrade'))
        self.assertEqual([name for name, _ in upgrade],
                         ['startup', 'current-upgrade', 'running-upgrade', 'plain-start-upgrade', 'previous-upgrade'])
        self.assertIn('previous_release_upgrade.py --running-host', dict(upgrade)['running-upgrade'])
        self.assertIn('previous_release_upgrade.py --running-host --plain-start', dict(upgrade)['plain-start-upgrade'])
        self.assertIn('$RUNNER_TEMP/previous-running-release', dict(upgrade)['running-upgrade'])
        self.assertIn('zig build host-launch-integration', dict(upgrade)['startup'])
        contracts = self.step_list(job(RENDERER.read_text(), 'contracts'))
        self.assertEqual([name for name, _ in contracts],
                         ['selftest', 'pty', 'ghostty', 'controls', 'recovery'])
        for name, command in upgrade + contracts:
            with self.subTest(step=name):
                self.assertNotIn('/contracts/', command)
                if '--output' in command:
                    self.assertIn('--output "$STEP_OUTPUT"', command)

    def test_promotion_startup_runs_in_the_required_upgrade_tier(self):
        tier = (ROOT / '.github/workflows/qualification-tier.yml').read_text()
        upgrade = UPGRADE.read_text()
        self.assertIn("upgrade-owns-startup: true", job(tier, "selected"))
        checks = CHECK.read_text()
        self.assertIn("uses: ./.github/workflows/previous-release-upgrade.yml", job(checks, "upgrade"))
        self.assertIn("upgrade", job_needs(job(checks, "release_checks")))
        self.assertIn("macos_upgrade", job_needs(job(checks, "release_checks")))
        for worker in ("linux_suites", "macos_suites"):
            self.assertIn("inputs.promotion && inputs.upgrade-owns-startup", job(checks, worker))
        self.assertIn("uses: ./.github/actions/darwin-tmpdir", upgrade)
        startup = next(line for line in upgrade.splitlines() if "'startup=" in line)
        self.assertIn('env ${RUI_STARTUP_TMPDIR:+"TMPDIR=$RUI_STARTUP_TMPDIR"}', startup)

    def test_standalone_upgrade_uses_the_verified_screen_observer_when_available(self):
        setup = (ROOT / '.github/actions/setup/action.yml').read_text()
        upgrade = UPGRADE.read_text()
        restore = setup.split('- uses: ./.github/actions/setup/screen-cache', 1)[1].split('    - name:', 1)[0]
        self.assertIn("inputs.reuse-screen-observer == 'true'", restore)
        self.assertIn("inputs.cold != 'true'", restore)
        self.assertIn("(inputs.cache-part || inputs.check-part) == 'compiled' && inputs.publish-caches", restore)
        self.assertIn("reuse-screen-observer: 'true'", upgrade)
        startup = next(line for line in upgrade.splitlines() if "'startup=" in line)
        self.assertIn('${RUI_CI_SCREEN_OBSERVER:+-Dci-targets=host-launch-integration '
                      '"-Dci-screen-observer=$RUI_CI_SCREEN_OBSERVER"}', startup)

    def test_upgrade_prepares_the_previous_release_before_any_check(self):
        body = job(UPGRADE.read_text(), 'upgrade')
        checks = body.index('tests/ci/steps.py')
        for setup in ('tests/ci/historical_upgrade_artifact.py',
                      'ref: ${{ steps.historical.outputs.source }}',
                      'mv .amp/previous-release "$RUNNER_TEMP/previous-release"',
                      'uses: actions/cache/restore@'):
            self.assertLess(body.index(setup), checks, setup)
        # Zig 0.17.1: a restored cache misses until its inputs are restatted.
        restat = '"$RUNNER_TEMP/zig-cache-restat" "$previous/.zig-cache/h"'
        fallback = body[body.index("- name: Restore the pinned previous release's compilation"):]
        self.assertIn("if: ${{ steps.historical.outputs.rui == '' }}", fallback.split('uses:', 1)[0])
        self.assertLess(body.index('uses: actions/cache/restore@'), body.index(restat))
        self.assertLess(body.index(restat), checks)


    def test_compiler_backed_acceptance_proof_uses_existing_cache_execution_job(self):
        workflow = CHECK.read_text()
        cache = job(workflow, 'cache_execution')
        proof = 'python3 -B -m unittest discover -s tests/ci -p native_acceptance_test.py -v'
        self.assertIn(proof, cache)
        self.assertLess(cache.index('uses: ./.github/actions/setup'), cache.index(proof))
        self.assertNotIn('native_acceptance', job(workflow, 'policy'))
        self.assertIn('timeout-minutes: 20', job(workflow, 'policy'))
        self.assertIn('timeout-minutes: 20', cache)
        discovered = unittest.defaultTestLoader.discover(str(ROOT / 'tests/ci'))
        def ids(suite):
            for test in suite:
                if isinstance(test, unittest.TestSuite):
                    yield from ids(test)
                else:
                    yield test.id()
        self.assertFalse(any('native_acceptance' in name for name in ids(discovered)))

    def test_candidate_jobs_are_read_only_and_cache_proof_adds_macos_in_promotion(self):
        for path in (CHECK, UPGRADE):
            with self.subTest(workflow=path.name):
                self.assertNotRegex(path.read_text(), r'(?:contents|actions|issues): write')
        cache = job(CHECK.read_text(), 'cache_execution')
        self.assertIn("""runner: ${{ fromJSON(inputs.promotion && '["ubuntu-24.04", "macos-15"]' || '["ubuntu-24.04"]') }}""", cache)


if __name__ == '__main__':
    unittest.main()
