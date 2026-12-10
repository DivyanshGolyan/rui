#!/usr/bin/env bash
set -uo pipefail
if [ "${1:-}" = -- ]; then shift; fi
log=$(mktemp "${RUNNER_TEMP:-/tmp}/policy.XXXXXX")
nice -n 10 bash .github/actions/policy/checks.sh > "$log" 2>&1 &
checks=$!
"$@"
command=$?
wait "$checks"
policy=$?
echo "::group::Policy checks, run beside: $*"
cat "$log"
echo "::endgroup::"
if [ "$policy" -ne 0 ]; then
  echo "::error::Policy checks failed (exit $policy)"
  echo "policy=failure" >> "${GITHUB_OUTPUT:-/dev/null}"
else
  echo "policy=success" >> "${GITHUB_OUTPUT:-/dev/null}"
fi
if [ "$command" -ne 0 ]; then
  echo "::error::The command beside the policy checks failed (exit $command): $*"
fi
exit "$command"
