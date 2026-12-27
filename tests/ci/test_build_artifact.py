import contextlib
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import build_artifact
import build_files
import native_release_gate
import run_selected


class HandoffTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        previous = Path.cwd()
        os.chdir(self.root)
        self.addCleanup(os.chdir, previous)
        self.enterContext(patch.dict(os.environ, dict(
            RUNNER_TEMP=str(self.root), GITHUB_RUN_ID='123', GITHUB_RUN_ATTEMPT='2',
            GITHUB_REPOSITORY='owner/repo', GH_TOKEN='download-token', GATE_LOG=str(self.root / 'gates'), GATE_EXIT='0',
            BUILD_EXIT='0', FLAKY=str(self.root / 'flaky'), ImageOS='ubuntu24', ImageVersion='20261012.334.1',
            GITHUB_STEP_SUMMARY=str(self.root / 'summary'), GITHUB_API_URL='https://api.github.com',
            PATH=str(self.root) + os.pathsep + os.environ['PATH'])))
        self.inputs = dict(format=5, pr_ci=False, tree='same-tree', targets=['test'], system='Linux', machine='x86_64',
                           compiler='b' * 64)
        self.git = self.enterContext(patch.object(build_artifact, 'git', return_value='source'))
        def identity(_, part, external_release=False):
            inputs = dict(copy.deepcopy(self.inputs), part=part)
            if external_release and part != 'unit':
                inputs['external_release'] = True
            return inputs

        self.enterContext(patch.object(build_artifact, 'identity', side_effect=identity))
        binary = build_artifact.roots()['binaries'] / 'test-tests'
        binary.parent.mkdir(parents=True)
        binary.write_text('#!/bin/sh\necho producer >> "$GATE_LOG"\nexit "$GATE_EXIT"\n')
        binary.chmod(0o751)
        packages = build_artifact.roots()['packages']
        packages.mkdir()
        (packages / 'pinned-source').write_text('downloaded source')
        build_artifact.package(['test'], self.root / 'upload')
        self.receipt = json.loads((self.root / 'upload/compiled.json').read_text())
        self.archive = (self.root / 'upload/compiled.tar.gz').read_bytes()
        os.environ['ImageVersion'] = '20261018.339.1'
        fetch = self.root / 'src/fetch_dependencies.sh'
        fetch.parent.mkdir()
        fetch.write_text('mkdir -p zig-pkg && echo fetched > zig-pkg/pinned-source\n')
        zig = self.root / 'zig'
        zig.write_text('''#!/usr/bin/env python3
import os
from pathlib import Path
import signal
import subprocess
import sys
if sys.argv[2] == 'ci-build':
    Path('compiled').write_text(' '.join(sys.argv[1:]))
    # A fresh fetch, or the package sources setup restored for a single job's own compile.
    assert Path('zig-pkg/pinned-source').read_text() in ('fetched\\n', 'restored by setup\\n')
    Path('compiled-packages').write_text(Path('zig-pkg/pinned-source').read_text())
    assert not Path('.zig-cache/o/ci-compiled').exists()
    if int(os.environ['BUILD_EXIT']):
        sys.exit(int(os.environ['BUILD_EXIT']))
    if '-Dci-targets=check-full' in sys.argv and not any(arg.startswith('-Drui-under-test=') for arg in sys.argv):
        if os.environ.get('TEST_RELEASE_AFTER_FALLBACK'):
            signal.alarm(90)
            Path('fallback-started').write_text('started\\n')
            # Only the producer's cancellation should release this fallback.
            Path('fallback-finish').read_bytes()
            sys.exit(91)
    destination = Path(sys.argv[sys.argv.index('--prefix') + 1]) / 'bin'
    destination.mkdir(parents=True, exist_ok=True)
    binary = destination / 'test-tests'
    binary.write_text('#!/bin/sh\\necho consumer >> "$GATE_LOG"\\nexit "$GATE_EXIT"\\n')
    binary.chmod(0o755)
    if '-Dci-targets=check-full' in sys.argv and not any(arg.startswith('-Drui-under-test=') for arg in sys.argv):
        (destination / 'rui-release-safe-check').write_text('locally compiled')
else:
    flaky = Path(os.environ['FLAKY'])
    if flaky.exists():
        flaky.unlink()
        sys.exit(9)
    root = 'unit-store-store_tests' if 'test-store' in sys.argv else 'unit-native-tests'
    binary = Path('.zig-cache/o/ci-compiled') / root
    if not binary.exists():
        binary = Path('.zig-cache/o/ci-compiled/test-tests')
    sys.exit(subprocess.run([str(binary)]).returncode)
''')
        zig.chmod(0o755)
        self.real_run = subprocess.run
        self.enterContext(patch.object(build_artifact.subprocess, 'run', side_effect=self.download_or_run))
        self.enterContext(patch.object(build_artifact, 'api',
                                       side_effect=self.artifact_metadata))
        self.refresh_download()

    def artifact_metadata(self, path):
        artifact_id = path.split('/')[-1]
        return {'id': int(artifact_id), **self.downloads[artifact_id][1]}

    def refresh_download(self):
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as zipped:
            zipped.writestr('compiled.json', json.dumps(self.receipt))
            zipped.writestr('compiled.tar.gz', self.archive)
        self.download = output.getvalue()
        self.metadata = dict(expired=False, workflow_run=dict(id=123),
                             digest='sha256:' + hashlib.sha256(self.download).hexdigest())
        self.downloads = {'101': (self.download, self.metadata)}

    def download_or_run(self, command, **kwargs):
        if command[0] == 'curl':
            kwargs['stdout'].write(self.downloads[command[-1].split('/')[-2]][0])
            return subprocess.CompletedProcess(command, 0)
        return self.real_run(command, **kwargs)

    def gates(self, *options, targets='["test"]'):
        (self.root / 'gates').unlink(missing_ok=True)
        with patch.object(sys, 'argv', ['run_selected.py', targets,
                                       '--ci-artifacts', '.zig-cache/o/ci-compiled', *options]):
            run_selected.main()
        return (self.root / 'gates').read_text().splitlines()

    def test_matching_identity_executes_the_exact_producer_across_image_rollouts(self):
        build_artifact.restore(['101'], ['test'])
        self.assertEqual(self.gates(), ['producer'])
        self.assertFalse((self.root / 'compiled').exists())
        self.assertEqual((self.root / 'zig-pkg/pinned-source').read_text(), 'downloaded source')
        self.assertEqual(self.receipt['runner'], ['ubuntu24', '20261012.334.1'])
        self.assertIn('Using verified producer artifact 101', (self.root / 'summary').read_text())

    def deny_listing(self, directory):
        self.addCleanup(directory.chmod, directory.stat().st_mode)
        directory.chmod(0o300)
        if os.access(directory, os.R_OK):
            self.skipTest('requires directory read restrictions')

    def test_an_incomplete_package_inventory_cannot_earn_a_receipt(self):
        directory = build_artifact.roots()['packages'] / 'dep'
        directory.mkdir()
        (directory / 'required.zig').write_text('const required = true;')
        self.deny_listing(directory)
        destination = self.root / 'candidate'
        with self.assertRaises(PermissionError) as denied:
            build_artifact.package(['test'], destination)
        self.assertEqual(Path(denied.exception.filename), directory)
        self.assertFalse((destination / 'compiled.json').exists())

    def test_verification_requires_the_package_root_even_without_package_executables(self):
        packages = build_artifact.roots()['packages']
        packages.rename(self.root / 'moved')
        with self.assertRaises(FileNotFoundError) as missing:
            build_artifact.verify([self.receipt])
        self.assertEqual(Path(missing.exception.filename), packages)

    def test_unpack_requires_a_complete_inventory_of_the_previous_part(self):
        self.split_downloads()
        build_artifact.clear()
        build_artifact.fetch('201', ['test'])
        binaries = build_artifact.roots()['binaries']
        self.deny_listing(binaries)
        with self.assertRaises(PermissionError) as denied:
            build_artifact.fetch('202', ['test'])
        self.assertEqual(Path(denied.exception.filename), binaries)
        self.assertFalse((binaries / 'test-tests').exists())

    def test_single_executable_and_full_restore_share_origin_and_content_checks(self):
        archived = build_artifact.roots()['binaries'] / 'test-tests'
        original = archived.read_bytes()
        member = 'binaries/test-tests'
        executable = self.root / 'only-executable'
        self.inputs.update(tree=build_artifact.git('rev-parse', 'HEAD^{tree}'),
                           system=build_artifact.platform.system(), machine=build_artifact.platform.machine())
        receipt = copy.deepcopy(self.receipt)
        receipt['inputs'].update(self.inputs)
        for mismatch in ('', 'origin', 'tree', 'archive', 'executable'):
            with self.subTest(mismatch=mismatch):
                self.receipt = copy.deepcopy(receipt)
                if mismatch == 'origin':
                    self.receipt['source_sha'] = 'wrong-source'
                elif mismatch == 'tree':
                    self.receipt['inputs']['tree'] = 'wrong-tree'
                elif mismatch == 'archive':
                    self.receipt['archive'] = 'wrong-archive'
                elif mismatch == 'executable':
                    self.receipt['executables'][member][0] = 'wrong-executable'
                self.refresh_download()
                self.metadata['name'] = 'compiled-macos-2'
                executable.unlink(missing_ok=True)
                build_artifact.clear()
                if mismatch:
                    with self.assertRaises(ValueError):
                        build_artifact.restore_compiled_executable('101', self.metadata['name'], 2, member, executable)
                    self.assertFalse(executable.exists())
                    with self.assertRaises(ValueError):
                        build_artifact.verify([build_artifact.fetch('101', ['test'])])
                else:
                    build_artifact.restore_compiled_executable('101', self.metadata['name'], 2, member, executable)
                    self.assertEqual(executable.read_bytes(), original)
                    self.assertFalse(archived.exists())
                    build_artifact.verify([build_artifact.fetch('101', ['test'])])
                    self.assertEqual(archived.read_bytes(), original)

    def test_producer_uses_candidate_release_or_compiles_on_mismatch(self):
        target = build_artifact.release_under_test.PLATFORMS.get((build_artifact.platform.system(), build_artifact.platform.machine()))
        if target is None:
            self.skipTest('release executable is available on Linux x86_64 and Darwin arm64')
        linux = target == 'linux-x86_64'
        if linux and not (shutil.which('cc') and shutil.which('objcopy')):
            self.skipTest('Linux release fixture needs the native compiler and objcopy')
        name = f'rui-0.80.0-{target}'
        built = self.root / 'release' / name / 'bin'
        built.mkdir(parents=True)
        release = built / 'rui'
        gh = self.root / 'gh'
        gh.write_text(f'''#!/bin/sh
if [ "$1" = api ]; then
    test "$2" = 'repos/owner/repo/actions/runs/123/artifacts?name=rui-{target}&per_page=1' || exit 1
    if [ "$TEST_RELEASE_AFTER_FALLBACK" = yes ]; then
        IFS= read -r event < fallback-started && test "$event" = started || exit 1
        touch release-available
        echo '{{"artifacts": [{{"expired": false}}]}}'
    else
        echo '{{"artifacts": []}}'
    fi
    exit 0
fi
if [ "$TEST_RELEASE_AFTER_FALLBACK" = yes ] && [ ! -f release-available ]; then exit 1; fi
test "$5" = owner/repo && test "$7" = rui-{target} || exit 1
while [ "$1" != --dir ]; do shift; done
cp "$RUNNER_TEMP/artifact.tar.gz" "$2/{name}.tar.gz"
if [ -f "$RUNNER_TEMP/artifact-debug.tar.gz" ]; then
    cp "$RUNNER_TEMP/artifact-debug.tar.gz" "$2/{name}-debug.tar.gz"
fi
''')
        gh.chmod(0o755)
        (build_artifact.roots()['packages'] / 'pinned-source').write_text('restored by setup\n')
        shutil.rmtree(build_artifact.roots()['binaries'])
        debug = built / 'rui.debug'
        cases = [('source', False), ('unrelated', False)]
        if linux:
            os.mkfifo(self.root / 'fallback-started')
            os.mkfifo(self.root / 'fallback-finish')
            cases.append(('source', True))
        for revision, delayed in cases:
            os.environ['TEST_RELEASE_AFTER_FALLBACK'] = 'yes' if delayed else ''
            with self.subTest(revision=revision, delayed=delayed):
                if linux:
                    subprocess.run(['cc', '-g', '-x', 'c', '-o', str(release), '-'], check=True, text=True,
                                   input=f'#include <stdio.h>\nint main(void) {{ puts("rui 0.80.0 ({revision})"); }}\n')
                    subprocess.run(['objcopy', '--only-keep-debug', str(release), str(debug)], check=True)
                    subprocess.run(['objcopy', '--strip-all', f'--add-gnu-debuglink={debug}', str(release)], check=True)
                    with tarfile.open(self.root / 'artifact-debug.tar.gz', 'w:gz') as archived:
                        archived.add(debug, arcname=f'{name}/bin/rui.debug')
                else:
                    release.write_text(f'#!/bin/sh\necho "rui 0.80.0 ({revision})"\n')
                    release.chmod(0o755)
                with tarfile.open(self.root / 'artifact.tar.gz', 'w:gz') as archived:
                    archived.add(release, arcname=f'{name}/bin/rui')
                binaries = build_artifact.build(['check-full'], release_executable=True)
                command = run_selected.command(['check-full', 'upgrade-integration'], str(binaries))
                path = binaries / build_artifact.RELEASE_EXECUTABLE
                if revision == 'source':
                    self.assertEqual(path.read_bytes(), release.read_bytes())
                    if linux:
                        self.assertEqual((binaries / 'rui.debug').read_bytes(), debug.read_bytes())
                    if delayed:
                        self.assertTrue((self.root / 'release-available').is_file())
                    else:
                        self.assertIn('-Drui-under-test=', (self.root / 'compiled').read_text())
                    self.assertIn(f'-Drui-under-test={path}', command)
                else:
                    self.assertEqual((binaries / 'rui-release-safe-check').read_text(), 'locally compiled')
                    self.assertNotIn('-Drui-under-test=', (self.root / 'compiled').read_text())
                    self.assertNotIn(f'-Drui-under-test={path}', command)

    def test_a_rerun_of_failed_jobs_executes_the_earlier_attempts_producer_without_fetching(self):
        self.receipt['run_attempt'] = 1
        self.refresh_download()
        build_artifact.restore(['101'], ['test'])
        self.assertEqual(self.gates(), ['producer'])
        self.assertFalse((self.root / 'compiled').exists())
        self.assertEqual((self.root / 'zig-pkg/pinned-source').read_text(), 'downloaded source')

    def linux_release(self):
        if sys.platform != 'linux' or not (shutil.which('cc') and shutil.which('objcopy')):
            self.skipTest('Linux release fixture needs the native compiler and objcopy')
        version = '0.80.0'
        name = f'rui-{version}-linux-x86_64'
        release = self.root / 'rui'
        debug = self.root / 'rui.debug'
        subprocess.run(['cc', '-g', '-x', 'c', '-o', str(release), '-'], check=True, text=True,
                       input='#include <stdio.h>\nint main(void) { puts("rui 0.80.0 (source)"); }\n')
        subprocess.run(['objcopy', '--only-keep-debug', str(release), str(debug)], check=True)
        subprocess.run(['objcopy', '--strip-all', f'--add-gnu-debuglink={debug}', str(release)], check=True)
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as zipped:
            for suffix, path in (('.tar.gz', release), ('-debug.tar.gz', debug)):
                payload = io.BytesIO()
                with tarfile.open(fileobj=payload, mode='w:gz') as archived:
                    archived.add(path, arcname=f'{name}/bin/{path.name}')
                zipped.writestr(name + suffix, payload.getvalue())
        download = output.getvalue()
        self.downloads['345'] = (download, dict(name='rui-linux-x86_64', expired=False, workflow_run=dict(id=123),
                                                digest='sha256:' + hashlib.sha256(download).hexdigest()))
        return version, release, debug

    def test_gate_outputs_only_the_verified_release(self):
        version, release, debug = self.linux_release()
        if build_artifact.platform.machine() != 'x86_64':
            self.skipTest('Linux release gate needs an x86_64 runner')
        output = self.root / 'output'
        download, metadata = self.downloads['345']
        for description, env, changes in (
                ('missing ID', {'ARTIFACT_ID': ''}, {}), ('wrong ID', {}, {'id': 346}),
                ('wrong run', {}, {'workflow_run': {'id': 124}}), ('expired', {}, {'expired': True}),
                ('wrong platform', {}, {'name': 'rui-linux-arm64'}), ('wrong digest', {}, {'digest': 'sha256:' + '0' * 64}),
                ('wrong version', {'VERSION': '0.81.0'}, {}), ('wrong checkout', {'SHA': 'other'}, {}),
                ('wrong executable revision', {'SHA': 'other'}, {}), ('success', {}, {})):
            with self.subTest(description), tempfile.TemporaryDirectory() as temporary:
                self.downloads['345'] = (download, dict(metadata, **changes))
                head = 'other' if description == 'wrong executable revision' else 'source'
                inputs = dict(ARTIFACT_ID='345', VERSION=version, SHA='source', RUNNER_TEMP=temporary,
                              GITHUB_OUTPUT=str(output))
                os.environ.update(inputs, **env)
                self.git.return_value = head
                if description != 'success':
                    with self.assertRaises((ValueError, SystemExit)):
                        native_release_gate.main()
                    self.assertFalse(output.exists())
                    continue
                native_release_gate.main()
                actor = Path(output.read_text().strip().removeprefix('rui='))
                self.assertEqual(actor.read_bytes(), release.read_bytes())
                self.assertEqual(actor.with_name('rui.debug').read_bytes(), debug.read_bytes())
    def test_exact_linux_release_is_used_even_if_the_fixture_bundle_needs_rebuilding(self):
        version, release, debug = self.linux_release()
        destination = self.root / 'extracted'
        destination.mkdir()
        actor = build_artifact.fetch_native_release('345', 'linux-x86_64', version, destination)
        build_artifact.restore(['101'], ['test'], release_actor=actor)
        binaries = build_artifact.roots()['binaries']
        self.assertEqual((binaries / build_artifact.RELEASE_EXECUTABLE).read_bytes(), release.read_bytes())
        self.assertEqual((binaries / 'rui.debug').read_bytes(), debug.read_bytes())
        self.assertIn('-Drui-under-test=', (self.root / 'compiled').read_text())
        self.assertEqual(self.gates(), ['consumer'])
        self.downloads['345'][1]['workflow_run']['id'] = 124
        with self.assertRaisesRegex(ValueError, 'Foreign or expired artifact'):
            build_artifact.fetch_native_release('345', 'linux-x86_64', version, destination)

    def test_exact_darwin_release_installs_without_a_linux_companion(self):
        name = 'rui-0.80.0-darwin-arm64'
        release = self.root / 'rui'
        release.write_text('#!/bin/sh\nprintf "rui 0.80.0 (source)\\n"\n')
        release.chmod(0o755)
        payload = io.BytesIO()
        with tarfile.open(fileobj=payload, mode='w:gz') as archived:
            archived.add(release, arcname=f'{name}/bin/rui')
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as zipped:
            zipped.writestr(name + '.tar.gz', payload.getvalue())
        download = output.getvalue()
        self.downloads['345'] = (download, dict(name='rui-darwin-arm64', expired=False, workflow_run=dict(id=123),
                                                digest='sha256:' + hashlib.sha256(download).hexdigest()))
        destination = self.root / 'extracted'
        destination.mkdir()
        with self.assertRaisesRegex(ValueError, 'Invalid native release artifact ID'):
            build_artifact.fetch_native_release('', 'darwin-arm64', '0.80.0', destination)
        self.assertEqual(list(destination.iterdir()), [])
        actor = build_artifact.fetch_native_release('345', 'darwin-arm64', None, destination)
        binaries = build_artifact.roots()['binaries']
        build_artifact.install_release_actor(actor, binaries, linux=False)
        self.assertEqual((binaries / build_artifact.RELEASE_EXECUTABLE).read_bytes(), release.read_bytes())
        self.assertFalse((binaries / 'rui.debug').exists())

    def test_stalled_download_retries_once_from_empty_then_verifies_producer(self):
        for failure in ('curl stall', 'subprocess timeout'):
            with self.subTest(failure=failure):
                attempts = []

                def download(command, **kwargs):
                    if command[0] != 'curl':
                        return self.download_or_run(command, **kwargs)
                    attempts.append(command)
                    self.assertEqual(kwargs['stdout'].tell(), 0)
                    self.assertEqual(Path(kwargs['stdout'].name).stat().st_size, 0)
                    if len(attempts) == 1:
                        kwargs['stdout'].write(b'partial ZIP bytes to discard' * 1000)
                        if failure == 'curl stall':
                            raise subprocess.CalledProcessError(28, command)
                        raise subprocess.TimeoutExpired(command, kwargs['timeout'])
                    return self.download_or_run(command, **kwargs)

                with patch.object(build_artifact.subprocess, 'run', side_effect=download), \
                        contextlib.redirect_stdout(io.StringIO()) as output:
                    build_artifact.restore(['101'], ['test'])
                self.assertEqual(len(attempts), 2)
                self.assertEqual(attempts[0], attempts[1])
                self.assertEqual(output.getvalue().count('::warning::'), 1)
                self.assertIn('retrying once', output.getvalue())
                self.assertFalse((self.root / 'compiled').exists())
                self.assertEqual(self.gates(), ['producer'])

    def test_exhausted_download_retry_rebuilds_locally_before_gates(self):
        attempts = []

        def download(command, **kwargs):
            if command[0] != 'curl':
                return self.download_or_run(command, **kwargs)
            attempts.append(command)
            kwargs['stdout'].write(b'never executable')
            raise subprocess.CalledProcessError(28, command)

        with patch.object(build_artifact.subprocess, 'run', side_effect=download), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            build_artifact.restore(['101'], ['test'])
        self.assertEqual(len(attempts), 2)
        self.assertEqual(output.getvalue().count('::warning::'), 1)
        self.assertIn('was rejected', output.getvalue())
        self.assertTrue((self.root / 'compiled').exists())
        self.assertEqual(self.gates(), ['consumer'])

    def test_digest_rejection_is_not_retried(self):
        self.metadata['digest'] = 'sha256:' + '0' * 64
        with patch.object(build_artifact.subprocess, 'run', side_effect=self.download_or_run) as run, \
                contextlib.redirect_stdout(io.StringIO()) as output:
            build_artifact.restore(['101'], ['test'])
        self.assertEqual(sum(call.args[0][0] == 'curl' for call in run.call_args_list), 1)
        self.assertNotIn('::warning::', output.getvalue())
        self.assertIn('GitHub artifact digest mismatch', output.getvalue())
        self.assertEqual(self.gates(), ['consumer'])

    def test_download_has_stall_connection_and_total_timeouts_without_exposing_token(self):
        with patch.object(build_artifact.subprocess, 'run', side_effect=self.download_or_run) as run:
            build_artifact.restore(['101'], ['test'])
        self.assertEqual(run.call_count, 1)
        command = run.call_args.args[0]
        for option, value in (('--connect-timeout', '10'), ('--speed-time', '15'),
                              ('--speed-limit', '1024'), ('--max-time', '90'),
                              ('--proto', '=https'), ('--proto-redir', '=https'), ('--header', '@-')):
            self.assertEqual(command[command.index(option) + 1], value)
        self.assertIn('--location', command)
        self.assertNotIn('--location-trusted', command)
        self.assertEqual(command[-1], 'https://api.github.com/repos/owner/repo/actions/artifacts/101/zip')
        self.assertEqual(run.call_args.kwargs['timeout'], 100)
        self.assertEqual(run.call_args.kwargs['input'], 'Authorization: Bearer download-token\n')
        self.assertNotIn('download-token', ' '.join(command))
        self.assertFalse((self.root / 'compiled').exists())

    def test_identity_or_origin_mismatch_rebuilds_this_checkout_before_gates(self):
        original = copy.deepcopy(self.receipt)
        mismatches = [('inputs', field, value) for field, value in [
            ('tree', 'foreign-tree'), ('targets', ['test-full']), ('system', 'Darwin'),
            ('pr_ci', True), ('machine', 'arm64'), ('compiler', 'd' * 64), ('format', 2)]]
        mismatches += [(None, 'source_sha', 'foreign'), (None, 'run_id', 456), (None, 'run_attempt', 3), (None, 'run_attempt', 0)]
        for scope, field, value in mismatches:
            with self.subTest(field=field):
                self.receipt = copy.deepcopy(original)
                (self.receipt['inputs'] if scope else self.receipt)[field] = value
                self.refresh_download()
                (self.root / 'compiled').unlink(missing_ok=True)
                build_artifact.restore(['101'], ['test'])
                self.assertIn('-Dci-targets=test', (self.root / 'compiled').read_text())
                self.assertEqual(self.gates(), ['consumer'])
                self.assertIn('differs from this worker: Compiled', (self.root / 'summary').read_text())

    def test_corrupt_or_unsafe_downloads_are_never_executed(self):
        original = copy.deepcopy(self.receipt)
        unsafe = io.BytesIO()
        with tarfile.open(fileobj=unsafe, mode='w:gz') as output:
            member = tarfile.TarInfo('binaries/../../escaped')
            output.addfile(member)
        corruptions = [
            ('archive digest', dict(original, archive='0' * 64), None),
            ('executable hash', dict(original, executables={'binaries/test-tests': ['wrong', 0o751]}), None),
            ('missing field', {k: v for k, v in original.items() if k != 'executables'}, None),
            ('unsafe path', dict(original, archive=hashlib.sha256(unsafe.getvalue()).hexdigest()), unsafe.getvalue()),
        ]
        for name, receipt, archive in corruptions:
            with self.subTest(name=name):
                self.receipt, self.archive = receipt, archive or self.archive
                self.refresh_download()
                build_artifact.restore(['101'], ['test'])
                self.assertEqual(self.gates(), ['consumer'])
                self.assertIn('was rejected', (self.root / 'summary').read_text())
        self.assertFalse((self.root.parent / 'escaped').exists())
        for name, metadata in [('GitHub digest', dict(self.metadata, digest='sha256:' + '0' * 64)),
                               ('foreign run', dict(self.metadata, workflow_run=dict(id=999))),
                               ('expired', dict(self.metadata, expired=True))]:
            with self.subTest(name=name):
                self.downloads['101'] = (self.download, metadata)
                build_artifact.restore(['101'], ['test'])
                self.assertEqual(self.gates(), ['consumer'])

    def split_downloads(self):
        downloads = {}
        unit_root = self.root / 'unit-bin'
        unit_root.mkdir()
        native = unit_root / 'unit-native-tests'
        native.write_bytes((build_artifact.roots()['binaries'] / 'test-tests').read_bytes())
        native.chmod(0o751)
        for name in ('unit-store-store_tests',):
            binary = unit_root / name
            binary.write_text('#!/bin/sh\necho store >> "$GATE_LOG"\nexit 0\n')
            binary.chmod(0o751)
        (unit_root / 'ci-cpu.json').write_text('{}')
        (build_artifact.roots()['binaries'] / 'test-logic_tests').write_text('#!/bin/sh\n')
        (build_artifact.roots()['binaries'] / 'test-logic_tests').chmod(0o755)
        for artifact, part, binaries in (('201', 'unit', unit_root), ('202', 'rest', None)):
            build_artifact.package(self.inputs['targets'], self.root / part, binaries, part)
            self.receipt = json.loads((self.root / part / 'compiled.json').read_text())
            self.archive = (self.root / part / 'compiled.tar.gz').read_bytes()
            self.refresh_download()
            downloads[artifact] = (self.download, self.metadata)
        self.downloads = downloads

    def test_split_producers_merge_into_one_verified_selection(self):
        self.split_downloads()
        build_artifact.restore(['202', '201'], ['test'])
        self.assertEqual(self.gates(), ['producer'])
        self.assertFalse((self.root / 'compiled').exists())
        for name in ('unit-native-tests', 'unit-store-store_tests'):
            restored = build_artifact.roots()['binaries'] / name
            original = self.root / 'unit-bin' / name
            self.assertEqual(restored.read_bytes(), original.read_bytes())
            self.assertEqual(restored.stat().st_mode & 0o777, 0o751)
        self.assertEqual((self.root / 'zig-pkg/pinned-source').read_text(), 'downloaded source')
        self.assertTrue((build_artifact.roots()['binaries'] / 'test-logic_tests').exists())

    def test_unit_consumer_uses_only_the_unit_artifact_and_retains_pinned_sources(self):
        self.split_downloads()
        build_artifact.restore(['201'], ['test'], unit_only=True)
        self.assertEqual({path.name for path in build_artifact.roots()['binaries'].iterdir()},
                         {'ci-cpu.json', 'unit-native-tests', 'unit-store-store_tests'})
        self.assertEqual((self.root / 'zig-pkg/pinned-source').read_text(), 'downloaded source')
        self.assertFalse((self.root / 'compiled').exists())

    def test_split_target_runs_its_restored_root(self):
        for target, root in (('test-native', 'unit-native-tests'), ('test-store', 'unit-store-store_tests')):
            with self.subTest(target=target):
                self.inputs['targets'] = [target, 'test-logic']
                self.split_downloads()
                build_artifact.restore(['202', '201'], self.inputs['targets'])
                self.assertTrue((build_artifact.roots()['binaries'] / root).is_file())
                self.assertEqual(self.gates(targets=json.dumps([target])),
                                 ['producer' if target == 'test-native' else 'store'])
                shutil.rmtree(self.root / 'unit-bin')
                for name in ('ci-cpu.json', 'unit-native-tests', 'unit-store-store_tests'):
                    (build_artifact.roots()['binaries'] / name).unlink()

    def test_split_rejects_tampered_or_missing_additional_unit_roots(self):
        self.split_downloads()
        original_downloads = dict(self.downloads)
        with zipfile.ZipFile(io.BytesIO(original_downloads['201'][0])) as unit:
            original_receipt = json.loads(unit.read('compiled.json'))
            original_archive = unit.read('compiled.tar.gz')
        self.assertEqual(set(original_receipt['executables']), {
            'binaries/unit-native-tests', 'binaries/unit-store-store_tests'})
        for name in ('unit-store-store_tests',):
            for damage in ('tampered', 'missing'):
                with self.subTest(root=name, damage=damage):
                    archive = io.BytesIO()
                    with tarfile.open(fileobj=io.BytesIO(original_archive), mode='r:gz') as source, \
                            tarfile.open(fileobj=archive, mode='w:gz') as output:
                        for member in source:
                            data = source.extractfile(member).read() if member.isfile() else None
                            if member.name == 'binaries/' + name:
                                if damage == 'missing':
                                    continue
                                data += b'# tampered\n'
                                member.size = len(data)
                            output.addfile(member, io.BytesIO(data) if data is not None else None)
                    self.archive = archive.getvalue()
                    self.receipt = copy.deepcopy(original_receipt)
                    self.receipt['archive'] = hashlib.sha256(self.archive).hexdigest()
                    self.refresh_download()
                    self.downloads = dict(original_downloads, **{'201': (self.download, self.metadata)})
                    (self.root / 'compiled').unlink(missing_ok=True)
                    (self.root / 'summary').unlink(missing_ok=True)
                    build_artifact.restore(['202', '201'], ['test'])
                    self.assertIn('-Dci-part=all', (self.root / 'compiled').read_text())
                    self.assertEqual(self.gates(), ['consumer'])
                    summary = (self.root / 'summary').read_text()
                    self.assertIn('was rejected', summary)
                    self.assertNotIn('Using verified producer artifact', summary)
                    for extra in ('unit-native-tests', 'unit-store-store_tests'):
                        self.assertFalse((build_artifact.roots()['binaries'] / extra).exists())

    def test_a_late_archive_error_keeps_an_already_verified_split_part(self):
        build_artifact.clear()
        binaries = build_artifact.roots()['binaries']
        before = binaries / 'existing'
        before.write_bytes(b'existing verified part')
        archive = self.root / 'aliased-path.tar.gz'
        with tarfile.open(archive, 'w:gz') as output:
            for name in ('binaries/new', 'binaries//new'):
                member = tarfile.TarInfo(name)
                member.size = 3
                output.addfile(member, io.BytesIO(b'new'))
        targets = ['test']
        receipt = dict(inputs=build_artifact.identity(targets, 'unit'), archive=build_artifact.digest(archive),
                       run_id=int(os.environ['GITHUB_RUN_ID']), run_attempt=int(os.environ['GITHUB_RUN_ATTEMPT']),
                       source_sha=build_artifact.git('rev-parse', 'HEAD'))
        with self.assertRaisesRegex(ValueError, 'Unsafe compiled path'):
            build_artifact.unpack(archive, receipt, targets)
        self.assertEqual(list(binaries.iterdir()), [before])
        self.assertEqual(before.read_bytes(), b'existing verified part')

    def test_split_restore_uses_the_same_cli_and_executes_the_producer(self):
        self.inputs.update(system='Linux', machine='x86_64', targets=['check', 'admission-debug-integration'])
        self.split_downloads()
        with patch.object(sys, 'argv', ['build_artifact.py', 'restore', json.dumps(self.inputs['targets']),
                                       '--artifact-id', '202', '--artifact-id', '201']):
            build_artifact.main()
        self.assertEqual(self.gates(), ['producer'])
        self.assertFalse((self.root / 'compiled').exists())
        self.assertTrue((build_artifact.roots()['binaries'] / 'test-logic_tests').exists())
        self.assertEqual((self.root / 'zig-pkg/pinned-source').read_text(), 'downloaded source')
        self.assertIn('Using verified producer artifact 202, 201', (self.root / 'summary').read_text())

    def test_rejected_unit_artifact_discards_both_parts_before_rebuilding(self):
        self.inputs.update(system='Linux', machine='x86_64', targets=['check'])
        self.split_downloads()
        rest = self.downloads['202']
        with zipfile.ZipFile(io.BytesIO(self.downloads['201'][0])) as unit:
            self.receipt = json.loads(unit.read('compiled.json'))
            self.archive = unit.read('compiled.tar.gz')
        for foreign in ('system', 'machine', 'targets'):
            with self.subTest(foreign=foreign):
                self.receipt['inputs'][foreign] = 'foreign'
                self.refresh_download()
                self.downloads = {'202': rest, '201': (self.download, self.metadata)}
                build_artifact.restore(['202', '201'], ['check'])
                self.assertIn('-Dci-targets=check -Dci-part=all', (self.root / 'compiled').read_text())
                self.assertEqual(self.gates(), ['consumer'])
                self.assertFalse((build_artifact.roots()['binaries'] / 'test-logic_tests').exists())
                self.receipt['inputs'][foreign] = self.inputs[foreign]

    def test_unsplit_restore_cli_ignores_the_skipped_unit_artifact_id(self):
        with patch.object(sys, 'argv', ['build_artifact.py', 'restore', '["test"]',
                                       '--artifact-id', '101', '--artifact-id', '']):
            build_artifact.main()
        self.assertEqual(self.gates(), ['producer'])
        self.assertFalse((self.root / 'compiled').exists())

    def test_a_missing_repeated_or_overlapping_part_rebuilds_locally(self):
        self.split_downloads()
        downloads = self.downloads

        def read(artifact):
            zipped = zipfile.ZipFile(io.BytesIO(downloads[artifact][0]))
            return json.loads(zipped.read('compiled.json')), zipped.read('compiled.tar.gz')

        def publish(artifact, receipt, archive):
            self.receipt, self.archive = receipt, archive
            self.refresh_download()
            downloads[artifact] = (self.download, self.metadata)

        rest, rest_archive = read('202')
        unit, unit_archive = read('201')
        publish('203', dict(rest, inputs=dict(rest['inputs'], part='all')), rest_archive)
        publish('204', dict(unit,
                            executables=dict(unit['executables'], **rest['executables'])), unit_archive)
        self.downloads = downloads
        for ids in (['202'], ['201'], ['201', '201'], ['203', '201'], ['202', '204']):
            with self.subTest(ids=ids):
                (self.root / 'compiled').unlink(missing_ok=True)
                build_artifact.restore(ids, ['test'])
                self.assertIn('-Dci-part=all', (self.root / 'compiled').read_text())
                self.assertEqual(self.gates(), ['consumer'])

    def test_failed_local_compilation_stops_with_its_exit_and_executes_nothing(self):
        self.receipt['inputs']['compiler'] = 'd' * 64
        self.refresh_download()
        for operation, options in (('restore', ['--artifact-id', '101']), ('compile', [])):
            for exit in ('37', '0'):
                with self.subTest(operation=operation, exit=exit):
                    (self.root / 'gates').unlink(missing_ok=True)
                    (self.root / 'compiled-packages').unlink(missing_ok=True)
                    if operation == 'compile':
                        (self.root / 'zig-pkg/pinned-source').write_text('restored by setup\n')
                    with patch.dict(os.environ, BUILD_EXIT=exit), \
                            patch.object(sys, 'argv', ['build_artifact.py', operation, '["test"]', *options]), \
                            contextlib.redirect_stdout(io.StringIO()) as output:
                        try:
                            build_artifact.main()
                            code = 0
                        except SystemExit as failure:
                            code = failure.code
                    self.assertEqual(code, int(exit))
                    self.assertFalse((self.root / 'gates').exists())
                    packages = 'fetched\n' if operation == 'restore' else 'restored by setup\n'
                    self.assertEqual((self.root / 'compiled-packages').read_text(), packages)
                    self.assertEqual((self.root / 'zig-pkg/pinned-source').read_text(), packages)
                    if exit != '0':
                        self.assertFalse(build_artifact.roots()['binaries'].exists())
                        continue
                    if operation == 'compile':
                        self.assertIn("Compiled locally for this job's own gates; compiled only, acceptance not yet "
                                      "established", output.getvalue())
                    self.assertEqual(self.gates(), ['consumer'])

    def test_one_retry_only_when_requested(self):
        build_artifact.restore(['101'], ['test'])
        (self.root / 'flaky').touch()
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(self.gates('--retry', targets='["test-logic"]'), ['producer'])
        self.assertIn('::warning::test-logic failed (exit 9); one automatic retry', output.getvalue())
        summary = (self.root / 'summary').read_text()
        self.assertIn('test-logic failed (exit 9); one automatic retry', summary)
        self.assertIn('test-logic passed on its automatic retry after failing', summary)
        with patch.dict(os.environ, GATE_EXIT='23'), self.assertRaises(SystemExit) as failure, \
                contextlib.redirect_stdout(io.StringIO()):
            self.gates('--retry', targets='["test-logic"]')
        self.assertEqual(failure.exception.code, 23)
        self.assertEqual((self.root / 'gates').read_text().splitlines(), ['producer'] * 2)
        (self.root / 'flaky').touch()
        with self.assertRaises(SystemExit) as failure:
            self.gates(targets='["test-logic"]')
        self.assertEqual(failure.exception.code, 9)
        self.assertFalse((self.root / 'gates').exists())


    def test_a_package_link_to_its_own_file_ships_as_that_file_and_other_links_are_refused(self):
        packages = build_artifact.roots()['packages']
        package = packages / 'linked-package'
        (package / 'bindings').mkdir(parents=True)
        (package / 'LICENSE').write_text('license text')
        (package / 'bindings/LICENSE').symlink_to('../LICENSE')
        build_artifact.package(['test'], self.root / 'linked')
        with tarfile.open(self.root / 'linked/compiled.tar.gz') as archive:
            member = archive.getmember('packages/linked-package/bindings/LICENSE')
            self.assertTrue(member.isfile())
            self.assertEqual(archive.extractfile(member).read(), b'license text')
        (self.root / 'outside').write_text('not the package')
        for target in ('../../outside', '../../pinned-source'):
            (package / 'bindings/LICENSE').unlink()
            (package / 'bindings/LICENSE').symlink_to(target)
            with self.assertRaisesRegex(ValueError, 'Unexpected build symlink'):
                build_artifact.package(['test'], self.root / 'refused')
        (package / 'bindings/LICENSE').unlink()
        binary = build_artifact.roots()['binaries'] / 'linked-tests'
        binary.symlink_to('test-tests')
        with self.assertRaisesRegex(ValueError, 'Unexpected build file'):
            build_artifact.package(['test'], self.root / 'refused')

class PrModeTest(unittest.TestCase):
    def test_only_the_pr_upgrade_fixture_strips_its_debug_payload(self):
        build = build_files.source()
        fixture = build.split("    const upgrade_release =", 1)[1].split("    const upgrade_integration =", 1)[0]
        self.assertIn("if (pr_ci) upgrade_release.root_module.strip = true;", fixture)
        integration = build.split("pub fn addIntegrationRui(", 1)[1].split("\n}", 1)[0]
        ordinary = build.split("fn addRuiWithIdentity(", 1)[1].split("\n}", 1)[0]
        for constructor in (integration, ordinary):
            self.assertNotIn(".strip", constructor)

    def test_backend_and_job_limit_cover_each_event_and_platform(self):
        for event, focused, system, machine, fast in (
                (event, focused, system, machine,
                 (event == "pull_request" or (event == "workflow_dispatch" and focused == "true"))
                 and system == "Linux" and machine == "x86_64")
                for event in ("pull_request", "workflow_dispatch", "workflow_call", "push")
                for focused in ("true", "false")
                for system, machine in (("Linux", "x86_64"), ("Linux", "aarch64"), ("Darwin", "arm64"))):
            with self.subTest(event=event, focused=focused, system=system, machine=machine), \
                    patch.dict(os.environ, GITHUB_EVENT_NAME=event, RUI_FOCUSED_DIAGNOSTIC=focused), \
                    patch.object(build_artifact.platform, "system", return_value=system), \
                    patch.object(build_artifact.platform, "machine", return_value=machine), \
                    patch.object(build_artifact, "git", return_value="tree"), \
                    patch.object(build_artifact, "digest", return_value="compiler"), \
                    tempfile.TemporaryDirectory() as scratch, \
                    patch.dict(os.environ, RUNNER_TEMP=scratch), \
                    patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run:
                self.assertEqual(build_artifact.identity(["check"], "all")["pr_ci"], fast)
                build_artifact.build(["check"])
                command = run.call_args.args[0]
                self.assertEqual("-Dpr-ci=true" in command, fast)
                self.assertEqual("-j8" in command, system == "Linux" and machine == "x86_64")
                self.assertEqual(command.count("-j8"), int(system == "Linux" and machine == "x86_64"))
                self.assertNotIn("-j4", command)
                serialized = build_artifact.compile_command(["check"], jobs=1)
                self.assertIn("-j1", serialized)
                self.assertNotIn("-j4", serialized)
                self.assertNotIn("-j8", serialized)
                self.assertIn("-Dci-targets=check", command)
                self.assertIn("-Dci-part=all", command)
                self.assertEqual("-Dpr-ci=true" in run_selected.command(["check"]), fast)


if __name__ == '__main__':
    unittest.main()
