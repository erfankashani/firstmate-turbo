#!/usr/bin/env bash
# fm-retro.sh - the retro's deterministic half: the digest the retro scout reads
# and the record of completed retros.
#
# Usage:
#   fm-retro.sh digest [--since <time>] [--weekly]
#   fm-retro.sh complete <daily|weekly> [<period>]
#   fm-retro.sh --help
#
# .agents/skills/retro/SKILL.md owns how firstmate dispatches the retro and how
# the scout reads this output; docs/configuration.md ("Retro") owns config/retro.
#
# digest   Print the retro digest (bin/fm-retro-digest.py) for the window since
#          <time>: an epoch, an age such as 36h or 7d, or a YYYY-MM-DD day. With
#          no --since the window starts at the last completed daily retro (the
#          watermark), else 24 hours ago; --weekly starts it 7 days ago instead.
#          It reads only this home's own records and the session logs.
# complete Record that a retro finished: appends "<kind> <period> <epoch>" to
#          state/retro.done. <period> defaults to today's date (daily) or this
#          ISO week (weekly). Only a completed daily moves the watermark, so a
#          missed day is covered by the next retro's longer window.
set -eu

die() { echo "fm-retro: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "${FM_HOME:-}" ] || { case "${1:-}" in -h|--help) ;; *) die "set FM_HOME" ;; esac; }
STATE=${FM_STATE_OVERRIDE:-${FM_HOME:-}/state}
DONE_LOG=$STATE/retro.done

# Epoch of the last completed daily retro, or empty.
watermark() { awk '$1 == "daily" { at = $3 } END { if (at) print at }' "$DONE_LOG" 2>/dev/null || true; }

cmd_digest() {
  local since='' weekly=0 mark
  while [ $# -gt 0 ]; do
    case "$1" in
      --since) [ $# -ge 2 ] || die "--since needs a value"; since=$2; shift 2 ;;
      --weekly) weekly=1; shift ;;
      *) die "unknown option: $1" ;;
    esac
  done
  if [ -z "$since" ]; then
    mark=$(watermark)
    if [ "$weekly" = 1 ]; then since=7d; else since=${mark:-24h}; fi
  fi
  exec python3 "$SCRIPT_DIR/fm-retro-digest.py" --since "$since"
}

cmd_complete() {
  local kind=${1:-} period=${2:-}
  case "$kind" in
    daily) : "${period:=$(date +%Y-%m-%d)}" ;;
    weekly) : "${period:=$(date +%G-W%V)}" ;;
    *) die "usage: fm-retro.sh complete <daily|weekly> [<period>]" ;;
  esac
  mkdir -p "$STATE"
  printf '%s %s %s\n' "$kind" "$period" "$(date +%s)" >> "$DONE_LOG"
  echo "recorded: $kind $period"
}

case "${1:-}" in
  digest) shift; cmd_digest "$@" ;;
  complete) shift; cmd_complete "$@" ;;
  -h|--help) usage ;;
  *) die "usage: fm-retro.sh <digest|complete> ..." ;;
esac
