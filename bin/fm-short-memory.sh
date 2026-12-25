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
#   fm-short-memory.sh brief        print the captain's brief of the handoff,
#                                   which the new session's first message opens
#                                   with (trigger, sizes, finished and ongoing
#                                   tasks, themes, what waits for the captain, ready queued items)
#
# Both reset forms refuse while the captain is away, and stop without clearing
# when main is busy, its composer holds text, the captain speaks during the
# handoff, or no note is written. $STATE/.short-memory.log records every outcome.
# The host names its trigger in FM_SHORT_MEMORY_TRIGGER (idle|busy) and the
# quiet seconds in FM_SHORT_MEMORY_QUIET; reset-now records "manual".
# Test-only settings: FM_SHORT_MEMORY_POLL, FM_SHORT_MEMORY_FREE_WAIT,
# FM_SHORT_MEMORY_NOTE_WAIT, FM_SHORT_MEMORY_START_WAIT (seconds).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
# shellcheck source=bin/fm-warm-compact-lib.sh
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"
# shellcheck source=bin/fm-short-memory-lib.sh
. "$SCRIPT_DIR/fm-short-memory-lib.sh"

POLL=${FM_SHORT_MEMORY_POLL:-2}
NOTE=$STATE/.short-memory-handoff.md
BEFORE=$STATE/.short-memory-open-before
PENDING=$STATE/.short-memory-pending
HANDOFF_TURN=$STATE/.short-memory-handoff-turn
SESSION_RECORD=$STATE/.short-memory-session
BRIEF=$STATE/.short-memory-brief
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
  local body line started tmux_env since i=0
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
2. Capture what the captain said in passing: each idea, goal, or fact not yet in a durable record goes into the relevant backlog item's note (read the current note first and replace its considered body, do not append), or a new queued item when none fits. Each next step you did not do becomes a queued backlog item (blocked-by when it depends on another). Correct any task note this conversation made stale.
3. Anything that sounds like a standing captain preference or a fleet-wide learning goes to $DATA/rules-candidates.md for the captain's rules review: one line '<date> | <candidate> | <short source pointer>', skipping a line already present. Never write data/captain.md, data/captain-shared.md, or data/learnings.md.
4. Write a handoff note of at most 40 lines to $NOTE: what is under way, what you were about to do, and what the captain is waiting on. Add one line starting 'PROMISE: ' for each promise you made that is still open, and one line starting 'THEME: ' (at most 5) for each bigger-picture theme of what the captain and you worked on today. Do not copy what the session-start digest already prints.
The next session starts from the session-start digest plus this note, and checks current state before acting on the note."
  fm_operational_record_write "$STATE" watcher "$body" line || stop "the handoff request could not be recorded"
  started=$(date +%s)
  : > "$HANDOFF_TURN"
  submit "$line" || stop "the handoff request was not submitted"
  wait_free "${FM_SHORT_MEMORY_NOTE_WAIT:-600}" "$NOTE" || stop "no handoff note was written in time"
  ! captain_spoke_since "$started" || stop "the captain spoke during the handoff"

  fm_short_memory_open_items > "$BEFORE" || stop "the open items could not be recorded"
  since=$(fm_short_memory_last_reset)
  {
    printf 'trigger=%s\nquiet=%s\n' "${FM_SHORT_MEMORY_TRIGGER:-manual}" "${FM_SHORT_MEMORY_QUIET:-0}"
    printf 'tokens=%s\ntranscript=%s\n' "$(fm_warm_compact_context_tokens "$(session_field transcript)")" "$(session_field transcript)"
    printf 'finished=%s\n' "$(fm_short_memory_finished_since "$since" | paste -sd ' ' -)"
  } > "$BRIEF" || stop "the brief could not be recorded"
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
The previous conversation was cleared to keep main's history short (config/short-memory).
Open your first message to the captain with the output of this command, unchanged, then carry on:
FM_HOME='$FM_HOME' '$SCRIPT_DIR/fm-short-memory.sh' brief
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

brief_field() {  # <name>
  sed -n "s/^$1=//p" "$BRIEF" 2>/dev/null | head -n 1
}

# The newest conversation beside the cleared one, once it has a request on record.
new_context_tokens() {
  local old=$1 candidate file=
  for candidate in "$(dirname "$old")"/*.jsonl; do
    [ -f "$candidate" ] && [ "$candidate" != "$old" ] || continue
    [ -z "$file" ] || [ "$candidate" -nt "$file" ] && file=$candidate
  done
  [ -n "$file" ] && fm_warm_compact_context_tokens "$file"
}

kilo() {  # <tokens>
  case "$1" in '' | *[!0-9]*) printf 'unknown' ;; *) printf '%sk tokens' "$(($1 / 1000))" ;; esac
}

brief() {
  local trigger quiet tokens old finished open new waiting ready ongoing themes
  [ -f "$BRIEF" ] || { echo "short-memory: no handoff brief is recorded" >&2; exit 1; }
  trigger=$(brief_field trigger)
  quiet=$(($(brief_field quiet) / 60))
  old=$(brief_field transcript)
  tokens=$(brief_field tokens)
  finished=$(brief_field finished)
  open=$(cat "$BEFORE" 2>/dev/null)
  waiting=$(printf '%s\n' "$open" | awk -F '\t' '$1 ~ /^(decision|pr-ready|held|outcome|promise)$/ { print "  - " $1 ": " $2 }')
  ready=$(fm_short_memory_ready_items | awk -v cap="${FM_SHORT_MEMORY_READY_CAP:-10}" 'NR <= cap { print "  - " $0 } END { if (NR > cap) print "  - and " NR - cap " more in the backlog" }')
  ongoing=$(printf '%s\n' "$open" | awk -F '\t' -v done=" $finished " '$1 == "task" && index(done, " " $2 " ") == 0 { printf "%s ", $2 }')
  themes=$(sed -n 's/^THEME:[[:space:]]*/  - /p' "$NOTE" 2>/dev/null)
  new=$(new_context_tokens "$old")
  case "$trigger" in
    busy) printf 'Handoff after %s minutes with no notification that needed action.\n' "$quiet" ;;
    idle) printf 'Handoff after %s minutes with no message from you.\n' "$quiet" ;;
    *) printf 'Handoff on request.\n' ;;
  esac
  printf 'Old context: %s.\n' "$(kilo "$tokens")"
  printf 'Finished since the last fresh session: %s\n' "${finished:-none}"
  printf 'Ongoing: %s\n' "${ongoing:-none}"
  printf "Today's themes:\n%s\n" "${themes:-  - none recorded}"
  printf 'Waiting for your attention:\n%s\n' "${waiting:-  - nothing}"
  printf 'Ready to start:\n%s\n' "${ready:-  - nothing}"
  printf 'New context after reading the handoff: %s (was %s).\n' "$(kilo "$new")" "$(kilo "$tokens")"
  printf 'Earlier transcript: %s\n' "$old"
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
case "$#:${1:-}" in
  1:reset | 1:reset-now) reset_session ;;
  1:handoff) handoff ;;
  1:brief) brief ;;
  *) echo "usage: fm-short-memory.sh reset|reset-now|handoff|brief" >&2; exit 2 ;;
esac
