import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

STAGE = '''
stage() {
    printf '%s\n' "$1" >> "$WITNESS"
    printf 'transport stage: %s\n' "$1" >&2
    if [ "$1" = "$FAIL_STAGE" ]; then exit 63; fi
}
'''


class BuildTransportTest(unittest.TestCase):
    def test_first_failed_stage_returns_its_status_and_prevents_later_stages(self):
        recipes = {
            'build_transport.sh': ('openssl-configure', 'openssl-compile', 'openssl-install',
                                   'nghttp2-configure', 'nghttp2-compile', 'nghttp2-install'),
            'build_transport_headers.sh': ('openssl-configure', 'openssl-headers'),
        }
        with tempfile.TemporaryDirectory(prefix='rui transport ') as directory:
            root = Path(directory)
            tools, openssl, nghttp2, scratch = (root / name for name in ('tools', 'open ssl', 'nghttp2', 'scratch'))
            (openssl / 'include/openssl').mkdir(parents=True)
            (nghttp2 / 'lib/includes/nghttp2').mkdir(parents=True)
            (openssl / 'include/openssl/generated.h.in').touch()
            (openssl / 'include/openssl/opensslv.h').write_text('# define OPENSSL_VERSION_STR "3.6.5"\n')
            (nghttp2 / 'lib/includes/nghttp2/nghttp2ver.h').write_text('#define NGHTTP2_VERSION "1.71.0"\n')
            tools.mkdir()
            scratch.mkdir()
            for command in ('cat', 'chmod', 'cp', 'grep', 'ln', 'mkdir', 'mktemp', 'rm', 'sh', 'tail'):
                (tools / command).symlink_to(shutil.which(command))

            def write_script(path, body):
                path.write_text('#!/bin/sh\nset -eu\n' + STAGE + body)
                path.chmod(0o700)

            write_script(tools / 'perl', 'stage openssl-configure\n')
            write_script(nghttp2 / 'configure', 'stage nghttp2-configure\n')
            write_script(tools / 'make', '''
case "$1 $*" in
    'install_sw '*)
        stage openssl-install
        mkdir -p "$PREFIX/include/openssl" "$PREFIX/lib"
        cp "$OPENSSL/include/openssl/opensslv.h" "$PREFIX/include/openssl/"
        : > "$PREFIX/lib/libssl.a"
        : > "$PREFIX/lib/libcrypto.a" ;;
    'install '*)
        stage nghttp2-install
        mkdir -p "$PREFIX/include/nghttp2"
        cp "$NGHTTP2/lib/includes/nghttp2/nghttp2ver.h" "$PREFIX/include/nghttp2/"
        : > "$PREFIX/lib/libnghttp2.a" ;;
    *build_sw) stage openssl-compile ;;
    *generated.h)
        stage openssl-headers
        mkdir -p include/openssl
        : > include/openssl/generated.h ;;
    '-j4 '*) stage nghttp2-compile ;;
    *) exit 91 ;;
esac
''')
            witness = root / 'stages'
            for script, stages in recipes.items():
                for index, failed in enumerate((*stages, '')):
                    with self.subTest(script=script, failed=failed):
                        prefix = root / f'{script} {index}'
                        witness.unlink(missing_ok=True)
                        environment = dict(os.environ, PATH=str(tools), TMPDIR=str(scratch), WITNESS=str(witness),
                                           PREFIX=str(prefix), OPENSSL=str(openssl), NGHTTP2=str(nghttp2), FAIL_STAGE=failed)
                        target = 'x86_64-linux' if script == 'build_transport.sh' else 'aarch64-macos'
                        command = ['/bin/sh', str(ROOT / 'src' / script), str(openssl), str(nghttp2), str(prefix), target, 'zig']
                        result = subprocess.run(command, env=environment, capture_output=True, text=True, timeout=20)
                        self.assertEqual(result.returncode, 63 if failed else 0, result.stderr)
                        self.assertEqual(witness.read_text().splitlines(), list(stages[:index + 1]))
                        self.assertEqual(list(scratch.iterdir()), [])
                        if failed:
                            self.assertEqual(result.stderr.count(f'transport stage: {failed}\n'), 1)
                            self.assertFalse((prefix / 'include/nghttp2/nghttp2ver.h').exists())
                        else:
                            self.assertEqual(result.stderr, '')
                            self.assertTrue((prefix / 'include/nghttp2/nghttp2ver.h').is_file())
