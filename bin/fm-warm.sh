#!/usr/bin/env bash
# fm-warm.sh - opt-in warm window for ship and scout workers: a worker stays up
# for follow-ups, and only a large one about to lose its prompt cache or run into
# a usage limit writes a handoff note and has its session ended. A later
# follow-up then starts a fresh session from that note instead of re-reading the
# old one.
#
# Usage:
#   fm-warm.sh tick                run by bin/fm-watch.sh, detached, every poll
#   fm-warm.sh resume <task-id>    run by bin/fm-send.sh before it steers a
#                                  task whose session the warm window ended
#
# docs/configuration.md "Warm window" owns config/warm-window and its settings.
#
# THE RULE. A Claude worker is asked for its note only when the last request in
# its transcript holds more than note_context_tokens, its prompt cache is still
# warm (under FM_WARM_CACHE_TTL, 3600, since that request), and either
#   - cache_minutes have passed since that request while it is idle and its
#     newest status is done, needs-decision, blocked, or failed (a working or
#     paused one is left alone: ending it could kill a job it waits on), or
#   - a five_hour or seven_day usage window reached quota_percent (any status).
# Every other session stays up untouched, however long it sits. Nothing is ever
# ended without a note the worker wrote, and no cold session is woken.
#
# state/<id>.warm (key=value, bound to the task's spawn_gen) holds the phase:
#   noting  the worker was asked, through a fire-and-forget inbox record, to
#           write data/<id>/handoff.md, fresh each time and cut at note_words.
#           Once it exists and the agent is idle, the session is ended with
#           bin/fm-control.sh exit. The endpoint, local copy, brief, and task
#           record stay. A new steer cancels the stop. No note within
#           FM_WARM_NOTE_SECS (300) leaves the session up.
#   ended   no session. resume relaunches through bin/fm-control.sh relaunch
#           (or bin/fm-park.sh resume for a lane parked on review). It is the
#           same task continuing, so a captain hold on its backlog item neither
#           refuses it nor is lifted. bin/fm-crew-state.sh says it is closed.
#   failed  no note, or the stop could not be proven; left alone until new
#           activity.
#
# Quota: every FM_WARM_QUOTA_SECS (60), quota-axi is read once per account that
# has a worker the rule could apply to. Each such worker is asked at most once
# per crossing. Unreadable quota blocks nothing and is recorded in
# state/.warm-quota-unavailable. A wake reports the stop, and another reports
# the reset when stopped work was unfinished.
#
# Only backends that can prove a stop and launch a replacement take part (tmux,
# herdr, rex). FM_WARM_CACHE_SECS overrides cache_minutes, for tests and lab runs.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-win-env.sh
[ ! -f "$SCRIPT_DIR/fm-win-env.sh" ] || . "$SCRIPT_DIR/fm-win-env.sh"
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
# shellcheck source=bin/fm-warm-compact-lib.sh
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"

setting() {  # <key> <default>
  local v
  v=$(fm_meta_get "$CONFIG/warm-window" "$1")
  case "$v" in ''|*[!0-9]*) v=$2 ;; esac
  printf '%s' "$v"
}
QUOTA_PERCENT=$(setting quota_percent 80)
NOTE_TOKENS=$(setting note_context_tokens 80000)
NOTE_WORDS=$(setting note_words 1500)
CACHE_SECS=${FM_WARM_CACHE_SECS:-$(( $(setting cache_minutes 55) * 60 ))}
CACHE_TTL=${FM_WARM_CACHE_TTL:-3600}
NOTE_SECS=${FM_WARM_NOTE_SECS:-300}
QUOTA_SECS=${FM_WARM_QUOTA_SECS:-60}
# Closes the handoff section a resume adds to the brief, so the next one can
# replace it.
NOTE_END='<!-- end warm handoff -->'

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

# Missing data never blocks work, but is said once: a silent miss would look like
# there was nothing to do.
say_once() {  # <state-file> <line> <wake>
  grep -qF -- "$2" "$STATE/$1" 2>/dev/null && return 0
  printf '%s at=%s\n' "$2" "$(date +%s)" >> "$STATE/$1"
  report "$3"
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
next_seq() { fm_task_inbox_next_seq "$(fm_task_inbox_dir "$STATE" "$1")"; }
# Any steer written after the request, handled or not, is new work.
new_steer() {  # <id>
  local seq
  seq=$(rec_get "$1" seq)
  [ "$((10#$(next_seq "$1")))" -gt "$((10#${seq:-0}))" ]
}
activity() {  # <id>: changes whenever the status log or steering inbox grows
  printf '%s/%s' "$(wc -c < "$STATE/$1.status" 2>/dev/null | tr -d ' ')" "$(next_seq "$1")"
}

# The worker's newest session log (Claude or agy).
transcript() {  # <id>
  local h root wt agy_dir f
  h=$(meta_get "$1" harness)
  if [ "$h" = claude ]; then
    root=$(meta_get "$1" account)
    case "$root" in
      '') root=${CLAUDE_CONFIG_DIR:-$HOME/.claude} ;;
      ordinary) root=$HOME/.claude ;;
    esac
    wt=$(cd "$(meta_get "$1" worktree)" 2>/dev/null && pwd -P) || return 1
    # shellcheck disable=SC2012 # Session logs are named by id; newest wins.
    ls -t "$root/projects/${wt//[^A-Za-z0-9]/-}"/*.jsonl 2>/dev/null | head -1
    return
  fi
  if [ "$h" = agy ]; then
    agy_dir=${AGY_BRAIN_DIR:-$HOME/.gemini/antigravity-cli/brain}
    [ -d "$agy_dir" ] || return 1
    # shellcheck disable=SC2012 # Conversation dirs are uuid names; newest wins.
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      if head -n 5 "$f" 2>/dev/null | grep -qF "$1"; then
        printf '%s\n' "$f"
        return 0
      fi
    done < <(ls -t "$agy_dir"/*/.system_generated/logs/transcript.jsonl 2>/dev/null)
    return 1
  fi
  return 1
}
# Sets CTX_TOKENS and CTX_AGE (seconds since the last request) for a Claude or
# agy worker; fails, saying so once, when its transcript cannot tell.
context() {  # <id>
  local file at h
  h=$(meta_get "$1" harness)
  file=$(transcript "$1") || return 1
  if [ "$h" = agy ]; then
    CTX_TOKENS=$(tail -n 400 "$file" 2>/dev/null | jq -R -r 'fromjson? | select(.type == "PLANNER_RESPONSE" and (.input_tokens != null or .cache_read_tokens != null))
      | ((.input_tokens // 0) + (.cache_read_tokens // 0))' 2>/dev/null | tr -d '\r' | tail -n 1)
    at=$(tail -n 400 "$file" 2>/dev/null | jq -R -r 'fromjson? | select(.type == "PLANNER_RESPONSE" and .created_at != null)
      | .created_at | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601' 2>/dev/null | tr -d '\r' | tail -n 1)
    [ -n "$at" ] || at=$(stat -c %Y "$file" 2>/dev/null || stat -f %m "$file" 2>/dev/null || true)
  else
    CTX_TOKENS=$(fm_warm_compact_context_tokens "$file")
    at=$(tail -n 400 "$file" 2>/dev/null | jq -R -r 'fromjson? | select(.type == "assistant" and .message.usage != null)
      | .timestamp | sub("\\.[0-9]+"; "") | fromdate' 2>/dev/null | tail -n 1)
  fi
  if [ -z "$CTX_TOKENS" ] || [ -z "$at" ]; then
    # A worker that has not reported may simply have no transcript yet.
    [ ! -s "$STATE/$1.status" ] || say_once .warm-context-unavailable "task=$1" \
      "the context size of $1 cannot be read, so the warm window leaves it up"
    return 1
  fi
  CTX_AGE=$(( $(date +%s) - at ))
}
# Over the threshold with a cache still warm: the only session ever asked.
worth_note() {  # <id>
  context "$1" && [ "$CTX_TOKENS" -gt "$NOTE_TOKENS" ] && [ "$CTX_AGE" -lt "$CACHE_TTL" ]
}

# Each note is written fresh; the previous one is kept beside it, never appended to.
retire_note() {  # <id>
  mkdir -p "$DATA/$1" || return 1
  [ ! -f "$DATA/$1/handoff.md" ] || mv -f -- "$DATA/$1/handoff.md" "$DATA/$1/handoff.prev.md"
}
cap_note() {  # <file>
  awk -v max="$NOTE_WORDS" '
    n + NF > max { for (i = 1; i <= max - n; i++) printf "%s ", $i; printf "\n[cut at %d words]\n", max; exit }
    { n += NF; print }
  ' "$1" > "$1.tmp" && mv -f -- "$1.tmp" "$1"
}

request() {  # <id> <cache|quota> [<reset-epoch>]
  local id=$1 reason=$2 resets=${3:-} note rec msg
  note="$DATA/$id/handoff.md"
  retire_note "$id" || return 1
  msg="Stow your work now: write your handoff note to $note, then end your turn. Sweep this session for what the brief and the branch do not already show, and keep only what the next worker needs, under $NOTE_WORDS words: where the work stands, branch and latest commit, uncommitted changes, decisions made and why, what is left or open, and how to verify. Do not start or continue other work and do not append a status line. Your session ends once the note is written, and any follow-up goes to a fresh worker that reads only your brief, this note, and the branch."
  [ "$reason" != quota ] || msg="Claude usage is near its limit. $msg"
  rec=$(fm_task_inbox_write "$STATE" "$id" "$msg" fire-and-forget) || return 1
  rec_write "$id" phase=noting "reason=$reason" "asked=$(date +%s)" "req=${rec##*/}" "seq=$(next_seq "$id")" "resets=$resets" || return 1
  FM_COMPOSER_HARNESS=$(meta_get "$id" harness) fm_task_inbox_ring "$(fm_backend_of_meta "$STATE/$id.meta")" \
    "$(fm_backend_target_of_meta "$STATE/$id.meta")" "$rec" "fm-$id" \
    || fm_task_inbox_mark_retry "$STATE" "$id" "$rec" || true
}

# A request nobody should act on any more.
withdraw() {  # <id>
  local dir req
  dir=$(fm_task_inbox_dir "$STATE" "$1")
  req=$(rec_get "$1" req)
  [ -z "$req" ] || [ ! -f "$dir/$req" ] || mv -f -- "$dir/$req" "$dir/handled/"
}

end_session() {  # <id>
  local id=$1 lock out mid=1
  # fm-send takes this lock before writing, so no steer can land mid-stop.
  lock=$(fm_task_inbox_delivery_lock_path "$STATE" "$id")
  fm_task_inbox_lock_acquire "$lock" || return 0
  if new_steer "$id"; then
    withdraw "$id"
    rec_drop "$id"
    fm_lock_release "$lock"
    return 0
  fi
  cap_note "$DATA/$id/handoff.md"
  withdraw "$id"
  [ "$(last_verb "$id")" != 'done' ] || mid=0
  if out=$(fm_run_timed 180 "$SCRIPT_DIR/fm-control.sh" "$id" exit 2>&1); then
    rec_write "$id" phase=ended "reason=$(rec_get "$id" reason)" "resets=$(rec_get "$id" resets)" "mid=$mid"
  else
    rec_write "$id" phase=failed "sig=$(activity "$id")"
    report "could not end the session of $id: $(printf '%s\n' "$out" | tail -1)"
  fi
  fm_lock_release "$lock"
}

# A large idle worker waiting on firstmate is asked before its cache expires.
cache_check() {  # <id>
  local id=$1
  case "$(last_verb "$id")" in 'done'|needs-decision|blocked|failed) ;; *) return 0 ;; esac
  context "$id" || return 0
  [ "$CTX_TOKENS" -gt "$NOTE_TOKENS" ] && [ "$CTX_AGE" -ge "$CACHE_SECS" ] || return 0
  if [ "$CTX_AGE" -ge "$CACHE_TTL" ]; then
    ! agent_alive "$id" || say_once .warm-cold "task=$id gen=$(meta_get "$id" spawn_gen)" \
      "$id is over the context threshold and its cache has already expired; it is left up, and a follow-up will re-read it"
    return 0
  fi
  if pending "$id" || ! agent_alive "$id" || ! agent_idle "$id"; then return 0; fi
  case "$("$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null | head -1)" in 'state: working '*) return 0 ;; esac
  request "$id" cache
}

step() {  # <id>
  local id=$1 phase now resets reason
  phase=$(fm_warm_phase "$STATE" "$id")
  [ -n "$phase" ] || rec_drop "$id"
  eligible "$id" || return 0
  now=$(date +%s)
  case "$phase" in
    '') cache_check "$id" ;;
    noting)
      reason=$(rec_get "$id" reason)
      if new_steer "$id"; then
        withdraw "$id"
        rec_drop "$id"
      elif [ -s "$DATA/$id/handoff.md" ] && { ! agent_alive "$id" || agent_idle "$id"; }; then
        end_session "$id"
      elif ! agent_alive "$id"; then
        withdraw "$id"
        rec_drop "$id"
      elif [ $(( now - $(rec_get "$id" asked) )) -ge "$NOTE_SECS" ]; then
        # A worker still busy after a cache request has new work of its own.
        if [ "$reason" = cache ] && agent_busy "$id"; then
          withdraw "$id"
          rec_drop "$id"
        elif [ -s "$DATA/$id/handoff.md" ]; then
          end_session "$id"
        else
          withdraw "$id"
          rec_write "$id" phase=failed "sig=$(activity "$id")"
          report "$id wrote no handoff note in time; its session is left up"
        fi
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

quota_unavailable() {  # <account> <why>
  say_once .warm-quota-unavailable "account=${1:-inherited} $2" "the usage stop is not running: $2"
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
  ' 2>/dev/null | tr -d '\r')
  [ -n "$rows" ] || { quota_unavailable "$account" "quota-axi reported no five_hour or seven_day window"; return 1; }
  printf '%s\n' "$rows"
}

# Parse "1d23h", "22d23h", "4h30m" into seconds from now.
agy_duration_to_epoch() {  # <dur> <now>
  local dur=${1:-} now=${2:-$(date +%s)} secs=0 n
  for unit in d h m; do
    n=$(printf '%s' "$dur" | grep -oE "[0-9]+${unit}" | head -n 1 | tr -d "$unit" || true)
    case "$n" in ''|*[!0-9]*) continue ;; esac
    case "$unit" in
      d) secs=$((secs + n * 86400)) ;;
      h) secs=$((secs + n * 3600)) ;;
      m) secs=$((secs + n * 60)) ;;
    esac
  done
  if [ "$secs" -gt 0 ]; then printf '%s' $((now + secs)); else printf '9999999999'; fi
}

# Parse weekly/monthly budget from an agy TUI status line:
#   wk $27.51/$110 ($82.49 left, 75%, in 1d23h) | mo $27.51/$440 ($412.49 left, 94%, in 22d23h)
agy_parse_status_quota() {  # <text> [now]
  local text=$1 now=${2:-$(date +%s)} line tag label pct dur used resets out=''
  line=$(printf '%s\n' "$text" | tr -d '\r' | grep -E '(^|[|[:space:]])(wk|mo)[[:space:]]+\$' | tail -n 1 || true)
  [ -n "$line" ] || return 1
  for tag in wk mo; do
    case "$tag" in wk) label=weekly ;; mo) label=monthly ;; esac
    pct=$(printf '%s' "$line" | sed -n "s/.*${tag}[[:space:]][^|]*,[[:space:]]*\([0-9][0-9]*\)%.*/\1/p")
    case "$pct" in ''|*[!0-9]*) continue ;; esac
    dur=$(printf '%s' "$line" | sed -n "s/.*${tag}[[:space:]][^|]*in[[:space:]]\([0-9dhm][0-9dhm]*\)).*/\1/p")
    used=$((100 - pct))
    [ "$used" -ge 0 ] || used=0
    [ "$used" -le 100 ] || used=100
    resets=$(agy_duration_to_epoch "$dur" "$now")
    out="${out}${label} ${used} ${resets}"$'\n'
  done
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# Prints "<window-id> <percent-used> <reset-epoch>" for agy weekly/monthly quota.
# Prefers quota-axi --provider agy; falls back to reading a live agy pane's
# status bar when agy -p /quota returns empty groups (e.g. GCP enterprise tier).
quota_read_agy() {  # [sample_pane_id]
  local pane=${1:-} bin found json rows tail_txt
  bin=$(fm_meta_get "$CONFIG/warm-window" quota_axi)
  if found=$(command -v -- "${bin:-quota-axi}" 2>/dev/null); then
    if json=$(fm_run_timed 20 env "PATH=${found%/*}:$PATH" "$found" --provider agy --json --full --no-credential-refresh 2>/dev/null </dev/null) \
      && printf '%s' "$json" | fm_quota_json_valid; then
      rows=$(printf '%s' "$json" | jq -r "$FM_QUOTA_ROW_JQ"'
        quota_row(.; "agy"; "") | .windows[]?
        | (.percentRemaining // (if (.percentUsed | type) == "number" then 100 - .percentUsed else empty end)) as $left
        | "\(.id) \(100 - $left | floor) \((.resetsAt // "") | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdate? // 9999999999)"
      ' 2>/dev/null | tr -d '\r')
      if [ -n "$rows" ]; then
        printf '%s\n' "$rows"
        return 0
      fi
    fi
  fi
  if command -v herdr >/dev/null 2>&1; then
    if [ -z "$pane" ]; then
      pane=$(herdr agent list 2>/dev/null | jq -r '(.result.agents // [])[] | select(.agent == "agy") | .pane_id' 2>/dev/null | tr -d '\r' | head -n 1 || true)
    fi
    if [ -n "$pane" ]; then
      tail_txt=$(herdr pane read "$pane" --lines 8 2>/dev/null || true)
      if rows=$(agy_parse_status_quota "$tail_txt"); then
        printf '%s\n' "$rows"
        return 0
      fi
    fi
  fi
  quota_unavailable "agy" "neither quota-axi --provider agy nor a live agy pane reported weekly/monthly quota"
  return 1
}

quota_check() {
  local now over meta id harness account lane lanes='' live='' rows win used resets hit hits asked fresh key h a item sample_pane label
  now=$(date +%s)
  over="$STATE/.warm-quota-over"
  [ $(( now - $(cat "$STATE/.warm-quota-checked" 2>/dev/null || echo 0) )) -ge "$QUOTA_SECS" ] || return 0
  printf '%s\n' "$now" > "$STATE/.warm-quota-checked"
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}; id=${id%.meta}
    harness=$(meta_get "$id" harness)
    case "$harness" in claude|agy) ;; *) continue ;; esac
    if [ -n "$(fm_warm_phase "$STATE" "$id")" ] \
      || ! eligible "$id" || ! worth_note "$id" || ! agent_alive "$id"; then
      continue
    fi
    account=$(meta_get "$id" account)
    [ "$harness" != agy ] || account=default
    lane="$harness|$account"
    live="$live$lane|$id"$'\n'
    case $'\n'"$lanes" in *$'\n'"$lane"$'\n'*) ;; *) lanes="$lanes$lane"$'\n' ;; esac
  done
  [ -n "$live" ] || return 0
  touch "$over"
  while IFS='|' read -r harness account <&3; do
    [ -n "$harness" ] || continue
    if [ "$harness" = agy ]; then
      sample_pane=''
      while IFS='|' read -r h a id <&4; do
        if [ "$h" = agy ] && [ -n "$id" ]; then
          sample_pane=$(meta_get "$id" herdr_pane_id)
          [ -n "$sample_pane" ] && break
        fi
      done 4<<< "$live"
      rows=$(quota_read_agy "$sample_pane") || continue
      label=agy
    else
      rows=$(quota_read "$account") || continue
      label=Claude
    fi
    hit='' hits=''
    while read -r win used resets; do
      [ -n "$win" ] || continue
      if [ "$used" -lt "$QUOTA_PERCENT" ]; then
        awk -F '\t' -v k="$harness:$account|$win|" 'index($1, k) != 1' "$over" > "$over.tmp" && mv -f "$over.tmp" "$over"
      else
        hit="$hit $win at $used%"
        hits="$hits $win:$resets"
      fi
    done <<< "$rows"
    [ -n "$hit" ] || continue
    asked=
    while IFS='|' read -r h a id <&4; do
      [ -n "$id" ] && [ "$h" = "$harness" ] && [ "$a" = "$account" ] || continue
      # A "crossing" entry lapses below the threshold or at the window's reset.
      fresh=0 resets=0
      for item in $hits; do
        key="$harness:$account|${item%:*}|$id"
        awk -F '\t' -v k="$key" -v now="$now" '$1 == k && $2 > now { f = 1 } END { exit !f }' "$over" && continue
        printf '%s\t%s\n' "$key" "${item#*:}" >> "$over"
        fresh=1
        [ "${item#*:}" -le "$resets" ] || resets=${item#*:}
      done
      [ "$fresh" = 1 ] || continue
      [ "$resets" != 9999999999 ] || resets=
      request "$id" quota "$resets" && asked="$asked $id"
    done 4<<< "$live"
    [ -z "$asked" ] || report "$label usage$hit: asked$asked to write handoff notes and stop; follow up with bin/fm-send.sh after the limit resets"
  done 3<<< "$lanes"
}

tick() {
  local meta rec id lock="$STATE/.warm-tick.lock"
  fm_lock_try_acquire "$lock" || return 0
  # shellcheck disable=SC2064
  trap "fm_lock_release '$lock'" EXIT
  if [ ! -f "$CONFIG/warm-window" ]; then
    # Switched off: forget stops under way; ended sessions still resume on send.
    for rec in "$STATE"/*.warm; do
      [ -e "$rec" ] || continue
      id=${rec##*/}; id=${id%.warm}
      [ "$(rec_get "$id" phase)" = ended ] || { withdraw "$id"; rec_drop "$id"; }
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

# Removes the handoff section an earlier resume added to the brief.
drop_old_note() {  # <brief>
  [ -f "$1" ] || return 0
  awk -v end="$NOTE_END" '
    /^## Progress note \(/ { printf "%s", held; held = $0 "\n"; next }
    held != "" { if ($0 == end) held = ""; else held = held $0 "\n"; next }
    { print }
    END { printf "%s", held }
  ' "$1" > "$1.tmp" && mv -f -- "$1.tmp" "$1"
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
    drop_old_note "$DATA/$id/brief.md" || return 1
    out=$("$SCRIPT_DIR/fm-control.sh" "$id" relaunch --note "Your previous session for this task was ended to save tokens. Below is its handoff note: with your brief and the branch (git log, git status) it says where the work stands. Read more only as the follow-up needs. The follow-up is firstmate's direction; it is in your instruction inbox or arrives next.

$(cat "$note" 2>/dev/null)
$NOTE_END") || return 1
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
