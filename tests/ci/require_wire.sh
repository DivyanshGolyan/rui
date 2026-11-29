#!/usr/bin/env bash
set -euo pipefail

# Each missing input fails here; the tests alone would skip and pass.
git rev-parse --verify -q origin/main >/dev/null || {
    echo '::error::origin/main is missing, so the wire check has no merge base.'; exit 1; }
git tag --list 'v0.*' > "$RUNNER_TEMP/tags"
grep -qE '^v0\.[0-9]+\.[0-9]+$' "$RUNNER_TEMP/tags" || {
    echo '::error::No v0 release tag is fetched, so the wire check has no release to compare.'; exit 1; }
cd tests/ci
python3 -B -m unittest -v \
    test_wire_version.WireVersionTest.test_wire_contract_changes_bump_wire_version \
    test_wire_version.WireVersionTest.test_wire_version_moves_once_per_release > "$RUNNER_TEMP/wire-version.log" 2>&1 || {
    cat "$RUNNER_TEMP/wire-version.log"; exit 1; }
cat "$RUNNER_TEMP/wire-version.log"
if grep -q skipped "$RUNNER_TEMP/wire-version.log"; then
    echo '::error::A wire-version test skipped, so the wire contract was not compared.'; exit 1
fi
