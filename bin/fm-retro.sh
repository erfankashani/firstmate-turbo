#!/usr/bin/env bash
# fm-retro.sh - the retro's deterministic half: the gate that says when a retro
# is due, the digest the retro scout reads, and the record of completed retros.
#
# Usage:
#   fm-retro.sh tick [--explain] [--dry-run]
#   fm-retro.sh digest [--since <time>] [--weekly]
#   fm-retro.sh complete <daily|weekly> [<period>]
#   fm-retro.sh install-launchd | uninstall-launchd
#   fm-retro.sh --help
#
# .agents/skills/retro/SKILL.md owns how firstmate dispatches the retro and how
# the scout reads this output; docs/configuration.md ("Retro") owns config/retro.
#
# tick     Run hourly by launchd. Exits silently unless every gate holds, then
#          posts one `fm-inbox.sh note` naming the retro skill (daily, plus the
#          weekly recap on the configured weekly day) and records it in
#          state/retro.posted so it never posts twice for a period. Gates, in
#          order: config/retro exists (absent = off); no retro posted or done
#          for today; quiet - no worker agent of this home working right now
#          (fm-crew-state.sh says working; an exited, idle, paused or done lane
#          is not busy, secondmates are excluded) and no main-session chat activity
#          for quiet_minutes (read from the Claude session log of this home,
#          the one harness whose activity this can see); both Claude usage
#          windows five_hour and seven_day at or under max_used_percent, read
#          through `fm-usage-warner.sh read` (the one quota-axi reader), where
#          an unreadable quota means do not run. A lane fm-crew-state.sh cannot
#          read (for example herdr is not on PATH) counts as not busy only when
#          its latest status is a declared paused, done, blocked, needs-decision
#          or failed; otherwise the tick skips with "cannot determine liveness"
#          rather than guessing. FM_CREW_STATE_CMD replaces fm-crew-state.sh
#          (tests only). --explain prints the decision
#          and reason; --dry-run decides without posting or recording.
#          A missed day needs no catch-up logic: the next retro's digest window
#          starts at the watermark.
# digest   Print the retro digest (bin/fm-retro-digest.py) for the window since
#          <time>: an epoch, an age such as 36h or 7d, or a YYYY-MM-DD day. With
#          no --since the window starts at the last completed daily retro (the
#          watermark), else 24 hours ago; --weekly starts it 7 days ago instead.
#          It reads only this home's own records and the session logs.
# install-launchd    Render docs/examples/retro-launchd.plist for this FM_HOME and
#          code root into ~/Library/LaunchAgents (FM_LAUNCHD_DIR overrides) and
#          load it with launchctl: an hourly tick. macOS only. uninstall-launchd
#          unloads and removes it. Neither is run by anything else.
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
# A launchd-style PATH lacks the user tool directories that lane state reads need.
PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
CONFIG=${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/retro
DONE_LOG=$STATE/retro.done
POSTED_LOG=$STATE/retro.posted

# Epoch of the last completed daily retro, or empty.
watermark() { awk '$1 == "daily" { at = $3 } END { if (at) print at }' "$DONE_LOG" 2>/dev/null || true; }

# config_value <key> <default>: the last "key=value" line of config/retro.
config_value() {
  local v
  v=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONFIG" | sed 's/[[:space:]]*$//' | tail -n 1)
  printf '%s' "${v:-$2}"
}

logged() { grep -qs "^$1 $2 " "$POSTED_LOG" "$DONE_LOG"; }

# Prints "busy <id>" for a lane whose agent is working now (fm-crew-state.sh, the
# busy owner) and "unsure <id> <detail>" for an unreadable lane whose latest
# status is not a declared wait or finish. Idle, exited, paused, done and other
# non-working lanes print nothing.
lane_liveness() {
  local meta id out verb detail
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=$(basename "$meta" .meta)
    grep -qx 'kind=secondmate' "$meta" && continue
    out=$(bash "${FM_CREW_STATE_CMD:-$SCRIPT_DIR/fm-crew-state.sh}" "$id" 2>/dev/null) || out='state: unknown'
    case "$out" in
      'state: working'*) echo "busy $id" ;;
      'state: unknown'*)
        verb=$(grep -E '^[a-z][a-z-]*( \[|:)' "$STATE/$id.status" 2>/dev/null | tail -n 1 | awk '{ sub(/[:[].*/, "", $1); print $1 }')
        case "$verb" in paused|done|blocked|needs-decision|failed) continue ;; esac
        detail=$(printf '%s' "$out" | awk -F ' · ' '{ print $3 }')
        echo "unsure $id ${detail:-no detail}" ;;
    esac
  done
}

# Minutes since the newest Claude session log of this home, or empty when none.
chat_idle_minutes() {
  local dir newest
  dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$(cd "$FM_HOME" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
  # shellcheck disable=SC2012 # session logs are plain uuid names; newest by mtime
  newest=$(ls -t "$dir"/*.jsonl 2>/dev/null | head -n 1)
  [ -n "$newest" ] || return 0
  echo $(( ($(date +%s) - $(stat -f %m "$newest" 2>/dev/null || stat -c %Y "$newest")) / 60 ))
}

cmd_tick() {
  local explain=0 dry=0 today week weekly_day quiet_min max_pct live busy unsure idle usage w5 w7 text
  while [ $# -gt 0 ]; do
    case "$1" in
      --explain) explain=1 ;;
      --dry-run) dry=1 ;;
      *) die "unknown option: $1" ;;
    esac
    shift
  done
  skip() { [ "$explain" = 0 ] || echo "decision: skip - $1"; exit 0; }
  [ -f "$CONFIG" ] || skip "off: no config/retro"
  quiet_min=$(config_value quiet_minutes 60)
  max_pct=$(config_value max_used_percent 80)
  weekly_day=$(config_value weekly_day Mon)
  case "$quiet_min$max_pct" in *[!0-9]*|'') die "config/retro: quiet_minutes and max_used_percent must be whole numbers" ;; esac
  today=$(date +%Y-%m-%d)
  week=$(date +%G-W%V)
  logged daily "$today" && skip "a daily retro is already posted or done for $today"
  live=$(lane_liveness)
  busy=$(printf '%s\n' "$live" | sed -n 's/^busy //p' | tr '\n' ' ')
  [ -z "$busy" ] || skip "busy: workers working now: $busy"
  unsure=$(printf '%s\n' "$live" | sed -n 's/^unsure //p' | tr '\n' ';')
  [ -z "$unsure" ] || skip "cannot determine liveness: $unsure"
  idle=$(chat_idle_minutes)
  [ -z "$idle" ] || [ "$idle" -ge "$quiet_min" ] || skip "busy: main session active $idle min ago (quiet needs $quiet_min)"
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

launchd_label() { echo "com.firstmate.retro.$(printf '%s' "$FM_HOME" | cksum | cut -d' ' -f1)"; }
launchd_file() { echo "${FM_LAUNCHD_DIR:-$HOME/Library/LaunchAgents}/$(launchd_label).plist"; }

cmd_install_launchd() {
  local code_root file
  [ "$(uname)" = Darwin ] || die "launchd is macOS only"
  [ -f "$CONFIG" ] || die "create config/retro first (docs/configuration.md \"Retro\"); the tick is a no-op without it"
  code_root=$(cd "$SCRIPT_DIR/.." && pwd -P)
  file=$(launchd_file)
  mkdir -p "$(dirname "$file")"
  sed -e "s|@LABEL@|$(launchd_label)|" -e "s|@CODE_ROOT@|$code_root|" -e "s|@FM_HOME@|$FM_HOME|g" -e "s|@PATH@|$PATH|" \
    "$code_root/docs/examples/retro-launchd.plist" > "$file"
  launchctl bootout "gui/$(id -u)/$(launchd_label)" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$file" || die "launchctl could not load $file"
  echo "installed: $file"
}

cmd_uninstall_launchd() {
  local file
  file=$(launchd_file)
  launchctl bootout "gui/$(id -u)/$(launchd_label)" 2>/dev/null || true
  rm -f "$file"
  echo "uninstalled: $file"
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
  install-launchd) cmd_install_launchd ;;
  uninstall-launchd) cmd_uninstall_launchd ;;
  digest) shift; cmd_digest "$@" ;;
  complete) shift; cmd_complete "$@" ;;
  -h|--help) usage ;;
  *) die "usage: fm-retro.sh <tick|digest|complete|install-launchd|uninstall-launchd> ..." ;;
esac
