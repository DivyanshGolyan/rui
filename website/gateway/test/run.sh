#!/bin/sh
set -eu
cd "$(dirname "$0")"
export WRANGLER_SEND_METRICS=false
store=$(mktemp -d "$PWD/.case.XXXXXX")
trap 'if [ -n "${worker:-}" ]; then kill "$worker" || :; fi; rm -rf "$store"' EXIT
for phase in initial restart; do
  ../../node_modules/.bin/wrangler dev --local --ip 127.0.0.1 --port 18781 --persist-to "$store" >"$store/log" 2>&1 & worker=$!
  for n in $(seq 1 60); do
    kill -0 "$worker" || { cat "$store/log"; exit 1; }
    if curl -fs http://127.0.0.1:18781/ >/dev/null; then break; fi
    sleep 0.25
  done
  node check.mjs "$phase" || { tail -40 "$store/log"; exit 1; }
  kill "$worker"; wait "$worker" || :; worker=''
done
