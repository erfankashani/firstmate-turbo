#!/usr/bin/env bash
# fm-short-memory.sh - replace a long, idle Claude primary conversation with a
# fresh one (config/short-memory, fresh=on).
# docs/configuration.md "Short memory" owns the gate and the contract.
#
# Usage:
#   fm-short-memory.sh reset        ask main for a handoff note, record the open
#                                   items, and send /clear; the supervision host
#                                   starts this once the idle and size
#                                   thresholds are reached
#   fm-short-memory.sh reset-now    the same at once, ignoring both thresholds
#   fm-short-memory.sh handoff      print the HANDOFF section and check the open
#                                   items; session start runs this after /clear
#
# Both reset forms refuse while the captain is away, and stop without clearing
# when main is busy, its composer holds text, the captain speaks during the
# handoff, or no note is written. $STATE/.short-memory.log records every outcome.
# Test-only settings: FM_SHORT_MEMORY_POLL, FM_SHORT_MEMORY_FREE_WAIT,
# FM_SHORT_MEMORY_NOTE_WAIT, FM_SHORT_MEMORY_START_WAIT (seconds).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-win-env.sh
[ ! -f "$SCRIPT_DIR/fm-win-env.sh" ] || . "$SCRIPT_DIR/fm-win-env.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-short-memory-lib.sh
. "$SCRIPT_DIR/fm-short-memory-lib.sh"

POLL=${FM_SHORT_MEMORY_POLL:-2}
NOTE=$STATE/.short-memory-handoff.md
BEFORE=$STATE/.short-memory-open-before
PENDING=$STATE/.short-memory-pending
HANDOFF_TURN=$STATE/.short-memory-handoff-turn
SESSION_RECORD=$STATE/.short-memory-session
DONE=$STATE/.short-memory-done
LOCK=$STATE/.short-memory-reset.lock

stop() {  # <why>
  fm_short_memory_log "reset-stopped"$'\t'"$1"
  printf 'short-memory: not cleared: %s\n' "$1" >&2
  exit 1
}

session_field() {  # <name>
  sed -n "s/^$1=//p" "$SESSION_RECORD" 2>/dev/null | head -n 1
}

# Wait up to <seconds> for the primary to be free on two looks in a row, and,
# when <file> is named, for that file to hold something.
wait_free() {  # <seconds> [file]
  local end=$((SECONDS + $1)) seen=0
  while :; do
    if { [ -z "${2:-}" ] || [ -s "$2" ]; } && fm_short_memory_primary_free "$BACKEND" "$TARGET"; then
      seen=$((seen + 1))
      [ "$seen" -lt 2 ] || return 0
    else
      seen=0
    fi
    # One good read always gets its confirming read, even past the deadline.
    [ "$seen" -gt 0 ] || [ "$SECONDS" -lt "$end" ] || return 1
    sleep "$POLL"
  done
}

submit() {  # <text>
  [ "$(fm_backend_send_text_submit "$BACKEND" "$TARGET" "$1" 3 0.4 0.4 2>/dev/null)" = empty ]
}

# shellcheck disable=SC2016 # jq variables
captain_spoke_since() {  # <epoch>
  fm_short_memory_mirror_has '.tag == "captain" and .epoch >= $since' --argjson since "$1"
}

reset_session() {
  local body line started tmux_env i=0
  fm_short_memory_config "$CONFIG" && [ "$FM_SHORT_MEMORY_FRESH" = on ] \
    || stop "config/short-memory does not have fresh sessions on"
  ! fm_afk_contract_away_present "$STATE" && [ ! -e "$STATE/.afk" ] || stop "the captain is away"
  BACKEND=$(session_field backend)
  TARGET=$(session_field target)
  [ -n "$BACKEND" ] && [ -n "$TARGET" ] || stop "no main session is recorded yet"
  tmux_env=$(session_field tmux)
  [ -z "$tmux_env" ] || export TMUX="$tmux_env"
  fm_lock_try_acquire "$LOCK" || stop "a reset is already running"
  trap 'rm -f "$HANDOFF_TURN"; fm_lock_release "$LOCK"' EXIT

  wait_free "${FM_SHORT_MEMORY_FREE_WAIT:-60}" || stop "main is busy or its composer is not empty"
  rm -f "$NOTE" "$PENDING"
  body="This conversation is about to be cleared to keep main's history short (config/short-memory). Do only this, then reply exactly: handoff written
1. Anything that exists only in this conversation and must survive - a promise to the captain, an unanswered question to the captain, a captain instruction or ruling not yet recorded - goes into its durable record now (backlog item or captain hold).
2. Write a handoff note of at most 40 lines to $NOTE: what is under way, what you were about to do, and what the captain is waiting on. Add one line starting 'PROMISE: ' for each promise you made that is still open. Do not copy what the session-start digest already prints.
The next session starts from the session-start digest plus this note, and checks current state before acting on the note."
  fm_operational_record_write "$STATE" watcher "$body" line || stop "the handoff request could not be recorded"
  started=$(date +%s)
  : > "$HANDOFF_TURN"
  submit "$line" || stop "the handoff request was not submitted"
  wait_free "${FM_SHORT_MEMORY_NOTE_WAIT:-600}" "$NOTE" || stop "no handoff note was written in time"
  ! captain_spoke_since "$started" || stop "the captain spoke during the handoff"

  fm_short_memory_open_items > "$BEFORE" || stop "the open items could not be recorded"
  printf '%s\n' "$(session_field transcript)" > "$PENDING" || stop "the handoff could not be recorded"
  if ! submit /clear; then
    rm -f "$PENDING"
    stop "/clear was not submitted"
  fi
  cp "$PENDING" "$DONE" 2>/dev/null || true
  rm -f "$HANDOFF_TURN"
  fm_short_memory_log "reset"$'\t'"cleared with $(wc -l < "$BEFORE" | tr -d ' ') open item(s) recorded"
  while [ -e "$PENDING" ] && [ "$i" -lt "${FM_SHORT_MEMORY_START_WAIT:-90}" ]; do
    sleep 1
    i=$((i + 1))
  done
  [ ! -e "$PENDING" ] || fm_short_memory_log "reset-unconfirmed"$'\t'"the new session has not read the handoff yet"
}

handoff() {
  local now lost check
  [ -f "$PENDING" ] || return 0
  now=$(fm_short_memory_open_items)
  lost=$(LC_ALL=C comm -23 "$BEFORE" <(printf '%s\n' "$now") 2>/dev/null)
  if [ -z "$lost" ]; then
    check='Open-items check: all of them are still recorded.'
    fm_short_memory_log "open-items"$'\t'"match"
  else
    check="Open-items check: NOT STILL RECORDED - verify each and tell the captain what still needs them:"$'\n'"$lost"
    fm_short_memory_log "open-items"$'\t'"lost: $(printf '%s' "$lost" | tr '\t\n' ' ;')"
  fi
  # The check leads: a long start digest reaches the model as its head only.
  cat <<EOF
The previous conversation was cleared after an idle period (config/short-memory).
Check current state (the drain, task state, the backlog) before acting on anything below.

$check

Its handoff note:
$(head -n 60 "$NOTE" 2>/dev/null)

Recent dialog, oldest first:
$(jq -Rr 'fromjson? | "[\(.tag)] \(.text)"' "$STATE/.host-mirror.jsonl" 2>/dev/null | tail -n 40 | tail -c 20000)

Full earlier transcript: $(cat "$PENDING")

Open items recorded before the clear:
$(cat "$BEFORE" 2>/dev/null)
EOF
  rm -f "$PENDING"
}

agy_discover_pane() {  # prints "<pane_id>\t<agent_status>" for live agy primary in FM_HOME
  local home_norm agents_json
  command -v herdr >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
  home_norm=$(cd "$FM_HOME" 2>/dev/null && (pwd -W 2>/dev/null || pwd -P)) || return 1
  home_norm=$(printf '%s' "$home_norm" | tr '\\' '/' | sed 's:/*$::' | tr '[:upper:]' '[:lower:]')
  agents_json=$(herdr agent list 2>/dev/null || true)
  [ -n "$agents_json" ] || return 1
  printf '%s' "$agents_json" | jq -r --arg h "$home_norm" '
    (.result.agents // [])[]
    | select(.agent == "agy")
    | (.cwd // "" | split("\\") | join("/") | sub("/+$"; "") | ascii_downcase) as $c
    | select($c == $h)
    | "\(.pane_id)\t\(.agent_status // "unknown")"' 2>/dev/null | tr -d '\r' | head -n 1
}

agy_pane_status() {  # <pane_id>
  herdr agent list 2>/dev/null | jq -r --arg p "$1" '
    (.result.agents // [])[] | select(.pane_id == $p) | (.agent_status // "unknown")' 2>/dev/null | tr -d '\r' | head -n 1
}

reset_agy_session() {  # <pane_id> <transcript>
  local pane=$1 transcript=$2 body end seen=0 st
  fm_short_memory_config "$CONFIG" && [ "$FM_SHORT_MEMORY_FRESH" = on ] \
    || stop "config/short-memory does not have fresh sessions on"
  ! fm_afk_contract_away_present "$STATE" && [ ! -e "$STATE/.afk" ] || stop "the captain is away"
  fm_lock_try_acquire "$LOCK" || stop "a reset is already running"
  trap 'rm -f "$HANDOFF_TURN"; fm_lock_release "$LOCK"' EXIT

  st=$(agy_pane_status "$pane")
  [ "$st" != working ] || stop "agy primary pane $pane is busy"
  rm -f "$NOTE" "$PENDING"
  body="This conversation is about to be cleared to keep main's history short (config/short-memory). Do only this, then reply exactly: handoff written. 1) Record any unfiled promises or captain rulings in data/backlog.md. 2) Write a handoff note of at most 40 lines to $NOTE with what is under way, what you were about to do, and what the captain is waiting on (prefix open promises with 'PROMISE: ')."
  : > "$HANDOFF_TURN"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' herdr pane run "$pane" "$body" >/dev/null 2>&1 || stop "handoff prompt failed on pane $pane"
  end=$((SECONDS + ${FM_SHORT_MEMORY_NOTE_WAIT:-600}))
  while :; do
    st=$(agy_pane_status "$pane")
    if [ -s "$NOTE" ] && [ "$st" != working ]; then
      seen=$((seen + 1))
      [ "$seen" -lt 2 ] || break
    else
      seen=0
    fi
    [ "$SECONDS" -lt "$end" ] || stop "no handoff note was written in time on pane $pane"
    sleep "$POLL"
  done
  fm_short_memory_open_items > "$BEFORE" || stop "the open items could not be recorded"
  printf '%s\n' "$transcript" > "$PENDING" || stop "the handoff could not be recorded"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' herdr pane run "$pane" "/clear" >/dev/null 2>&1 || { rm -f "$PENDING"; stop "/clear failed on pane $pane"; }
  cp "$PENDING" "$DONE" 2>/dev/null || true
  rm -f "$HANDOFF_TURN"
  fm_short_memory_log "reset-agy"$'\t'"cleared pane=$pane with $(wc -l < "$BEFORE" | tr -d ' ') open item(s) recorded"
}

cmd_tick() {
  local explain=0 dry=0 info pane status transcript tokens last_at now_s idle
  while [ $# -gt 0 ]; do
    case "$1" in
      --explain) explain=1 ;;
      --dry-run) dry=1 ;;
      *) echo "usage: fm-short-memory.sh tick [--explain] [--dry-run]" >&2; exit 2 ;;
    esac
    shift
  done
  noop() { [ "$explain" = 0 ] || echo "decision: noop - $1"; exit 0; }
  fm_short_memory_config "$CONFIG" && [ "$FM_SHORT_MEMORY_FRESH" = on ] || noop "off: config/short-memory fresh is not on"
  ! fm_afk_contract_away_present "$STATE" && [ ! -e "$STATE/.afk" ] || noop "captain is away"
  info=$(agy_discover_pane || true)
  [ -n "$info" ] || noop "no live agy primary pane in $FM_HOME"
  pane=${info%%$'\t'*}
  status=${info#*$'\t'}
  [ "$status" != working ] || noop "agy primary pane $pane is currently working"
  transcript=$(fm_short_memory_agy_transcript || true)
  [ -n "$transcript" ] && [ -r "$transcript" ] || noop "no readable agy transcript"
  [ "$(cat "$DONE" 2>/dev/null || true)" != "$transcript" ] || noop "transcript already cleared"
  tokens=$(fm_short_memory_agy_context_tokens "$transcript")
  case "$tokens" in ''|*[!0-9]*) noop "context token count unreadable" ;; esac
  [ "$tokens" -ge "$FM_SHORT_MEMORY_MIN" ] || noop "context $tokens < min $FM_SHORT_MEMORY_MIN tokens"
  last_at=$(fm_short_memory_agy_last_real_message "$transcript")
  case "$last_at" in ''|*[!0-9]*) noop "last activity time unreadable" ;; esac
  now_s=$(date +%s)
  idle=$((now_s - last_at))
  [ "$idle" -ge "$FM_SHORT_MEMORY_IDLE" ] || noop "idle ${idle}s < threshold ${FM_SHORT_MEMORY_IDLE}s (context $tokens tokens)"
  [ "$idle" -lt "$FM_SHORT_MEMORY_CACHE_TTL" ] || noop "cache expired (idle ${idle}s >= ttl ${FM_SHORT_MEMORY_CACHE_TTL}s); leaving cold session alone"
  if [ "$dry" = 1 ]; then
    [ "$explain" = 0 ] || echo "decision: reset (dry run) - pane=$pane tokens=$tokens idle=${idle}s"
    exit 0
  fi
  reset_agy_session "$pane" "$transcript"
  [ "$explain" = 0 ] || echo "decision: reset - cleared pane=$pane tokens=$tokens idle=${idle}s"
}

win_timer_name() {
  local home_real hash
  home_real=$(cd "$FM_HOME" 2>/dev/null && (pwd -W 2>/dev/null || pwd -P)) || home_real=$FM_HOME
  hash=$(printf '%s' "$home_real" | sha1sum 2>/dev/null | awk '{print substr($1,1,10)}')
  printf 'Firstmate-ShortMemory-%s' "${hash:-default}"
}

cmd_install_timer() {
  local task_name runner home_win bash_win script_posix ps_reg
  case "${OSTYPE:-$(uname -s 2>/dev/null || true)}" in
    msys*|cygwin*|win32*|MINGW*|MSYS*|CYGWIN*) ;;
    *) echo "fm-short-memory: install-timer is Windows-only (macOS uses supervision host)" >&2; exit 1 ;;
  esac
  task_name=$(win_timer_name)
  home_win=$(cd "$FM_HOME" && pwd -W)
  script_posix=$(cd "$SCRIPT_DIR" && pwd -W)/fm-short-memory.sh
  bash_win=$(cygpath -w "$(command -v bash)" 2>/dev/null || printf '%s' "C:\\Users\\${USERNAME:-}\\AppData\\Local\\Programs\\Git\\bin\\bash.exe")
  mkdir -p "$STATE"
  runner=$(cygpath -w "$STATE/.short-memory-tick.ps1" 2>/dev/null || printf '%s\\.short-memory-tick.ps1' "${home_win//\//\\}\\state")
  printf "\$env:FM_HOME = '%s'\n& '%s' '%s' tick\n" "$home_win" "$bash_win" "$script_posix" > "$STATE/.short-memory-tick.ps1"
  ps_reg="\$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"$runner\"'; \$t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650); \$s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable; Register-ScheduledTask -TaskName '$task_name' -Action \$a -Trigger \$t -Settings \$s -Force | Out-Null"
  powershell.exe -NoProfile -NonInteractive -Command "$ps_reg"
  echo "installed: $task_name (every 5 minutes)"
}

cmd_uninstall_timer() {
  local task_name
  task_name=$(win_timer_name)
  schtasks /Delete /TN "$task_name" /F >/dev/null 2>&1 || true
  rm -f "$STATE/.short-memory-tick.ps1"
  echo "uninstalled: $task_name"
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
case "${1:-}" in
  reset | reset-now) reset_session ;;
  tick) shift; cmd_tick "$@" ;;
  install-timer) cmd_install_timer ;;
  uninstall-timer) cmd_uninstall_timer ;;
  handoff) handoff ;;
  *) echo "usage: fm-short-memory.sh reset|reset-now|tick|install-timer|uninstall-timer|handoff" >&2; exit 2 ;;
esac
