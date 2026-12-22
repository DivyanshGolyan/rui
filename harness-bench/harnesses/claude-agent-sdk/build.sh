set -eu
out=$1
harness=$2
node=$(command -v node)
app=$out.d
mkdir -p "$app"
cp "$harness/package.json" "$harness/package-lock.json" "$harness/adapter.mjs" "$app"
cd "$app"
npm ci --omit=dev --no-audit --no-fund
cat > "$out" <<SHIM
#!/bin/sh
if [ "\${1-}" = --version ]; then
  exec env -i "$node" -p "const p = require('$app/node_modules/@anthropic-ai/claude-agent-sdk/package.json'); p.version + ' (Claude Code ' + p.claudeCodeVersion + ')'"
fi
exec env -i "$node" "$app/adapter.mjs" "\$@"
SHIM
chmod +x "$out"
