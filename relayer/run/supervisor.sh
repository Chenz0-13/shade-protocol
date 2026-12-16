#!/usr/bin/env bash
# Shader TESTNET relayer supervisor. Keeps the relayer and the cloudflared tunnel alive.
# Single instance: a second copy exits (flock on run/supervisor.lock), and on start it
# adopts or cleans up any relayer/tunnel processes left over from an earlier supervisor,
# so two relayers can never run at once (which could double-use nonces).
# Named tunnel (-> https://relayer.shaderprotocol.xyz) if run/cf/tunnel.env or
# TUNNEL_TOKEN is set; otherwise a temporary quick tunnel.
# The tunnel token is passed to cloudflared through its environment, never argv.
# Never prints secrets.
set -u
# shellcheck source=common.sh
. "$(dirname "$0")/common.sh"
export TUNNEL_TRANSPORT_PROTOCOL=http2

exec 9>"$RUN/supervisor.lock"
if ! flock -n 9; then
  if supervisor_running; then
    echo "supervisor already running"
    exit 0
  fi
  # Lock held only by orphaned loops from a killed supervisor: drop those loops
  # (their relayer/cloudflared children are adopted below) and take the lock.
  orphans="$(pids_here '(^|[ /])supervisor\.sh( |$)' | grep -vx "$$")"
  slog "supervisor lock held by orphaned loops ($(echo $orphans | tr '\n' ' ')); removing them"
  # shellcheck disable=SC2086
  [ -n "$orphans" ] && kill $orphans 2>/dev/null
  sleep 1
  if ! flock -w 10 9; then
    echo "supervisor lock still busy"
    exit 1
  fi
fi
echo $$ > "$STATE/supervisor.pid"

adopt_or_clean() {
  # Relayer: keep it only if exactly one healthy instance is listening; else clear.
  local r l t
  r="$(relayer_pids | wc -l)"; l="$(launcher_pids | wc -l)"; t="$(tunnel_pids | wc -l)"
  if [ "$r" -eq 1 ] && [ "$l" -le 1 ] && [ "$(http_code "$LOCAL_INFO" 5)" = "200" ]; then
    slog "adopting running relayer (pid $(relayer_pids | tr '\n' ' '))"
    echo 1 > "$STATE/adopt-relayer"
  else
    rm -f "$STATE/adopt-relayer"
    if [ "$r" -gt 0 ] || [ "$l" -gt 0 ]; then
      slog "cleaning up leftover relayer processes (relayer=$r launcher=$l)"
      # shellcheck disable=SC2046
      kill $(launcher_pids) $(relayer_pids) 2>/dev/null || true
      sleep 2
      # shellcheck disable=SC2046
      kill -9 $(launcher_pids) $(relayer_pids) 2>/dev/null || true
    fi
  fi
  # Tunnel: adopt a single running cloudflared only if the public URL answers.
  if [ "$t" -ge 1 ] && [ "$(tunnel_pids | wc -l)" -le 2 ] && [ "$(http_code "$PUBLIC_INFO" 15)" = "200" ]; then
    slog "adopting running cloudflared (pid $(tunnel_pids | tr '\n' ' '))"
    echo 1 > "$STATE/adopt-tunnel"
  else
    rm -f "$STATE/adopt-tunnel"
    if [ "$t" -gt 0 ]; then
      slog "cleaning up leftover cloudflared processes ($t)"
      # shellcheck disable=SC2046
      kill $(tunnel_pids) 2>/dev/null || true
      sleep 2
      # shellcheck disable=SC2046
      kill -9 $(tunnel_pids) 2>/dev/null || true
    fi
  fi
}

relayer_loop() {
  exec 9>&-  # do not hold the supervisor lock in child loops
  if [ -f "$STATE/adopt-relayer" ]; then
    rm -f "$STATE/adopt-relayer"
    while [ -n "$(relayer_pids)" ]; do sleep 2; done
    slog "adopted relayer exited - restarting"
  fi
  while true; do
    if [ -n "$(relayer_pids)" ]; then
      # Something else is serving the relayer; never start a second one.
      sleep 5
      continue
    fi
    slog "starting relayer"
    node "$RUN/launch-relayer.mjs" >> "$ROOT/relayer.log" 2>&1 9>&-
    slog "relayer exited $? - restarting in 2s"
    sleep 2
  done
}

tunnel_loop() {
  exec 9>&-
  if [ -f "$STATE/adopt-tunnel" ]; then
    rm -f "$STATE/adopt-tunnel"
    while [ -n "$(tunnel_pids)" ]; do sleep 2; done
    slog "adopted cloudflared exited - restarting"
  fi
  while true; do
    if [ -n "$(tunnel_pids)" ]; then
      sleep 5
      continue
    fi
    if [ -z "${TUNNEL_TOKEN:-}" ] && [ -s "$CF/tunnel.env" ]; then
      # shellcheck disable=SC1091
      . "$CF/tunnel.env"
    fi
    if [ -n "${TUNNEL_TOKEN:-}" ]; then
      slog "starting NAMED cloudflared tunnel"
      TUNNEL_TOKEN="$TUNNEL_TOKEN" bwrap --dev-bind / / --ro-bind "$RUN/argotunnel.hosts" /etc/hosts --die-with-parent \
        cloudflared tunnel --no-autoupdate --protocol http2 --edge-ip-version 4 run >> "$ROOT/cloudflared.log" 2>&1 9>&-
    else
      slog "starting QUICK cloudflared tunnel (temporary URL)"
      bwrap --dev-bind / / --ro-bind "$RUN/argotunnel.hosts" /etc/hosts --die-with-parent \
        cloudflared tunnel --url "http://127.0.0.1:$RELAYER_PORT" --no-autoupdate --protocol http2 --edge-ip-version 4 \
        >> "$ROOT/cloudflared.log" 2>&1 9>&-
    fi
    slog "cloudflared exited $? - restarting in 2s"
    sleep 2
  done
}

# health watchdog: every 60s check local relayer; restart the relayer child if it stops answering
watchdog() {
  exec 9>&-
  local fails=0
  while true; do
    sleep 60
    # keep the outer watchdog alive (it restarts this supervisor if it dies)
    if [ ! -f "$STATE/stopped" ] && ! watchdog_running; then
      slog "watchdog not running - starting it"
      bash "$RUN/watchdog.sh" >> "$SLOG" 2>&1
    fi
    if [ "$(http_code "$LOCAL_INFO" 10)" = "200" ]; then
      fails=0
    else
      fails=$((fails+1))
      slog "health check failed ($fails)"
      if [ "$fails" -ge 3 ]; then
        slog "relayer unresponsive - killing node relayer so its loop restarts it"
        # shellcheck disable=SC2046
        kill $(relayer_pids) 2>/dev/null || true
        fails=0
      fi
    fi
  done
}

trap 'slog "supervisor stopping"; kill 0' TERM INT
adopt_or_clean
relayer_loop &
tunnel_loop &
watchdog &
# Orphaned loops from a killed earlier supervisor would restart processes a second time.
# Drop orphaned relayer/health loops (their node children keep running). An orphaned tunnel
# loop is left alone: killing it would kill cloudflared (bwrap --die-with-parent); it is
# harmless while cloudflared runs, and the tunnel loop never starts a second cloudflared.
for p in $(pids_here '(^|[ /])supervisor\.sh( |$)'); do
  [ "$p" = "$$" ] && continue
  [ "$(ps -o ppid= -p "$p" | tr -d ' ')" = "$$" ] && continue
  kids="$(for c in $(pgrep -P "$p"); do tr '\0' ' ' < "/proc/$c/cmdline" 2>/dev/null || true; echo; done)"
  if echo "$kids" | grep -q 'cloudflared'; then
    slog "leaving orphaned tunnel loop $p in place (owns running cloudflared)"
  else
    slog "removing orphaned supervisor loop $p"
    kill "$p" 2>/dev/null || true
  fi
done
slog "supervisor started pid $$"
wait
