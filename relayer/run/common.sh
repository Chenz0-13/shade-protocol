# shellcheck shell=bash
# Shared helpers for the Shader TESTNET relayer scripts. Sourced, never run directly.
# Never prints secrets (relayer key, tunnel token, Neon URL).
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN="$ROOT/run"
STATE="$RUN/state"
CF="$RUN/cf"
SLOG="$RUN/supervisor.log"
mkdir -p "$STATE"
export PATH="/home/box/.local/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

RELAYER_PORT="${PORT:-8787}"
LOCAL_INFO="http://127.0.0.1:${RELAYER_PORT}/v1/info"
PUBLIC_INFO="${RELAYER_PUBLIC_URL:-https://relayer.shaderprotocol.xyz}/v1/info"

ts() { date -Iseconds; }
slog() { printf '%s %s\n' "$(ts)" "$*" >> "$SLOG"; }

# PIDs whose cwd is inside this checkout and whose command line matches $1.
# cwd scoping keeps us away from unrelated processes (e.g. another ./supervisor.sh).
pids_here() {
  local pat="$1" p cwd
  for p in $(pgrep -f -- "$pat" 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cwd="$(readlink "/proc/$p/cwd" 2>/dev/null)" || continue
    case "$cwd" in "$ROOT"|"$ROOT"/*) echo "$p" ;; esac
  done
}

http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-10}" "$1" 2>/dev/null || true; }

# Supervisor PIDs: bash processes running run/supervisor.sh in this checkout that still have
# at least one child loop (also a supervisor.sh bash). Orphaned loops left behind when the
# supervisor itself was killed have no such children, so they do not count.
supervisor_pids() {
  local p c child
  for p in $(pids_here '(^|[ /])supervisor\.sh( |$)'); do
    for c in $(pgrep -P "$p" 2>/dev/null); do
      child="$(tr '\0' ' ' < "/proc/$c/cmdline" 2>/dev/null || true)"
      case "$child" in *supervisor.sh*) echo "$p"; break ;; esac
    done
  done
}
supervisor_running() { [ -n "$(supervisor_pids)" ]; }
watchdog_running()   { ! flock -n "$RUN/watchdog.lock" true 2>/dev/null; }

relayer_pids() { pids_here 'dist/relayer/index\.js'; }
launcher_pids() { pids_here 'run/launch-relayer\.mjs'; }
tunnel_pids() { pids_here 'cloudflared tunnel'; }
