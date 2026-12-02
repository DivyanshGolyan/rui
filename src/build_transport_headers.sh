#!/bin/sh
set -eu

openssl_source=$1
nghttp2_source=$2
prefix=$3
target=$4

case "$target" in
    aarch64-macos) openssl_target=darwin64-arm64-cc ;;
    x86_64-macos) openssl_target=darwin64-x86_64-cc ;;
    *)
        echo "unsupported transport headers target: $target" >&2
        exit 1
        ;;
esac

build_root=$(mktemp -d "${TMPDIR:-/tmp}/rui-transport-headers.XXXXXX")
log="$build_root/build.log"
cleanup() {
    status=$?
    rm -rf "$build_root" || {
        cleanup_status=$?
        if [ "$status" -eq 0 ]; then exit "$cleanup_status"; fi
    }
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

generated=$(cd "$openssl_source" && for template in include/openssl/*.h.in; do
    printf '%s ' "${template%.in}"
done)
(
    cd "$build_root" || exit "$?"
    perl "$openssl_source/Configure" "$openssl_target" \
        no-shared no-tests no-apps no-docs || exit "$?"
    make $generated || exit "$?"
) >>"$log" 2>&1 || {
    status=$?
    tail -100 "$log" >&2 || :
    exit "$status"
}

mkdir -p "$prefix/include/openssl" "$prefix/include/nghttp2"
cp "$openssl_source"/include/openssl/*.h "$prefix/include/openssl/"
cp "$build_root"/include/openssl/*.h "$prefix/include/openssl/"
cp "$nghttp2_source"/lib/includes/nghttp2/*.h "$prefix/include/nghttp2/"

grep '^# *define OPENSSL_VERSION_STR "3.6.5"' "$prefix/include/openssl/opensslv.h" >/dev/null
grep '^#define NGHTTP2_VERSION "1.71.0"' "$prefix/include/nghttp2/nghttp2ver.h" >/dev/null
