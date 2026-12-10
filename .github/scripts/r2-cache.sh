#!/usr/bin/env bash
set -euo pipefail
mode=$1 name=$2
if [ -z "${R2_ACCESS_KEY_ID:-}" ] || [ -z "${R2_SECRET_ACCESS_KEY:-}" ] || [ -z "${R2_ACCOUNT_ID:-}" ]; then
  echo "No R2 credentials; skipping the R2 $mode of $name"
  exit 0
fi
url="https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com/rui-ci-cache/$name.tar.zst"
r2() { curl --fail --silent --show-error --retry 3 --aws-sigv4 'aws:amz:auto:s3' --user "$R2_ACCESS_KEY_ID:$R2_SECRET_ACCESS_KEY" "$@"; }
paths=("$HOME/.cache/zig" "$PWD/.zig-cache" "$PWD/zig-pkg" "$PWD/screen-emulator/zig-pkg")
case "$mode" in
  get)
    archive="$RUNNER_TEMP/r2-get.tar.zst"
    if ! r2 --output "$archive" "$url"; then echo "No R2 copy of $name"; exit 0; fi
    zstd -tq "$archive"
    zstd -dc "$archive" | tar -xPf -
    rm -f "$archive"
    echo "restored=true" >> "${GITHUB_OUTPUT:-/dev/null}"
    echo "Restored $name from R2" ;;
  put)
    existing=()
    for path in "${paths[@]}"; do if [ -e "$path" ]; then existing+=("$path"); fi; done
    archive="$RUNNER_TEMP/r2-put.tar.zst"
    tar -cPf - "${existing[@]}" | zstd -q -T0 -3 -o "$archive"
    r2 --upload-file "$archive" -H 'Content-Type: application/zstd' "$url"
    echo "Saved $name to R2 ($(du -h "$archive" | cut -f1))"
    rm -f "$archive" ;;
  *) echo "usage: $0 get|put NAME" >&2; exit 2 ;;
esac
