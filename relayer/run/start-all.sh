#!/usr/bin/env bash
# Shader TESTNET relayer: idempotent cold start. Safe to run any time, repeatedly.
# Restores anything missing (npm deps, dist/ build, pinned verification key, cloudflared),
# checks the secret files exist (without printing them), then starts the supervisor and
# the watchdog if they are not already running, and waits for /v1/info.
set -u
# shellcheck source=common.sh
. "$(dirname "$0")/common.sh"
cd "$ROOT" || exit 1
rm -f "$STATE/stopped"
say() { printf '%s\n' "$*"; }
fail=0

# 1. Node
command -v node > /dev/null || { say "ERROR: node is not installed"; exit 1; }

# 2. npm dependencies
if [ ! -d node_modules ] || [ ! -f node_modules/.package-lock.json ]; then
  say "installing npm dependencies (npm ci)"
  npm ci --no-audit --no-fund > "$STATE/npm-ci.log" 2>&1 || { say "ERROR: npm ci failed (see run/state/npm-ci.log)"; exit 1; }
fi

# 3. Build (dist/ is lost when the box is replaced)
if [ ! -f dist/relayer/index.js ] || [ src/relayer/db.ts -nt dist/relayer/index.js ]; then
  say "building relayer (npm run build)"
  npm run build > "$STATE/build.log" 2>&1 || { say "ERROR: build failed (see run/state/build.log)"; exit 1; }
fi

# 4. Pinned verification key
VKEY="$ROOT/circuits/pinned/verification_key.json"
if [ ! -s "$VKEY" ]; then
  if [ -s /workspace/shader-deploy-artifacts/circuits-pinned/verification_key.json ]; then
    mkdir -p circuits/pinned
    ln -sfn /workspace/shader-deploy-artifacts/circuits-pinned/verification_key.json "$VKEY"
  else
    say "downloading pinned verification key (circuits-pinned-v1 release)"
    mkdir -p circuits/pinned
    curl -fsSL -o "$VKEY" https://github.com/Chenz0-13/shade-protocol/releases/download/circuits-pinned-v1/verification_key.json \
      || { say "ERROR: verification key missing and download failed"; exit 1; }
  fi
fi

# 5. cloudflared + bwrap (cloudflared lives in ~/.local/bin; restore into run/bin if gone)
mkdir -p "$RUN/bin"
export PATH="$RUN/bin:$PATH"
if ! command -v cloudflared > /dev/null; then
  say "downloading cloudflared"
  curl -fsSL -o "$RUN/bin/cloudflared" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 \
    && chmod +x "$RUN/bin/cloudflared" || { say "ERROR: cloudflared missing and download failed"; exit 1; }
fi
command -v bwrap > /dev/null || say "WARNING: bwrap missing; tunnel may fail if box DNS hijacks the Cloudflare edge names"

# 6. Secrets present? (names only, never values)
if [ -z "${RELAYER_PRIVATE_KEY:-}" ] && [ ! -s "${RELAYER_WALLET_FILE:-/workspace/shader-testnet-wallets/relayer.json}" ]; then
  say "ERROR: relayer key missing: set RELAYER_PRIVATE_KEY or restore the relayer wallet file"; fail=1
fi
if [ ! -s "$CF/tunnel.env" ] && [ -z "${TUNNEL_TOKEN:-}" ]; then
  if [ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]; then
    umask 077; mkdir -p "$CF"
    printf 'TUNNEL_TOKEN=%s\n' "$CLOUDFLARE_TUNNEL_TOKEN" > "$CF/tunnel.env"
    say "restored run/cf/tunnel.env from CLOUDFLARE_TUNNEL_TOKEN"
  else
    say "WARNING: no tunnel token (run/cf/tunnel.env, TUNNEL_TOKEN or CLOUDFLARE_TUNNEL_TOKEN); a temporary quick-tunnel URL will be used"
  fi
fi
if [ ! -s "$RUN/neon.env" ] && [ -z "${DATABASE_URL:-}" ]; then
  say "note: no Neon DATABASE_URL; relayer runs without database job logging"
fi
[ "$fail" -eq 0 ] || exit 1

# 7. Supervisor
if supervisor_running; then
  say "supervisor already running"
else
  say "starting supervisor"
  setsid nohup bash "$RUN/supervisor.sh" > /dev/null 2>&1 < /dev/null 8>&- 9>&- &
fi

# 8. Watchdog
bash "$RUN/watchdog.sh"

# 9. Wait for health
for _ in $(seq 1 30); do
  [ "$(http_code "$LOCAL_INFO" 5)" = "200" ] && break
  sleep 2
done
exec bash "$RUN/relayerctl.sh" status
