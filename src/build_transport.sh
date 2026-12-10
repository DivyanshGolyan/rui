#!/bin/sh
set -eu

script_dir=$(dirname -- "$0")
. "$script_dir/build_transport_common.sh"

openssl_source=$1
nghttp2_source=$2
prefix=$3
target=$4
zig=$5

case "$target" in
    aarch64-macos)
        openssl_target=darwin64-arm64-cc
        host=aarch64-apple-darwin
        openssl_dir="$prefix/ssl"
        sdk=$(xcrun --sdk macosx --show-sdk-path)
        cc="/usr/bin/clang -arch arm64 -isysroot $sdk -mmacosx-version-min=11.0"
        ;;
    x86_64-macos)
        openssl_target=darwin64-x86_64-cc
        host=x86_64-apple-darwin
        openssl_dir="$prefix/ssl"
        sdk=$(xcrun --sdk macosx --show-sdk-path)
        cc="/usr/bin/clang -arch x86_64 -isysroot $sdk -mmacosx-version-min=11.0"
        ;;
    aarch64-linux)
        openssl_target=linux-aarch64
        compiler_target=aarch64-linux-gnu
        host=aarch64-linux-gnu
        openssl_dir=/etc/ssl
        cc="zig cc -target $compiler_target"
        ;;
    x86_64-linux)
        openssl_target=linux-x86_64
        compiler_target=x86_64-linux-gnu
        host=x86_64-linux-gnu
        openssl_dir=/etc/ssl
        cc="zig cc -target $compiler_target"
        ;;
    *)
        echo "unsupported pinned transport target: $target" >&2
        exit 1
        ;;
esac

build_root=$(mktemp -d "${TMPDIR:-/tmp}/rui-transport.XXXXXX")
openssl_build="$build_root/openssl"
nghttp2_build="$build_root/nghttp2"
log="$build_root/build.log"
openssl_prefix="$prefix"
openssl_destdir=
case "$target" in
    *-linux)
        # OpenSSL: records its module and engine paths in the static library.
        # Stage the install separately so those paths do not name a build worker.
        openssl_prefix=/usr/lib/rui/transport
        openssl_destdir="$build_root/install"
        ;;
esac

trap 'transport_cleanup "$?" "$build_root"' EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$openssl_build" "$nghttp2_build" "$prefix"
: >"$log"

# nghttp2 configure: requires pkg-config even for --enable-lib-only, which
# uses no package. This stand-in passes the version check and finds no
# package, so the build is the same on every host, with or without pkg-config.
no_packages="$build_root/pkg-config"
cat >"$no_packages" <<'SHIM'
#!/bin/sh
case "${1-}" in
    --atleast-pkgconfig-version|--version) exit 0 ;;
esac
exit 1
SHIM
chmod +x "$no_packages"

hidden_root="$build_root/path"
hidden_path=
entry_index=0
old_ifs=$IFS
IFS=:
set -f
for dir in $PATH; do
    set +f
    case "$dir" in
        /*) ;;
        *) continue ;;
    esac
    entry_index=$((entry_index + 1))
    mirror="$hidden_root/$entry_index"
    mkdir -p "$mirror"
    for entry in "$dir"/*; do
        name=${entry##*/}
        case "$name" in
            *pkg-config|pkgconf*) continue ;;
        esac
        if [ -f "$entry" ] && [ -x "$entry" ]; then
            ln -s "$entry" "$mirror/$name"
        fi
    done
    hidden_path=$hidden_path${hidden_path:+:}$mirror
done
set +f
IFS=$old_ifs
PATH=$hidden_path
export PATH
unset PKG_CONFIG

if [ -n "$openssl_destdir" ]; then
    # OpenSSL: its version record includes the compiler command and build date.
    mkdir -p "$hidden_root/compiler"
    ln -s "$zig" "$hidden_root/compiler/zig"
    PATH="$hidden_root/compiler:$PATH"
    release_date=$(sed -n 's/^RELEASE_DATE="\([^"]*\)"$/\1/p' "$openssl_source/VERSION.dat")
    test -n "$release_date"
    SOURCE_DATE_EPOCH=$(LC_ALL=C perl -MTime::Piece -e 'print Time::Piece->strptime($ARGV[0], "%d %b %Y")->epoch' "$release_date")
    export SOURCE_DATE_EPOCH
fi

if [ "${sdk:-}" ]; then
    mkdir -p "$prefix/sdk/System/Library" "$prefix/sdk/usr"
    rm -f \
        "$prefix/sdk/System/Library/Frameworks" \
        "$prefix/sdk/usr/include" \
        "$prefix/sdk/usr/lib"
    ln -s "$sdk/System/Library/Frameworks" "$prefix/sdk/System/Library/Frameworks"
    ln -s "$sdk/usr/include" "$prefix/sdk/usr/include"
    ln -s "$sdk/usr/lib" "$prefix/sdk/usr/lib"
fi

(
    cd "$openssl_build" || exit "$?"
    CC="$cc" AR="$zig ar" RANLIB="$zig ranlib" \
    perl "$openssl_source/Configure" "$openssl_target" \
        no-shared no-tests no-apps no-docs \
        --prefix="$openssl_prefix" --openssldir="$openssl_dir" --libdir=lib || exit "$?"
    make -j4 build_sw || exit "$?"
    make install_sw "DESTDIR=$openssl_destdir" || exit "$?"
    if [ -n "$openssl_destdir" ]; then
        cp -R "$openssl_destdir$openssl_prefix/." "$prefix/" || exit "$?"
    fi
) >>"$log" 2>&1 || transport_report_failure "$?" "$log"

(
    cd "$nghttp2_build" || exit "$?"
    CC="$cc" AR="$zig ar" RANLIB="$zig ranlib" PKG_CONFIG="$no_packages" \
    sh "$nghttp2_source/configure" --host="$host" \
        --prefix="$prefix" --enable-lib-only --disable-shared --enable-static || exit "$?"
    # Autotools: the pinned release includes generated Autotools files. Archive extraction
    # can reorder mtimes and spuriously request a local aclocal/automake.
    make -j4 ACLOCAL=true AUTOMAKE=true AUTOCONF=true AUTOHEADER=true || exit "$?"
    make install ACLOCAL=true AUTOMAKE=true AUTOCONF=true AUTOHEADER=true || exit "$?"
) >>"$log" 2>&1 || transport_report_failure "$?" "$log"

grep '^# *define OPENSSL_VERSION_STR "3.6.5"' "$prefix/include/openssl/opensslv.h" >/dev/null
grep '^#define NGHTTP2_VERSION "1.71.0"' "$prefix/include/nghttp2/nghttp2ver.h" >/dev/null
test -f "$prefix/lib/libnghttp2.a"
test -f "$prefix/lib/libssl.a"
test -f "$prefix/lib/libcrypto.a"
