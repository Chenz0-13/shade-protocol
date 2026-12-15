#!/usr/bin/env bash
# Shader TESTNET relayer control. Usage: run/relayerctl.sh {start|stop|restart|status|ensure}
#   start/ensure  bring everything up (idempotent; same as run/start-all.sh)
#   stop          intentional stop: sets run/state/stopped so the watchdog does not restart it
#   restart       stop, then start
#   status        processes and /v1/info codes
# Only touches processes whose working directory is inside this checkout, so unrelated
# processes (e.g. another ./supervisor.sh elsewhere) are never affected. Never prints secrets.
set -u
# shellcheck source=common.sh
. "$(dirname "$0")/common.sh"

kill_scoped() {
  local pids
  pids="$( { pids_here '(^|[ /])watchdog.sh( |$)'; pids_here '(^|[ /])supervisor.sh( |$)'; launcher_pids; relayer_pids; tunnel_pids; pids_here 'run/start-relayer\.sh'; pids_here 'run/start-tunnel\.sh'; } | sort -u)"
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.5
    pids="$( { pids_here '(^|[ /])watchdog.sh( |$)'; pids_here '(^|[ /])supervisor.sh( |$)'; launcher_pids; relayer_pids; tunnel_pids; } | sort -u)"
    [ -n "$pids" ] || return 0
  done
  # shellcheck disable=SC2086
  kill -9 $pids 2>/dev/null || true
}

status() {
  echo "supervisor: $(supervisor_running && echo running || echo stopped)   watchdog: $(watchdog_running && echo running || echo stopped)   stopped-flag: $([ -f "$STATE/stopped" ] && echo yes || echo no)"
  echo "relayer procs: $(relayer_pids | wc -l) ($(relayer_pids | tr '\n' ' '))  cloudflared procs: $(pids_here '^cloudflared tunnel| cloudflared tunnel ' | wc -l) ($(pids_here '^cloudflared tunnel| cloudflared tunnel ' | tr '\n' ' '))  mode: $([ -s "$CF/tunnel.env" ] && echo named || echo quick)"
  echo "local  $LOCAL_INFO: $(http_code "$LOCAL_INFO" 8)"
  echo "public $PUBLIC_INFO: $(http_code "$PUBLIC_INFO" 15)"
}

case "${1:-status}" in
  start|ensure) exec bash "$RUN/start-all.sh" ;;
  stop)
    touch "$STATE/stopped"
    kill_scoped
    slog "stopped via relayerctl"
    status ;;
  restart)
    touch "$STATE/stopped"
    kill_scoped
    exec bash "$RUN/start-all.sh" ;;
  status) status ;;
  *) echo "usage: $0 {start|stop|restart|status|ensure}"; exit 2 ;;
esac
