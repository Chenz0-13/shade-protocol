#!/usr/bin/env bash
# Shader TESTNET relayer watchdog. Runs as a detached loop (no cron/systemd in this box).
# Every WATCHDOG_INTERVAL seconds (default 20):
#   - if run/state/stopped exists (intentional stop), does nothing;
#   - if the supervisor is not running, runs run/start-all.sh (which also restores missing deps);
#   - if the local relayer /v1/info fails twice in a row, kills the relayer so the supervisor restarts it;
#   - if the relayer is healthy locally but the public URL fails 3 times in a row, restarts cloudflared.
# Single instance via flock on run/watchdog.lock. Never prints secrets.
set -u
# shellcheck source=common.sh
. "$(dirname "$0")/common.sh"
WLOG="$RUN/watchdog.log"
INTERVAL="${WATCHDOG_INTERVAL:-20}"
wlog() { printf '%s %s\n' "$(ts)" "$*" >> "$WLOG"; }

if [ "${1:-}" = "--loop" ]; then
  exec 8>"$RUN/watchdog.lock"
  flock -n 8 || { echo "watchdog already running"; exit 0; }
  exec 9>&-  # never hold the supervisor lock
  echo $$ > "$STATE/watchdog.pid"
  wlog "watchdog started pid $$ (interval ${INTERVAL}s)"
  local_fails=0; public_fails=0
  while true; do
    sleep "$INTERVAL" 8>&-
    if [ -f "$STATE/stopped" ]; then
      local_fails=0; public_fails=0
      continue
    fi
    if ! supervisor_running; then
      wlog "supervisor not running - running start-all.sh"
      bash "$RUN/start-all.sh" >> "$WLOG" 2>&1 8>&-
      sleep 10
      continue
    fi
    lc="$(http_code "$LOCAL_INFO" 10)"
    if [ "$lc" = "200" ]; then
      local_fails=0
    else
      local_fails=$((local_fails+1))
      wlog "local /v1/info = ${lc:-none} (fail $local_fails)"
      if [ "$local_fails" -ge 2 ]; then
        wlog "relayer unhealthy - killing it so the supervisor restarts it"
        # shellcheck disable=SC2046
        kill $(relayer_pids) 2>/dev/null || true
        local_fails=0
      fi
      continue
    fi
    pc="$(http_code "$PUBLIC_INFO" 15)"
    if [ "$pc" = "200" ]; then
      public_fails=0
    else
      public_fails=$((public_fails+1))
      wlog "public /v1/info = ${pc:-none} while local is 200 (fail $public_fails)"
      if [ "$public_fails" -ge 3 ]; then
        wlog "public URL down - restarting cloudflared"
        # shellcheck disable=SC2046
        kill $(tunnel_pids) 2>/dev/null || true
        public_fails=0
        sleep 30
      fi
    fi
  done
fi

# default: make sure one watchdog loop is running (idempotent)
if watchdog_running; then
  echo "watchdog already running"
else
  setsid nohup bash "$RUN/watchdog.sh" --loop > /dev/null 2>&1 < /dev/null 8>&- 9>&- &
  sleep 1
  watchdog_running && echo "watchdog started" || echo "watchdog failed to start (see $WLOG)"
fi
