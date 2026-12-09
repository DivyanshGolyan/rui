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
    def test_first_failed_stage_stops_the_recipe_and_takes_precedence_over_log_and_cleanup(self):
        recipes = {
            'build_transport.sh': ('openssl-configure', 'openssl-compile', 'openssl-install',
                                   'nghttp2-configure', 'nghttp2-compile', 'nghttp2-install'),
            'build_transport_headers.sh': ('openssl-configure', 'openssl-headers'),
        }
        with tempfile.TemporaryDirectory(prefix='rui transport ') as directory:
            root = Path(directory)
            tools, openssl, nghttp2 = (root / name for name in ('tools', 'open ssl', 'nghttp2'))
            (openssl / 'include/openssl').mkdir(parents=True)
            (nghttp2 / 'lib/includes/nghttp2').mkdir(parents=True)
            (openssl / 'include/openssl/generated.h.in').touch()
            (openssl / 'include/openssl/opensslv.h').write_text('# define OPENSSL_VERSION_STR "3.6.5"\n')
            (openssl / 'VERSION.dat').write_text('RELEASE_DATE="29 Sep 2026"\n')
            (nghttp2 / 'lib/includes/nghttp2/nghttp2ver.h').write_text('#define NGHTTP2_VERSION "1.71.0"\n')
            tools.mkdir()
            real_tail, real_rm, real_perl = (shutil.which(tool) for tool in ('tail', 'rm', 'perl'))
            for command in ('cat', 'chmod', 'cp', 'dirname', 'grep', 'ln', 'mkdir', 'mktemp', 'sed', 'sh'):
                (tools / command).symlink_to(shutil.which(command))

            def write_script(path, body):
                path.write_text('#!/bin/sh\nset -eu\n' + STAGE + body)
                path.chmod(0o700)

            write_script(tools / 'perl', '''
if [ "$1" = '-MTime::Piece' ]; then exec "$REAL_PERL" "$@"; fi
stage openssl-configure
''')
            write_script(nghttp2 / 'configure', 'stage nghttp2-configure\n')
            write_script(tools / 'tail', '''
printf '%s\\n' log >> "$WITNESS"
if [ "$LOG_STATUS" -ne 0 ]; then exit "$LOG_STATUS"; fi
exec "$REAL_TAIL" "$@"
''')
            write_script(tools / 'rm', '''
printf '%s\\n' cleanup >> "$WITNESS"
if [ "$CLEANUP_STATUS" -ne 0 ]; then exit "$CLEANUP_STATUS"; fi
exec "$REAL_RM" "$@"
''')
            write_script(tools / 'make', '''
case "$1 $*" in
    'install_sw '*)
        stage openssl-install
        test -n "${2#DESTDIR=}"
        test "$SOURCE_DATE_EPOCH" = 1790640000
        installed="${2#DESTDIR=}/usr/lib/rui/transport"
        mkdir -p "$installed/include/openssl" "$installed/lib"
        cp "$OPENSSL/include/openssl/opensslv.h" "$installed/include/openssl/"
        : > "$installed/lib/libssl.a"
        : > "$installed/lib/libcrypto.a" ;;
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
            for script, stages in recipes.items():
                cases = [(stage, log_status, cleanup_status) for stage in stages
                         for log_status in (0, 64) for cleanup_status in (0, 65)]
                cases.extend([('', 0, 0), ('', 0, 65)])
                target = 'x86_64-linux' if script == 'build_transport.sh' else 'aarch64-macos'
                for index, (failed, log_status, cleanup_status) in enumerate(cases):
                    with self.subTest(script=script, failed=failed, log=log_status, cleanup=cleanup_status):
                        case = root / f'{script} {index}'
                        prefix, scratch, witness = (case / name for name in ('prefix', 'scratch', 'events'))
                        scratch.mkdir(parents=True)
                        environment = dict(
                            os.environ, PATH=str(tools), TMPDIR=str(scratch), WITNESS=str(witness),
                            PREFIX=str(prefix), OPENSSL=str(openssl), NGHTTP2=str(nghttp2), FAIL_STAGE=failed,
                            LOG_STATUS=str(log_status), CLEANUP_STATUS=str(cleanup_status),
                            REAL_TAIL=real_tail, REAL_RM=real_rm, REAL_PERL=real_perl,
                        )
                        command = ['/bin/sh', str(ROOT / 'src' / script), str(openssl), str(nghttp2), str(prefix), target, 'zig']
                        result = subprocess.run(command, env=environment, capture_output=True, text=True, timeout=20)
                        self.assertEqual(result.returncode, 63 if failed else cleanup_status, result.stderr)
                        expected = [*stages[:stages.index(failed) + 1], 'log'] if failed else list(stages)
                        self.assertEqual(witness.read_text().splitlines(), [*expected, 'cleanup'])
                        self.assertEqual(len(list(scratch.iterdir())), int(cleanup_status != 0))
                        if failed and not log_status:
                            self.assertEqual(result.stderr.count(f'transport stage: {failed}\n'), 1)
                        else:
                            self.assertEqual(result.stderr, '')
                        self.assertEqual((prefix / 'include/nghttp2/nghttp2ver.h').is_file(), not failed)

    def test_diagnostic_failure_keeps_the_stage_status(self):
        command = ['/bin/sh', '-c', '(. "$1"; transport_report_failure 7 /nonexistent)', 'sh',
                   str(ROOT / 'src' / 'build_transport_common.sh')]
        result = subprocess.run(command, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 7, result.stderr)
