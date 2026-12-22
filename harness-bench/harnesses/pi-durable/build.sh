#!/bin/sh
set -eu
adapter=$1
node=$(command -v "$2")
npm=$(dirname "$node")/npm
dir=$adapter.d
mkdir -p "$dir"
cp package.json package-lock.json adapter.mjs "$dir"
(cd "$dir" && PATH=$(dirname "$node"):$PATH "$npm" ci --omit=dev --no-audit --no-fund)
printf '#!/bin/sh\nexec "%s" "%s/adapter.mjs" "$@"\n' "$node" "$dir" > "$adapter"
chmod +x "$adapter"
