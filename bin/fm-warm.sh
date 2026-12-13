#!/usr/bin/env bash
# fm-warm.sh - opt-in warm window for ship and scout workers: a finished worker
# stays up for a while, then writes a handoff note and has its session ended,
# and a follow-up starts a fresh session from that note instead of re-reading
# the old one.
#
# Usage:
#   fm-warm.sh tick                run by bin/fm-watch.sh, detached, every poll
#   fm-warm.sh resume <task-id>    run by bin/fm-send.sh before it steers a
#                                  task whose session the warm window ended
#
# docs/configuration.md "Warm window" owns config/warm-window and its settings.
#
# state/<id>.warm (key=value, bound to the task's spawn_gen) holds the phase:
#   window  the newest status is done:. Any activity (a status line, a steering
#           message, a busy agent) restarts the window. At expiry, an idle
#           worker whose bin/fm-crew-state.sh reads done is asked for its note.
#   noting  the worker was asked, through a fire-and-forget inbox record, to
#           write data/<id>/handoff.md. A new steer cancels the close. Once the
#           note exists and the agent is idle, or after FM_WARM_NOTE_SECS (300)
#           with firstmate writing the note from git and status facts, the
#           session is ended with bin/fm-control.sh exit. The endpoint, local
#           copy, brief, and task record stay.
#   ended   no session. resume relaunches through bin/fm-control.sh relaunch
#           (or bin/fm-park.sh resume for a lane parked on review).
#   failed  the stop could not be proven; left alone until new activity.
#
# Quota: every FM_WARM_QUOTA_SECS (60), quota-axi is read once per account that
# has a live Claude worker. A five_hour or seven_day window crossing
# quota_percent asks every such worker for its note and ends it, busy or not.
# It triggers once per crossing, so a worker started or resumed afterwards is
# left running. Unreadable quota blocks nothing and is recorded in
# state/.warm-quota-unavailable. A wake reports the stop, and another reports
# the reset when stopped work was unfinished.
#
# Only backends that can prove a stop and launch a replacement take part (tmux,
# herdr, rex), and a worker whose harness never reports idle is left running.
# FM_WARM_WINDOW_SECS overrides window_minutes, for tests and lab runs.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-warm-lib.sh
. "$SCRIPT_DIR/fm-warm-lib.sh"

setting() {  # <key> <default>
  local v
  v=$(fm_meta_get "$CONFIG/warm-window" "$1")
  case "$v" in ''|*[!0-9]*) v=$2 ;; esac
  printf '%s' "$v"
}
WINDOW_SECS=${FM_WARM_WINDOW_SECS:-$(( $(setting window_minutes 10) * 60 ))}
QUOTA_PERCENT=$(setting quota_percent 80)
NOTE_SECS=${FM_WARM_NOTE_SECS:-300}
QUOTA_SECS=${FM_WARM_QUOTA_SECS:-60}

meta_get() { fm_meta_get "$STATE/$1.meta" "$2"; }
rec_get() { fm_meta_get "$STATE/$1.warm" "$2"; }
rec_write() {  # <id> <key=value>...
  local id=$1 tmp
  shift
  tmp=$(mktemp "$STATE/.warm.XXXXXX") || return 1
  printf '%s\n' "gen=$(meta_get "$id" spawn_gen)" "$@" > "$tmp" && mv -f -- "$tmp" "$STATE/$id.warm"
}
rec_drop() { rm -f -- "$STATE/$1.warm"; }
# Records the wake and leaves the line for the watcher to ring.
report() {
  fm_wake_append check warm-window "check: warm window: $1" || return 1
  printf '%s\n' "$1" >> "$STATE/.warm-report"
}

eligible() {  # <id>
  local kind backend harness
  [ -f "$STATE/$1.meta" ] && [ ! -e "$STATE/$1.review-park" ] || return 1
  kind=$(meta_get "$1" kind)
  case "${kind:-ship}" in ship|scout) ;; *) return 1 ;; esac
  [ -z "$(meta_get "$1" remote_host)" ] || return 1
  backend=$(fm_backend_of_meta "$STATE/$1.meta")
  fm_control_backend_state_verified "$backend" && fm_control_backend_exit_supported "$backend" \
    && fm_control_backend_relaunch_supported "$backend" || return 1
  harness=$(meta_get "$1" harness)
  [ "$(fm_control_harness_family "$harness")" = "$harness" ]
}

agent_alive() {  # <id>
  [ "$(fm_backend_agent_state "$(fm_backend_of_meta "$STATE/$1.meta")" \
    "$(fm_backend_target_of_meta "$STATE/$1.meta")" 2>/dev/null)" = alive ]
}
agent_verdict() { fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null; }
agent_idle() { case "$(agent_verdict "$1")" in idle\ *) return 0 ;; esac; return 1; }
agent_busy() { case "$(agent_verdict "$1")" in busy\ *) return 0 ;; esac; return 1; }
last_verb() { status_line_verb "$(last_crew_status_line "$STATE/$1.status")"; }
pending() {  # <id>: an unhandled steer
  find "$(fm_task_inbox_dir "$STATE" "$1")" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -q .
}
# Any steer written after our request, handled or not, is new work.
new_steer() {  # <id>
  local req
  req=$(rec_get "$1" req)
  [ "$((10#$(fm_task_inbox_next_seq "$(fm_task_inbox_dir "$STATE" "$1")")))" -gt "$((10#${req%.msg} + 1))" ]
}
# The worker reported done, so only a run that is still going or waiting holds the
# session. "blocked" here is firstmate's own verdict on that report, such as a
# local-only follow-up commit awaiting a new approval record.
finished() {  # <id>
  case "$("$SCRIPT_DIR/fm-crew-state.sh" "$1" 2>/dev/null | head -1)" in
    'state: done '*|'state: blocked '*|'state: failed '*) return 0 ;;
  esac
  return 1
}
activity() {  # <id>: changes whenever the status log or steering inbox grows
  printf '%s/%s' "$(wc -c < "$STATE/$1.status" 2>/dev/null | tr -d ' ')" \
    "$(fm_task_inbox_next_seq "$(fm_task_inbox_dir "$STATE" "$1")")"
}

request() {  # <id> <window|quota> [<reset-epoch>]
  local id=$1 reason=$2 resets=${3:-} note rec msg
  note="$DATA/$id/handoff.md"
  mkdir -p "$DATA/$id" || return 1
  [ ! -f "$note" ] || mv -f -- "$note" "$DATA/$id/handoff.prev.md"
  msg="Write your handoff note to $note now, then end your turn: what was done, branch and latest commit, uncommitted changes, open questions or what is left, and how to verify. Keep it under 40 lines. Do not start or continue other work and do not append a status line. Your session ends once the note is written, and any follow-up goes to a fresh worker that reads only your brief and this note."
  [ "$reason" != quota ] || msg="Claude usage is near its limit. $msg"
  rec=$(fm_task_inbox_write "$STATE" "$id" "$msg" fire-and-forget) || return 1
  rec_write "$id" phase=noting "reason=$reason" "asked=$(date +%s)" "req=${rec##*/}" "resets=$resets" || return 1
  FM_COMPOSER_HARNESS=$(meta_get "$id" harness) fm_task_inbox_ring "$(fm_backend_of_meta "$STATE/$id.meta")" \
    "$(fm_backend_target_of_meta "$STATE/$id.meta")" "$rec" "fm-$id" \
    || fm_task_inbox_mark_retry "$STATE" "$id" "$rec" || true
}

fallback_note() {  # <id>
  local wt
  wt=$(meta_get "$1" worktree)
  printf '# Handoff for %s (written by firstmate: the worker wrote none in time)\n\n' "$1"
  printf 'Branch: %s\nLatest commit: %s\nUncommitted changes:\n' \
    "$(git -C "$wt" branch --show-current 2>/dev/null)" "$(git -C "$wt" log -1 --oneline 2>/dev/null)"
  git -C "$wt" status --short 2>/dev/null | head -20
  printf '\nLast status reports:\n'
  tail -5 "$STATE/$1.status" 2>/dev/null
}

end_session() {  # <id>
  local id=$1 req lock dir note out mid=1
  req=$(rec_get "$id" req)
  dir=$(fm_task_inbox_dir "$STATE" "$id")
  note="$DATA/$id/handoff.md"
  # fm-send takes this lock before writing, so no steer can land mid-stop.
  lock=$(fm_task_inbox_delivery_lock_path "$STATE" "$id")
  fm_task_inbox_lock_acquire "$lock" || return 0
  if [ "$(rec_get "$id" reason)" = window ] && new_steer "$id"; then
    rec_drop "$id"
    fm_lock_release "$lock"
    return 0
  fi
  [ -s "$note" ] || fallback_note "$id" > "$note"
  [ ! -f "$dir/$req" ] || mv -f -- "$dir/$req" "$dir/handled/"
  [ "$(last_verb "$id")" != 'done' ] || mid=0
  if out=$(fm_run_timed 180 "$SCRIPT_DIR/fm-control.sh" "$id" exit 2>&1); then
    rec_write "$id" phase=ended "reason=$(rec_get "$id" reason)" "resets=$(rec_get "$id" resets)" "mid=$mid"
  else
    rec_write "$id" phase=failed "sig=$(activity "$id")"
    report "could not end the session of $id: $(printf '%s\n' "$out" | tail -1)"
  fi
  fm_lock_release "$lock"
}

step() {  # <id>
  local id=$1 phase now sig resets
  phase=$(fm_warm_phase "$STATE" "$id")
  [ -n "$phase" ] || rec_drop "$id"
  eligible "$id" || return 0
  now=$(date +%s)
  case "$phase" in
    '')
      [ "$(last_verb "$id")" != 'done' ] || rec_write "$id" phase=window "since=$now" "sig=$(activity "$id")"
      ;;
    window)
      [ "$(last_verb "$id")" = 'done' ] || { rec_drop "$id"; return 0; }
      sig=$(activity "$id")
      if [ "$sig" != "$(rec_get "$id" sig)" ] || agent_busy "$id"; then
        rec_write "$id" phase=window "since=$now" "sig=$sig"
      elif [ $(( now - $(rec_get "$id" since) )) -ge "$WINDOW_SECS" ]; then
        if ! pending "$id" && agent_alive "$id" && agent_idle "$id" \
          && finished "$id"; then
          request "$id" window
        else
          rec_write "$id" phase=window "since=$now" "sig=$sig"
        fi
      fi
      ;;
    noting)
      if [ "$(rec_get "$id" reason)" = window ] && new_steer "$id"; then
        rec_drop "$id"
      elif ! agent_alive "$id" || { [ -s "$DATA/$id/handoff.md" ] && agent_idle "$id"; }; then
        end_session "$id"
      elif [ $(( now - $(rec_get "$id" asked) )) -ge "$NOTE_SECS" ]; then
        # A worker busy past the deadline after a window request has new work.
        if [ "$(rec_get "$id" reason)" = window ] && agent_busy "$id"; then rec_drop "$id"; else end_session "$id"; fi
      fi
      ;;
    ended)
      resets=$(rec_get "$id" resets)
      if [ "$(rec_get "$id" mid)" = 1 ] && [ -n "$resets" ] && [ "$now" -ge "$resets" ]; then
        report "the Claude limit has reset and $id stopped with work unfinished: send it a follow-up with bin/fm-send.sh to continue"
        rec_write "$id" phase=ended reason=quota "resets=" mid=1
      fi
      ;;
    failed)
      [ "$(activity "$id")" = "$(rec_get "$id" sig)" ] || rec_drop "$id"
      ;;
  esac
}

# Never blocks work, but says so once: a silent miss would look like low usage.
quota_unavailable() {  # <account> <why>
  local line="account=${1:-inherited} $2"
  grep -qF -- "$line" "$STATE/.warm-quota-unavailable" 2>/dev/null && return 0
  printf '%s at=%s\n' "$line" "$(date +%s)" >> "$STATE/.warm-quota-unavailable"
  report "the usage stop is not running: $2"
}

# Prints "<window-id> <percent-used> <reset-epoch>" for one account's snapshot.
quota_read() {  # <account>
  local account=$1 json rows bin found
  local -a cmd
  bin=$(fm_meta_get "$CONFIG/warm-window" quota_axi)
  if ! found=$(command -v -- "${bin:-quota-axi}"); then
    quota_unavailable "$account" "${bin:-quota-axi} was not found; set quota_axi=<absolute path> in config/warm-window"
    return 1
  fi
  # Its own directory goes first so the script finds the node installed beside it.
  cmd=("PATH=${found%/*}:$PATH" "$found" --provider claude --json --full --no-credential-refresh)
  case "$account" in
    '') cmd=(env "${cmd[@]}") ;;
    ordinary) cmd=(env -u CLAUDE_CONFIG_DIR "${cmd[@]}") ;;
    *) cmd=(env "CLAUDE_CONFIG_DIR=$account" "${cmd[@]}" --profile-only) ;;
  esac
  if ! json=$(fm_run_timed 20 "${cmd[@]}" 2>/dev/null </dev/null) \
    || ! printf '%s' "$json" | fm_quota_json_valid; then
    quota_unavailable "$account" "quota-axi could not be read"
    return 1
  fi
  rows=$(printf '%s' "$json" | jq -r "$FM_QUOTA_ROW_JQ"'
    quota_row(.; "claude"; "") | .windows[]?
    | select(.id == "five_hour" or .id == "seven_day")
    | (.percentRemaining // (if (.percentUsed | type) == "number" then 100 - .percentUsed else empty end)) as $left
    | "\(.id) \(100 - $left | floor) \((.resetsAt // "") | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdate? // 9999999999)"
  ' 2>/dev/null)
  [ -n "$rows" ] || { quota_unavailable "$account" "quota-axi reported no five_hour or seven_day window"; return 1; }
  printf '%s\n' "$rows"
}

quota_check() {
  local now over meta id account accounts='' live='' rows win used resets hit hit_resets asked
  now=$(date +%s)
  over="$STATE/.warm-quota-over"
  [ $(( now - $(cat "$STATE/.warm-quota-checked" 2>/dev/null || echo 0) )) -ge "$QUOTA_SECS" ] || return 0
  printf '%s\n' "$now" > "$STATE/.warm-quota-checked"
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}; id=${id%.meta}
    if [ "$(meta_get "$id" harness)" != claude ] || ! eligible "$id" \
      || [ "$(fm_warm_phase "$STATE" "$id")" = ended ] || ! agent_alive "$id"; then
      continue
    fi
    account=$(meta_get "$id" account)
    live="$live$account|$id"$'\n'
    case $'\n'"$accounts" in *$'\n'"$account|"$'\n'*) ;; *) accounts="$accounts$account|"$'\n' ;; esac
  done
  [ -n "$live" ] || return 0
  touch "$over"
  while IFS='|' read -r account _ <&3; do
    rows=$(quota_read "$account") || continue
    hit='' hit_resets=0
    while read -r win used resets; do
      # An entry means this crossing already fired; it lapses below the
      # threshold or at the window's reset.
      if [ "$used" -lt "$QUOTA_PERCENT" ]; then
        awk -v k="$account|$win" '$1 != k' "$over" > "$over.tmp" && mv -f "$over.tmp" "$over"
      elif ! awk -v k="$account|$win" -v now="$now" '$1 == k && $2 > now { f = 1 } END { exit !f }' "$over"; then
        printf '%s %s\n' "$account|$win" "$resets" >> "$over"
        hit="$hit $win at $used%"
        [ "$resets" -le "$hit_resets" ] || hit_resets=$resets
      fi
    done <<< "$rows"
    [ -n "$hit" ] || continue
    [ "$hit_resets" != 9999999999 ] || hit_resets=
    asked=
    while IFS='|' read -r a id <&4; do
      [ -n "$id" ] && [ "$a" = "$account" ] || continue
      request "$id" quota "$hit_resets" && asked="$asked $id"
    done 4<<< "$live"
    report "Claude usage$hit: asked$asked to write handoff notes and stop; follow up with bin/fm-send.sh after the limit resets"
  done 3<<< "$accounts"
}

tick() {
  local meta rec id lock="$STATE/.warm-tick.lock"
  fm_lock_try_acquire "$lock" || return 0
  # shellcheck disable=SC2064
  trap "fm_lock_release '$lock'" EXIT
  if [ ! -f "$CONFIG/warm-window" ]; then
    # Switched off: forget open windows; ended sessions still resume on send.
    for rec in "$STATE"/*.warm; do
      [ -e "$rec" ] || continue
      id=${rec##*/}; id=${id%.warm}
      [ "$(rec_get "$id" phase)" = ended ] || rec_drop "$id"
    done
    return 0
  fi
  quota_check
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    step "${id%.meta}"
  done
}

resume() {  # <id>
  local id=$1 note out
  [ "$(fm_warm_phase "$STATE" "$id")" = ended ] || return 0
  # Someone already revived it in place: deliver normally.
  if agent_alive "$id"; then rec_drop "$id"; return 0; fi
  note="$DATA/$id/handoff.md"
  if [ -f "$STATE/$id.review-park" ]; then
    "$SCRIPT_DIR/fm-park.sh" resume "$id" --trigger "a follow-up arrived; your earlier handoff note is at $note" >&2 || return 1
  else
    out=$("$SCRIPT_DIR/fm-control.sh" "$id" relaunch --note "Your previous session for this task was ended to save tokens. This is its handoff note; rely on it and your brief, and read more only as the follow-up needs. The follow-up is in your instruction inbox or arrives next.

$(head -c 8000 "$note" 2>/dev/null)") || return 1
    printf '%s\n' "$out" >&2
  fi
  rec_drop "$id"
}

case "${1:-}" in
  tick) tick ;;
  resume) [ -n "${2:-}" ] || { echo "usage: fm-warm.sh resume <task-id>" >&2; exit 2; }; resume "$2" ;;
  -h|--help) sed -n '2,/^set -u$/s/^# \{0,1\}//p' "$0" ;;
  *) echo "usage: fm-warm.sh tick | resume <task-id>" >&2; exit 2 ;;
esac
