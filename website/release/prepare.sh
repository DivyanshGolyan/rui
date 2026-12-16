#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 2 || ! $1 =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo 'usage: release/prepare.sh <version> <output-dir>' >&2
  exit 2
fi
version=${1#v}
script=$(cd "$(dirname "$0")" && pwd)
commit=$(git -C "$script" rev-parse --verify "refs/tags/v$version^{commit}")
mkdir -p "$2"
out=$(cd "$2" && pwd)
stage=$(mktemp -d "$out/.prepare.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
url="https://github.com/DivyanshGolyan/rui/releases/download/v$version"
name="rui-$version-linux-arm64.tar.gz"
fetch() {
  curl -q --fail --silent --show-error --location --retry 3 --proto '=https' "$url/$1" -o "$stage/$1"
}
fetch SHA256SUMS
fetch "$name"
(
  cd "$stage"
  awk -v file="$name" '$2 == file {print $1 "  " file}' SHA256SUMS | shasum -a 256 -c -
  mv "$name" rui.tar.gz
  rm SHA256SUMS
)
git -C "$script/../.." archive --format=tar.gz "$commit" > "$stage/source.tgz"
for mode in build verify; do
  docker run --rm --platform linux/arm64 --network none --user "$(id -u):$(id -g)" \
    --tmpfs "/home/user:exec,uid=$(id -u),gid=$(id -g),mode=0700" \
    -v "$script:/release:ro" -v "$stage:/assets" --entrypoint python3 \
    "${RUI_SEED_IMAGE:-python:3.12-slim-bookworm}" /release/seed.py /assets "$version" "$commit" "$mode"
done
mv "$stage"/{rui.tar.gz,source.tgz,seed.tgz} "$out/"
