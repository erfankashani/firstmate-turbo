#!/usr/bin/env bash
# fm-retro.sh - the retro's deterministic half: the gate that says when a retro
# is due, the digest the retro scout reads, and the record of completed retros.
#
# Usage:
#   fm-retro.sh tick [--explain] [--dry-run]
#   fm-retro.sh digest [--since <time>] [--weekly]
#   fm-retro.sh complete <daily|weekly> [<period>]
#   fm-retro.sh --help
#
# .agents/skills/retro/SKILL.md owns how firstmate dispatches the retro and how
# the scout reads this output; docs/configuration.md ("Retro") owns its settings,
# which live in config/schedules/retro because the retro is a scheduled job
# (bin/fm-schedule.sh runs `fm-retro.sh tick --explain` when it is due).
#
# tick     Run by the shared scheduler. Exits silently unless every gate holds, then
#          posts one `fm-inbox.sh note` naming the retro skill (daily, plus the
#          weekly recap on the configured weekly day) and records it in
#          state/retro.posted so it never posts twice for a period. Gates, in
#          order: config/schedules/retro exists and is not enabled=no (absent = off); no
#          retro posted or done for today; no main-session chat activity for
#          quiet_minutes (default 15, 0 disables; measured from the last real message
#          in main's Claude session log, skipping headless sdk-cli logs - the
#          one harness whose activity this can see); both Claude
#          usage windows five_hour and seven_day at or under max_used_percent, read
#          through `fm-usage-warner.sh read` (the one quota-axi reader), where an
#          unreadable quota means do not run. Workers never gate the retro, live
#          or idle: the digest reviews only work that has settled. A launchd
#          StartInterval job fires once on wake after sleep, so the first tick
#          after the laptop opens is the one that tries. --explain prints the
#          decision and reason; --dry-run decides without posting or recording.
#          A missed day needs no catch-up logic: the next retro's digest window
#          starts at the watermark.
# digest   Print the retro digest (bin/fm-retro-digest.py) for the window since
#          <time>: an epoch, an age such as 36h or 7d, or a YYYY-MM-DD day. With
#          no --since the window starts at the last completed daily retro (the
#          watermark), else 24 hours ago; --weekly starts it 7 days ago instead.
#          Only tasks that settled in the window are reviewed (newest status line is
#          done, failed, ready or cancelled, else the backlog's done date); a task
#          still being worked on waits for the first retro after it settles.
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
# A launchd-style PATH lacks the user tool directories quota-axi needs.
PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
CONFIG=${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/schedules/retro
DONE_LOG=$STATE/retro.done
POSTED_LOG=$STATE/retro.posted
# shellcheck source=bin/fm-short-memory-lib.sh
. "$SCRIPT_DIR/fm-short-memory-lib.sh"

# Epoch of the last completed daily retro, or empty.
watermark() { awk '$1 == "daily" { at = $3 } END { if (at) print at }' "$DONE_LOG" 2>/dev/null || true; }

# config_value <key> <default>: the last "key=value" line of config/schedules/retro.
config_value() {
  local v
  v=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONFIG" | sed 's/[[:space:]]*$//' | tail -n 1)
  printf '%s' "${v:-$2}"
}

logged() { grep -qs "^$1 $2 " "$POSTED_LOG" "$DONE_LOG"; }

# Minutes since the last real message in main's Claude session log, or empty when
# there is none. Main's log is the newest one not written by a headless (sdk-cli)
# session; a log with no real message falls back to its own mtime.
chat_idle_minutes() {
  local dir f log='' at
  dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$(cd "$FM_HOME" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
  # shellcheck disable=SC2012 # session logs are plain uuid names; newest by mtime
  while IFS= read -r f; do
    [ -n "$log" ] || log=$f
    [ "$(jq -r 'select(.entrypoint != null) | .entrypoint' "$f" 2>/dev/null | head -n 1)" != sdk-cli ] || continue
    log=$f
    break
  done < <(ls -t "$dir"/*.jsonl 2>/dev/null)
  [ -n "$log" ] || return 0
  at=$(fm_short_memory_last_real_message "$log")
  echo $(( ($(date +%s) - ${at:-$(stat -c %Y "$log" 2>/dev/null || stat -f %m "$log")}) / 60 ))
}

cmd_tick() {
  local explain=0 dry=0 today week weekly_day quiet_min max_pct idle usage w5 w7 text
  while [ $# -gt 0 ]; do
    case "$1" in
      --explain) explain=1 ;;
      --dry-run) dry=1 ;;
      *) die "unknown option: $1" ;;
    esac
    shift
  done
  skip() { [ "$explain" = 0 ] || echo "decision: skip - $1"; exit 0; }
  [ -f "$CONFIG" ] || skip "off: no config/schedules/retro"
  [ "$(config_value enabled yes)" = yes ] || skip "off: enabled=no in config/schedules/retro"
  quiet_min=$(config_value quiet_minutes 15)
  max_pct=$(config_value max_used_percent 80)
  weekly_day=$(config_value weekly_day Mon)
  case "$quiet_min$max_pct" in *[!0-9]*|'') die "config/schedules/retro: quiet_minutes and max_used_percent must be whole numbers" ;; esac
  today=$(date +%Y-%m-%d)
  week=$(date +%G-W%V)
  logged daily "$today" && skip "a daily retro is already posted or done for $today"
  idle=$(chat_idle_minutes)
  [ -z "$idle" ] || [ "$idle" -ge "$quiet_min" ] || [ "$quiet_min" = 0 ] || skip "busy: main session active $idle min ago (quiet needs $quiet_min)"
  usage=$(bash "$SCRIPT_DIR/fm-usage-warner.sh" read 2>&1) || skip "quota unreadable: $usage"
  w5=$(printf '%s\n' "$usage" | awk -F'\t' '$1 == "five_hour" { print $2 }')
  w7=$(printf '%s\n' "$usage" | awk -F'\t' '$1 == "seven_day" { print $2 }')
  [ -n "$w5" ] && [ -n "$w7" ] || skip "quota unreadable: no five_hour and seven_day window in the read"
  awk -v a="$w5" -v b="$w7" -v m="$max_pct" 'BEGIN { exit !(a <= m && b <= m) }' ||
    skip "usage over $max_pct%: five_hour $w5%, seven_day $w7%"
  text="Retro due: load the retro skill and dispatch the daily retro for $today (window since the last completed retro)."
  if [ "$(LC_ALL=C date +%a)" = "$weekly_day" ] && ! logged weekly "$week"; then
    text="$text Also dispatch the weekly recap for $week."
  else
    week=
  fi
  if [ "$dry" = 1 ]; then
    [ "$explain" = 0 ] || echo "decision: post (dry run, nothing posted) - quiet, five_hour $w5%, seven_day $w7% - $text"
    exit 0
  fi
  bash "$SCRIPT_DIR/fm-inbox.sh" note --request-id "retro-$today" -- "$text" >/dev/null
  mkdir -p "$STATE"
  printf 'daily %s %s\n' "$today" "$(date +%s)" >> "$POSTED_LOG"
  [ -z "$week" ] || printf 'weekly %s %s\n' "$week" "$(date +%s)" >> "$POSTED_LOG"
  [ "$explain" = 0 ] || echo "decision: post - quiet, five_hour $w5%, seven_day $w7% - $text"
}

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
  tick) shift; cmd_tick "$@" ;;
  digest) shift; cmd_digest "$@" ;;
  complete) shift; cmd_complete "$@" ;;
  -h|--help) usage ;;
  *) die "usage: fm-retro.sh <tick|digest|complete> ..." ;;
esac
