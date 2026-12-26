#!/usr/bin/env bash
set -uo pipefail
logs=$(mktemp -d "${RUNNER_TEMP:-/tmp}/policy-checks.XXXXXX")
names=()
pids=()

check() {
  local index=${#names[@]}
  names+=("$1")
  shift
  (
    started=$SECONDS
    "$@"
    status=$?
    echo "$((SECONDS - started))" > "$logs/$index.seconds"
    exit "$status"
  ) > "$logs/$index" 2>&1 &
  pids+=("$!")
}

report() {
  local failed=() index status
  for index in "${!names[@]}"; do
    wait "${pids[$index]}"
    status=$?
    echo "::group::${names[$index]}"
    cat "$logs/$index"
    echo "::endgroup::"
    if [ "$status" -ne 0 ]; then
      echo "::error::${names[$index]} failed (exit $status)"
      failed+=("${names[$index]}")
    fi
    echo "${names[$index]}: exit $status after $(cat "$logs/$index.seconds" 2>/dev/null || echo '?') s"
  done
  rm -rf "$logs"
  if [ "${#failed[@]}" -ne 0 ]; then
    printf 'Policy checks failed: %s\n' "${failed[@]}"
    exit 1
  fi
}

workflows() (
  set -euo pipefail
  for workflow in .github/workflows/*.yml; do
    ignores=(-ignore '^unexpected key "cache-mode" for "workflow" section\.')
    if [ "$workflow" = .github/workflows/screens-comment.yml ]; then
      ignores+=(-ignore '^unexpected key "queue" for "concurrency" section\.')
    fi
    "$RUNNER_TEMP/actionlint/actionlint" -shellcheck= "${ignores[@]}" "$workflow"
  done
)

check "Check caller error coverage and shrink-only pending causes" python3 -B tests/ci/caller_errors.py
check "Check flake sources and shrink-only allowances" python3 -B tests/ci/flake_sources.py
check "Check client locality and shrink-only exceptions" python3 -B tests/ci/client_locality.py
check "Check the deep-modules allowance does not grow past trusted main" python3 -B tests/ci/deep_modules_allowance.py
check "Check per-call loop debt does not grow past trusted main" python3 -B tests/ci/loop_debt.py
check "Check comments and the shrink-only allowance" python3 -B tests/ci/comments.py
check "Check that test scripts read no dropped Store table or column" python3 -B tests/ci/script_columns.py
check "Run tests/ci, less self-checks whose inputs are unchanged" python3 -B tests/ci/policy_suite.py --skips "$SKIPS"
check "Reject undefined fixture names before native builds" python3 -m ruff check --select F821 tests
check "Check the TypeScript client's generated wire types and type-check it" python3 -B tests/ci/typescript_policy.py
check "Validate workflows with pinned-linter compatibility exceptions" workflows
if [ "${LOADGEN:-}" = true ]; then
  check "Run harness-bench/loadgen go vet and go test" env GOFLAGS=-mod=mod GOTOOLCHAIN=local bash -c 'cd harness-bench/loadgen && go vet ./... && go test ./...'
  check "Run harness-bench/bench Python tests" python3 -B -m unittest discover -s harness-bench/bench -t harness-bench
fi

report
