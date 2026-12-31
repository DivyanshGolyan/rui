import filecmp
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / '.claude/skills/verify-rui/scripts/verify-rui'


def git(repo, *args, env=None):
    return subprocess.check_output(['git', '-C', str(repo), *args], text=True, env=env).strip()


def setup(tmp_path):
    repo = tmp_path / 'repo'
    repo.mkdir()
    git(repo, 'init', '-q')
    git(repo, 'config', 'user.email', 'test@example.com')
    git(repo, 'config', 'user.name', 'Test')
    (repo / 'tracked').write_text('initial')
    (repo / '.gitignore').write_text('ignored\nzig-out/\n')
    git(repo, 'add', '.')
    git(repo, 'commit', '-qm', 'initial')
    bindir = tmp_path / 'tools'
    bindir.mkdir()
    zig = bindir / 'zig'
    zig.write_text('''#!/usr/bin/env python3
import os, pathlib, subprocess, sys
if sys.argv[1:] == ['version']:
    print('fake')
    raise SystemExit
with open(os.environ['ZIG_CALLS'], 'a') as f:
    print(*sys.argv[1:], 'host=' + os.environ.get('VERIFY_RUI_SCREEN_HOST', ''), file=f)
if os.environ.get('TAG_DURING_BUILD') and sys.argv[1:2] == ['build']:
    subprocess.run(['git', 'tag', 'v1.2.3'], check=True)
if os.environ.get('MUTATE_DURING_BUILD') and sys.argv[1:2] == ['build']:
    pathlib.Path('tracked').write_text('changed during build')
if os.environ.get('MUTATE_DURING_ACTOR') and 'upgrade-fixture' in sys.argv:
    pathlib.Path('tracked').write_text('changed during actor build')
if '--prefix' in sys.argv:
    lib = pathlib.Path(sys.argv[sys.argv.index('--prefix') + 1]) / 'lib'
    lib.mkdir(parents=True, exist_ok=True)
    (lib / 'screen.so').write_text('screen')
    (lib.parent / 'bin').mkdir(exist_ok=True)
    (lib.parent / 'bin/rui-verify-render').write_text('renderer')
out = pathlib.Path('zig-out/bin')
out.mkdir(parents=True, exist_ok=True)
(out / 'rui').write_text('binary')
(out / 'rui-upgrade-release-fixture').write_text('actor')
''')
    zig.chmod(0o755)
    env = dict(os.environ, VERIFY_RUI_CACHE=str(tmp_path / 'cache'),
               PATH=str(bindir) + os.pathsep + os.environ['PATH'], ZIG_CALLS=str(tmp_path / 'calls'))
    env.pop('RUI_BUILD_JOBS', None)
    return repo, tmp_path, env


def build(repo, env, *args):
    return subprocess.run([sys.executable, str(SCRIPT), 'build', '--here', '--no-screen', *args],
                          cwd=repo, env=env, text=True, capture_output=True, check=True)


def check_here_content_cache_and_index(tmp_path):
    repo, tmp, env = setup(tmp_path)
    (repo / 'tracked').write_text('modified')
    (repo / 'new').write_text('untracked')
    (repo / 'ignored').write_text('ignored')
    before = (repo / '.git/index').read_bytes()
    first = json.loads(build(repo, env, '--upgrade').stdout)
    assert first['sha'].startswith('tree-')
    assert first['head'] == git(repo, 'rev-parse', 'HEAD')
    assert first['dirty'] is True
    assert (repo / '.git/index').read_bytes() == before
    assert Path(first['upgrade_actor']['binary']).is_file()
    calls = (tmp / 'calls').read_text()
    assert f'-j{os.cpu_count() or 1}' in calls
    assert json.loads(build(repo, env, '--upgrade').stdout)['sha'] == first['sha']
    assert (tmp / 'calls').read_text() == calls
    (repo / 'ignored').write_text('still ignored')
    assert json.loads(build(repo, env).stdout)['sha'] == first['sha']
    (repo / 'new').write_text('changed')
    assert json.loads(build(repo, env).stdout)['sha'] != first['sha']


def load_module(cache):
    loader = importlib.machinery.SourceFileLoader('verify_rui_build_test', str(SCRIPT))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    module.CACHE = cache
    return module


class BuildHereTests(unittest.TestCase):
    def test_content_cache_and_index(self):
        with tempfile.TemporaryDirectory() as tmp:
            check_here_content_cache_and_index(Path(tmp))

    def test_force_added_ignored_file_is_in_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            (repo / 'ignored').write_text('force staged')
            git(repo, 'add', '-f', 'ignored')
            before = (repo / '.git/index').read_bytes()
            record = json.loads(build(repo, env).stdout)
            self.assertEqual(git(repo, 'show', record['tree'] + ':ignored'), 'force staged')
            self.assertEqual((repo / '.git/index').read_bytes(), before)

    def test_cache_distinguishes_head_for_same_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            first = json.loads(build(repo, env).stdout)
            calls = (tmp / 'calls').read_text()
            git(repo, 'commit', '--allow-empty', '-qm', 'same tree')
            second = json.loads(build(repo, env).stdout)
            self.assertNotEqual(first['sha'], second['sha'])
            self.assertNotEqual(first['head'], second['head'])
            self.assertEqual(second['head'], git(repo, 'rev-parse', 'HEAD'))
            self.assertFalse(second['dirty'])
            (repo / 'tracked').write_text('different committed tree')
            git(repo, 'add', 'tracked')
            git(repo, 'commit', '-qm', 'different tree')
            (repo / 'tracked').write_text('initial')
            third = json.loads(build(repo, env).stdout)
            self.assertNotEqual(first['sha'], third['sha'])
            self.assertEqual(third['head'], git(repo, 'rev-parse', 'HEAD'))
            self.assertTrue(third['dirty'])
            self.assertGreater(len((tmp / 'calls').read_text()), len(calls))

    def test_dirty_tree_then_committed_rebuilds(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            (repo / 'tracked').write_text('new content')
            dirty = json.loads(build(repo, env).stdout)
            calls = (tmp / 'calls').read_text()
            git(repo, 'add', 'tracked')
            git(repo, 'commit', '-qm', 'commit same content')
            clean = json.loads(build(repo, env).stdout)
            self.assertEqual(dirty['tree'], clean['tree'])
            self.assertNotEqual(dirty['sha'], clean['sha'])
            self.assertTrue(dirty['dirty'])
            self.assertFalse(clean['dirty'])
            self.assertGreater(len((tmp / 'calls').read_text()), len(calls))

    def test_explicit_output_is_rejected_before_build(self):
        for pinned in (False, True):
            with self.subTest(pinned=pinned), tempfile.TemporaryDirectory() as tmp:
                repo, tmp, env = setup(Path(tmp))
                out = tmp / 'artifacts'
                identity = [git(repo, 'rev-parse', 'HEAD'), '--source', str(repo)] if pinned else ['--here']
                result = subprocess.run([sys.executable, str(SCRIPT), 'build', *identity, '--no-screen',
                                         '--out', str(out)], cwd=repo, env=env, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('--out', result.stderr)
                self.assertFalse((tmp / 'calls').exists())
                self.assertFalse(out.exists())
                self.assertFalse(list((tmp / 'cache/builds').glob('*/manifest.json')))

    def test_cached_builds_remain_reusable_after_later_builds(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            env['RUI_BUILD_JOBS'] = '3'
            first = json.loads(build(repo, env).stdout)
            self.assertTrue(Path(first['upgrade_actor']['binary']).is_file())
            self.assertTrue((tmp / 'cache/builds' / first['sha'] / 'manifest.json').is_file())
            self.assertIn('-j3', (tmp / 'calls').read_text())
            (repo / 'tracked').write_text('later build')
            second = json.loads(build(repo, env).stdout)
            self.assertNotEqual(first['sha'], second['sha'])
            calls = (tmp / 'calls').read_text()
            (repo / 'tracked').write_text('initial')
            self.assertEqual(json.loads(build(repo, env).stdout)['sha'], first['sha'])
            self.assertEqual((tmp / 'calls').read_text(), calls)
            module = load_module(tmp / 'cache')
            self.assertEqual(module.load_build(first['sha'])['sha'], first['sha'])
            self.assertEqual(module.load_build(second['sha'])['sha'], second['sha'])

    def test_cache_inside_checkout_is_rejected_before_build(self):
        for via_symlink, pinned in ((False, False), (True, False), (False, True)):
            with self.subTest(via_symlink=via_symlink, pinned=pinned), tempfile.TemporaryDirectory() as tmp:
                repo, tmp, env = setup(Path(tmp))
                inside = repo / 'cache'
                if via_symlink:
                    link = tmp / 'cache-link'
                    link.symlink_to(inside, target_is_directory=True)
                    env['VERIFY_RUI_CACHE'] = str(link)
                else:
                    env['VERIFY_RUI_CACHE'] = str(inside)
                identity = [git(repo, 'rev-parse', 'HEAD'), '--source', str(repo)] if pinned else ['--here']
                result = subprocess.run([sys.executable, str(SCRIPT), 'build', *identity, '--no-screen'],
                                        cwd=repo, env=env, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((tmp / 'calls').exists())
                self.assertFalse(list(inside.glob('builds/*/manifest.json')))

    def test_relative_cache_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            env['VERIFY_RUI_CACHE'] = 'relative-cache'
            result = subprocess.run([sys.executable, str(SCRIPT), 'build', '--here', '--no-screen'],
                                    cwd=repo, env=env, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('absolute path', result.stderr)
            self.assertFalse((tmp / 'calls').exists())

    def test_external_absolute_cache_is_reused(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            self.assertTrue(Path(env['VERIFY_RUI_CACHE']).is_absolute())
            first = json.loads(build(repo, env).stdout)
            calls = (tmp / 'calls').read_text()
            second = json.loads(build(repo, env).stdout)
            self.assertEqual(first['sha'], second['sha'])
            self.assertEqual((tmp / 'calls').read_text(), calls)
            self.assertTrue((Path(env['VERIFY_RUI_CACHE']) / 'builds' / first['sha'] / 'manifest.json').is_file())

    def test_load_build_accepts_only_identifiers(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            module = load_module(tmp / 'cache')
            sha = git(repo, 'rev-parse', 'HEAD')
            pinned = subprocess.run([sys.executable, str(SCRIPT), 'build', sha, '--source', str(repo),
                                     '--no-screen'], cwd=repo, env=env, text=True, capture_output=True, check=True)
            tree = json.loads(build(repo, env).stdout)['sha']
            self.assertRegex(tree, r'^tree-[0-9a-f]{64}$')
            for identifier in (sha, tree):
                with self.subTest(identifier=identifier):
                    self.assertEqual(module.load_build(identifier)['sha'], identifier)
                    self.assertTrue((tmp / 'cache/builds' / identifier / 'manifest.json').is_file())
            self.assertEqual(json.loads(pinned.stdout)['sha'], sha)

            outside = tmp / 'outside'
            outside.mkdir()
            (outside / 'manifest.json').write_text(json.dumps({'sha': 'outside'}))
            cache_builds = tmp / 'cache/builds'
            invalid = [str(outside), str(cache_builds / sha), f'./{sha}', f'{sha}/',
                       f'../{sha}', '../../outside', str(outside / '..' / 'outside'),
                       '', '.', '..', 'a' * 39, 'a' * 41, 'g' * 40,
                       'tree-' + 'a' * 63, 'tree-' + 'a' * 65, 'tree-' + 'g' * 64,
                       sha.upper(), 'tree-' + 'A' * 64]
            for identifier in invalid:
                with self.subTest(identifier=identifier):
                    with self.assertRaises(SystemExit):
                        module.load_build(identifier)

    def test_release_tag_changes_cache_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            first = json.loads(build(repo, env).stdout)
            calls = (tmp / 'calls').read_text()
            self.assertIsNone(first['release_tag'])
            git(repo, 'tag', 'v1.2.3')
            tagged = json.loads(build(repo, env).stdout)
            self.assertEqual(tagged['release_tag'], 'v1.2.3')
            self.assertNotEqual(first['sha'], tagged['sha'])
            self.assertGreater(len((tmp / 'calls').read_text()), len(calls))
            calls = (tmp / 'calls').read_text()
            self.assertEqual(json.loads(build(repo, env).stdout)['sha'], tagged['sha'])
            self.assertEqual((tmp / 'calls').read_text(), calls)
            git(repo, 'tag', '-d', 'v1.2.3')
            self.assertEqual(json.loads(build(repo, env).stdout)['sha'], first['sha'])

    def test_pinned_build_rebuilds_when_tag_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            head = git(repo, 'rev-parse', 'HEAD')
            command = [sys.executable, str(SCRIPT), 'build', head, '--source', str(repo), '--no-screen']
            def run():
                return json.loads(subprocess.run(command, cwd=repo, env=env, text=True,
                                                 capture_output=True, check=True).stdout)
            self.assertIsNone(run()['release_tag'])
            calls = (tmp / 'calls').read_text()
            git(repo, 'tag', 'v1.2.3')
            self.assertEqual(run()['release_tag'], 'v1.2.3')
            self.assertGreater(len((tmp / 'calls').read_text()), len(calls))

    def test_tag_change_during_build_rejects_manifest(self):
        for pinned in (False, True):
            with self.subTest(pinned=pinned), tempfile.TemporaryDirectory() as tmp:
                repo, tmp, env = setup(Path(tmp))
                env['TAG_DURING_BUILD'] = '1'
                identity = [git(repo, 'rev-parse', 'HEAD'), '--source', str(repo)] if pinned else ['--here']
                result = subprocess.run([sys.executable, str(SCRIPT), 'build', *identity, '--no-screen'],
                                        cwd=repo, env=env, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('source changed', result.stderr)
                self.assertFalse(list((tmp / 'cache/builds').glob('*/manifest.json')))

    @unittest.skipUnless(os.environ.get('RUI_TEST_ZIG_SCREEN_PROBE') == '1',
                         'set RUI_TEST_ZIG_SCREEN_PROBE=1 with fetched packages to build the native screen target')
    def test_screen_cache_follows_observer_inputs_across_checkouts(self):
        source = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as directory:
            batch = Path(directory)
            first, second = batch / 'first', batch / 'second'
            for root in (first, second):
                root.mkdir()
                for name in ('build.zig', 'build.zig.zon', 'openapi.json'):
                    shutil.copyfile(source / name, root / name)
                for name in ('build', 'src', 'screen-emulator'):
                    shutil.copytree(source / name, root / name, symlinks=True,
                                    ignore=shutil.ignore_patterns('.zig-cache', 'zig-out'))

            packages = Path(os.environ.get('ZIG_LOCAL_PKG_DIR', source / 'zig-pkg')).resolve()
            env = dict(os.environ, ZIG_LOCAL_PKG_DIR=str(packages), VERIFY_RUI_SCREEN_HOST=os.uname().nodename)
            command = ['zig', 'build', 'screen-emulator', '--cache-dir', batch / 'cache', '--summary', 'all']

            def screen(root, expected):
                result = subprocess.run(command, cwd=root, env=env, capture_output=True, text=True, timeout=600)
                self.assertEqual(result.returncode, 0, result.stderr)
                renderer = root / 'zig-out/bin/rui-verify-render'
                request = json.dumps({'size': {'width': 46, 'height': 2}, 'text': 'first'})
                rows = subprocess.check_output([renderer], input=request, text=True, timeout=30)
                self.assertEqual(json.loads(rows), [expected])
                return result.stderr

            self.assertIn('(screen) success', screen(first, 'first'))
            renderer = second / 'src/verify_render.zig'
            renderer.write_text(renderer.read_text().replace('draft(gpa, size, req.text)', 'draft(gpa, size, "second")'))
            self.assertIn('(screen) cached', screen(second, 'second'))
            library = next((first / 'zig-out/lib').glob('libghostty-vt.*'))
            self.assertTrue(filecmp.cmp(library, second / 'zig-out/lib' / library.name, shallow=False))

            with (second / 'screen-emulator/build.zig').open('a') as script:
                script.write('\ncomptime { @compileError("changed observer"); }\n')
            changed = subprocess.run(command, cwd=second, env=env, capture_output=True, text=True, timeout=600)
            self.assertNotEqual(changed.returncode, 0)
            self.assertIn('changed observer', changed.stderr)

    def test_disposable_cache_only_applies_to_the_screen_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            command = [sys.executable, str(SCRIPT), 'build', '--here', '--screen-cache-dir']
            for invalid in ('relative', repo / 'inside'):
                result = subprocess.run([*command, invalid], cwd=repo, env=env, text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('outside the checkout', result.stderr)
            self.assertFalse((tmp / 'calls').exists())
            cache = tmp / 'batch'
            env['RUI_BUILD_JOBS'] = '2'
            subprocess.run([*command, cache], cwd=repo, env=env, text=True, capture_output=True, check=True)
            product, screen, actor = (tmp / 'calls').read_text().splitlines()
            self.assertIn('screen-emulator -j2', screen)
            self.assertIn(f'--cache-dir {cache} host={os.uname().nodename}', screen)
            for call in (product, actor):
                self.assertNotIn('--cache-dir', call)
                self.assertTrue(call.endswith('host='))

    def test_screen_cache_upgrade_and_source_change(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            stale = repo / 'zig-out/bin/rui-verify-render'
            stale.parent.mkdir(parents=True)
            stale.write_text('earlier build')
            self.assertNotIn(stale.name, json.loads(build(repo, env).stdout)['files_sha256'])
            result = subprocess.run([sys.executable, str(SCRIPT), 'build', '--here'],
                                    cwd=repo, env=env, text=True, capture_output=True, check=True)
            record = json.loads(result.stdout)
            self.assertTrue(Path(record['screen_library']).is_file())
            self.assertEqual(Path(record['binary']).with_name(stale.name).read_text(), 'renderer')
            self.assertIn(stale.name, record['files_sha256'])
            self.assertIn('screen-emulator', (tmp / 'calls').read_text())
            self.assertNotIn('--cache-dir', (tmp / 'calls').read_text())
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            env['MUTATE_DURING_BUILD'] = '1'
            result = subprocess.run([sys.executable, str(SCRIPT), 'build', '--here', '--no-screen', '--upgrade'],
                                    cwd=repo, env=env, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('source changed', result.stderr)
        with tempfile.TemporaryDirectory() as tmp:
            repo, tmp, env = setup(Path(tmp))
            env['MUTATE_DURING_ACTOR'] = '1'
            result = subprocess.run([sys.executable, str(SCRIPT), 'build', '--here', '--no-screen'],
                                    cwd=repo, env=env, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('source changed', result.stderr)
            self.assertFalse(list((tmp / 'cache/builds').glob('*/manifest.json')))


if __name__ == '__main__':
    unittest.main()
