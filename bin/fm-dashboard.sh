#!/usr/bin/env bash
# fm-dashboard.sh - start, check or stop the read-only local web dashboard.
#
# Usage: fm-dashboard.sh [start] [--no-open]   start if not running, open, print URL
#        fm-dashboard.sh status                exit 0 when running, else 1
#        fm-dashboard.sh stop                  stop this home's server
#
# The server (bin/fm-dashboard.py, which owns what it shows) binds 127.0.0.1 on
# port 8770, or FM_DASHBOARD_PORT, and serves the home in FM_HOME. It writes
# nothing into any home; its error log is ${TMPDIR:-/tmp}/fm-dashboard-<port>.log.
set -eu

die() { echo "fm-dashboard: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

FM_ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=bin/fm-win-env.sh
[ ! -f "$FM_ROOT/bin/fm-win-env.sh" ] || . "$FM_ROOT/bin/fm-win-env.sh"
FM_HOME=${FM_HOME:-$FM_ROOT}
FM_HOME=$(CDPATH='' cd -- "$FM_HOME" && pwd -P) || die "FM_HOME is not a directory: $FM_HOME"
export FM_HOME
IS_WIN=0
case "${OSTYPE:-$(uname -s 2>/dev/null || true)}" in
  msys*|cygwin*|win32*|MINGW*|MSYS*|CYGWIN*) IS_WIN=1 ;;
esac
normalize_home() {
  local p=$1
  if [ "$IS_WIN" = 1 ] && command -v cygpath >/dev/null 2>&1; then
    p=$(cygpath -u "$p" 2>/dev/null || printf '%s' "$p")
    p=${p,,}
  fi
  printf '%s' "${p%/}"
}
port=${FM_DASHBOARD_PORT:-8770}
case "$port" in ''|*[!0-9]*) die "FM_DASHBOARD_PORT must be a number: '$port'" ;; esac
url=http://127.0.0.1:$port/
log=${TMPDIR:-/tmp}
log=${log%/}/fm-dashboard-$port.log

cmd=start open=1
for arg in "$@"; do
  case "$arg" in
    start|status|stop) cmd=$arg ;;
    --no-open) open=0 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

# Set pid and home from a dashboard answering on the port; fail otherwise.
ping_server() {
  local app reply
  reply=$(curl -fsS --noproxy '*' --max-time 3 "${url}api/ping" 2>/dev/null) || return 1
  read -r app pid home <<<"$reply"
  [ "$app" = firstmate-dashboard ]
}

require_own_home() {
  [ "$(normalize_home "$home")" = "$(normalize_home "$FM_HOME")" ] ||
    die "port $port serves another home ($home); use that FM_HOME, or set FM_DASHBOARD_PORT"
}

case "$cmd" in
  status)
    ping_server || { echo "not running (port $port)"; exit 1; }
    echo "running: $url (pid $pid, home $home)"
    ;;
  stop)
    ping_server || { echo "not running (port $port)"; exit 0; }
    require_own_home
    if ! kill "$pid" 2>/dev/null && [ "$IS_WIN" = 1 ]; then
      taskkill //PID "$pid" //F >/dev/null 2>&1 || true
    fi
    for _ in $(seq 50); do
      ping_server || { echo "stopped (pid $pid)"; exit 0; }
      sleep 0.1
    done
    die "pid $pid did not stop"
    ;;
  start)
    if ping_server; then
      require_own_home
    else
      py=""
      for cand in python3 python "${USERPROFILE:-$HOME}/AppData/Local/miniconda3/python.exe"; do
        resolved=$(command -v "$cand" 2>/dev/null || { [ -x "$cand" ] && printf '%s' "$cand"; } || true)
        if [ -n "$resolved" ] && "$resolved" -c 'import sys' >/dev/null 2>&1; then
          py=$resolved
          break
        fi
      done
      [ -n "$py" ] || die "working python3 or python is required"
      if [ "$IS_WIN" = 1 ]; then
        script_win=$(cygpath -w "$FM_ROOT/bin/fm-dashboard.py" 2>/dev/null || printf '%s' "$FM_ROOT/bin/fm-dashboard.py")
        log_win=$(cygpath -w "$log" 2>/dev/null || printf '%s' "$log")
        "$py" -c '
import subprocess, sys
py, script, port, log_path = sys.argv[1:5]
flags = subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP
breakaway = getattr(subprocess, "CREATE_BREAKAWAY_FROM_JOB", 0x01000000)
with open(log_path, "ab") as logf:
    try:
        subprocess.Popen([py, script, "--port", port], stdin=subprocess.DEVNULL, stdout=logf, stderr=logf, close_fds=True, creationflags=flags | breakaway)
    except OSError:
        subprocess.Popen([py, script, "--port", port], stdin=subprocess.DEVNULL, stdout=logf, stderr=logf, close_fds=True, creationflags=flags)
' "$py" "$script_win" "$port" "$log_win"
        waited=0
        until ping_server; do
          waited=$((waited + 1))
          [ "$waited" -lt 50 ] || die "server did not start on port $port: $(tail -n 1 "$log" 2>/dev/null || true)"
          sleep 0.1
        done
      else
        nohup "$py" "$FM_ROOT/bin/fm-dashboard.py" --port "$port" --detach >"$log" 2>&1 </dev/null &
        child=$!
        until ping_server; do
          kill -0 "$child" 2>/dev/null || die "server did not start on port $port: $(tail -n 1 "$log")"
          sleep 0.1
        done
      fi
      require_own_home
    fi
    if [ "$open" = 1 ]; then
      opener=$(command -v open || command -v xdg-open || true)
      if [ -n "$opener" ]; then
        "$opener" "$url" >/dev/null 2>&1 || true
      elif [ "$IS_WIN" = 1 ]; then
        cmd.exe //c start "" "$url" >/dev/null 2>&1 || true
      fi
    fi
    echo "$url"
    ;;
esac
