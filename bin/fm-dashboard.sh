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
# It answers only Host 127.0.0.1:<port> or localhost:<port>, plus any exact Host
# values in FM_DASHBOARD_ALLOW_HOSTS (comma separated), for a proxy such as
# `tailscale serve`. Read at server start, so stop and start to change it.
set -eu

die() { echo "fm-dashboard: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

FM_ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
FM_HOME=${FM_HOME:-$FM_ROOT}
FM_HOME=$(CDPATH='' cd -- "$FM_HOME" && pwd -P) || die "FM_HOME is not a directory: $FM_HOME"
export FM_HOME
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
  [ "$home" = "$FM_HOME" ] ||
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
    kill "$pid"
    for _ in $(seq 50); do
      kill -0 "$pid" 2>/dev/null || { echo "stopped (pid $pid)"; exit 0; }
      sleep 0.1
    done
    die "pid $pid did not stop"
    ;;
  start)
    if ping_server; then
      require_own_home
    else
      command -v python3 >/dev/null || die "python3 is required"
      nohup python3 "$FM_ROOT/bin/fm-dashboard.py" --port "$port" --detach >"$log" 2>&1 </dev/null &
      child=$!
      until ping_server; do
        kill -0 "$child" 2>/dev/null || die "server did not start on port $port: $(tail -n 1 "$log")"
        sleep 0.1
      done
      require_own_home
    fi
    if [ "$open" = 1 ]; then
      opener=$(command -v open || command -v xdg-open || true)
      [ -z "$opener" ] || "$opener" "$url" >/dev/null 2>&1 || true
    fi
    echo "$url"
    ;;
esac
