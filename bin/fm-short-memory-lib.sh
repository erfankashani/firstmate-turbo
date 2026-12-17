#!/usr/bin/env bash
# fm-short-memory-lib.sh - config/short-memory: the script rules that retire a
# provably empty notification, the guards of the fresh-session reset, and its
# open-items record.
#
# Sourced, never executed. The caller sources fm-wake-lib.sh and
# fm-classify-lib.sh first and sets SCRIPT_DIR, FM_HOME, STATE and DATA.
# docs/configuration.md "Short memory" owns the gate, the rules, and the log.
#
# Every rule needs positive proof that nothing new would reach the captain; a
# missing file, an unreadable record, or an unrecognized shape keeps the wake.

FM_SHORT_MEMORY_IDLE_DEFAULT=2700
FM_SHORT_MEMORY_CACHE_TTL_DEFAULT=3540
FM_SHORT_MEMORY_MIN_DEFAULT=100000
# A main reply that only acknowledges is not proof the captain was told.
FM_SHORT_MEMORY_ACK_RE='^\s*(Captain, )?(shipshape|handoff written)[.!]?\s*$'

# fm_short_memory_config <config-dir>: fail when the home did not opt in.
# shellcheck disable=SC2034 # the settings are read by the sourcing scripts
fm_short_memory_config() {
  local file=$1/short-memory line key value
  [ -f "$file" ] || return 1
  FM_SHORT_MEMORY_RULES=on
  FM_SHORT_MEMORY_FRESH=on
  FM_SHORT_MEMORY_IDLE=$FM_SHORT_MEMORY_IDLE_DEFAULT
  FM_SHORT_MEMORY_CACHE_TTL=$FM_SHORT_MEMORY_CACHE_TTL_DEFAULT
  FM_SHORT_MEMORY_MIN=$FM_SHORT_MEMORY_MIN_DEFAULT
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    case "$key=$value" in
      rules=on | rules=off) FM_SHORT_MEMORY_RULES=$value ;;
      fresh=on | fresh=off) FM_SHORT_MEMORY_FRESH=$value ;;
    esac
    case "$value" in '' | 0* | *[!0-9]*) continue ;; esac
    case "$key" in
      idle-seconds) FM_SHORT_MEMORY_IDLE=$value ;;
      cache-ttl-seconds) FM_SHORT_MEMORY_CACHE_TTL=$value ;;
      min-context-tokens) FM_SHORT_MEMORY_MIN=$value ;;
    esac
  done < "$file"
}

fm_short_memory_log() {  # <text>
  printf '%s\t%s\n' "$(date +%s)" "$1" >> "$STATE/.short-memory.log" 2>/dev/null || true
}

# fm_short_memory_last_real_message <transcript>: print the epoch of the last
# real message, empty when none. Real = a captain-typed user entry (not a tool
# result, meta, hook feedback, task notification or operational-input line) or
# the end of the assistant reply to it; automated wake turns do not count.
# shellcheck disable=SC2016 # jq program
fm_short_memory_last_real_message() {
  [ -r "${1:-}" ] || return 0
  jq -Rn -r '
    def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    def text: (.message.content | if type == "string" then . elif type == "array" then map(.text? | strings) | join(" ") else "" end);
    def result: (.message.content | type) == "array" and any(.message.content[]; .type == "tool_result");
    def real: (.origin.kind // "human") == "human" and .isMeta != true
      and (text | test("^\\s*(: Firstmate operational input|<task-notification|Stop hook feedback)") | not);
    reduce (inputs | fromjson? | select(.timestamp != null and (.type == "user" or .type == "assistant"))) as $e
      ({last: null, open: false};
       if $e.type == "assistant" then (if .open then .last = ($e.timestamp | ts) else . end)
       elif ($e | result) or $e.isMeta == true then .
       elif ($e | real) then {last: ($e.timestamp | ts), open: true}
       else .open = false end)
    | .last // empty' "$1" || true
}

# --- agy (Antigravity CLI) transcript helpers -------------------------------

fm_short_memory_agy_transcript() {
  local agy_dir=${AGY_BRAIN_DIR:-$HOME/.gemini/antigravity-cli/brain}
  [ -d "$agy_dir" ] || return 1
  # shellcheck disable=SC2012 # Conversation dirs are uuid names; newest wins.
  ls -t "$agy_dir"/*/.system_generated/logs/transcript.jsonl 2>/dev/null | head -n 1
}

# shellcheck disable=SC2016 # jq program
fm_short_memory_agy_last_real_message() {  # <transcript.jsonl>
  local at
  [ -r "${1:-}" ] || return 0
  at=$(tail -n 300 "$1" 2>/dev/null | jq -Rn -r '
    def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    reduce (inputs | fromjson? | select(.created_at != null and ((.type == "USER_INPUT" and .source == "USER_EXPLICIT") or .type == "PLANNER_RESPONSE"))) as $e
      (null; ($e.created_at | ts))
    | . // empty' 2>/dev/null | tr -d '\r' || true)
  if [ -z "$at" ]; then
    at=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || true)
  fi
  [ -z "$at" ] || printf '%s\n' "$at"
}

fm_short_memory_agy_context_tokens() {  # <transcript.jsonl>
  [ -r "${1:-}" ] || return 0
  tail -n 300 "$1" 2>/dev/null | jq -R -r '
    fromjson? | select(.type == "PLANNER_RESPONSE" and (.input_tokens != null or .cache_read_tokens != null))
    | ((.input_tokens // 0) + (.cache_read_tokens // 0))' 2>/dev/null | tr -d '\r' | tail -n 1
}

# --- the captain's conversation (bin/fm-host-mirror.sh owns the mirror) ------

fm_short_memory_mirror_has() {  # <jq filter over one entry> [jq args...]
  local filter=$1
  shift
  [ -f "$STATE/.host-mirror.jsonl" ] || return 1
  jq -Rne "$@" "any(inputs | fromjson?; $filter)" "$STATE/.host-mirror.jsonl" >/dev/null 2>&1
}

# shellcheck disable=SC2016 # jq variables
fm_short_memory_replied_after() {  # <epoch>
  fm_short_memory_mirror_has '.tag == "main" and .epoch > $after and (.text | test($ack; "i") | not)' \
    --argjson after "$1" --arg ack "$FM_SHORT_MEMORY_ACK_RE"
}

# shellcheck disable=SC2016 # jq variables
fm_short_memory_told_url() {  # <url>
  fm_short_memory_mirror_has '.tag == "main" and (.text | split($url) | .[1:] | any(test("^[0-9]") | not))' \
    --arg url "$1"
}

# --- rules ------------------------------------------------------------------

fm_short_memory_captain_holds() {  # prints the ids the backlog holds for the captain
  [ -f "$DATA/backlog.md" ] || return 0
  awk '
    /^##[[:space:]]+/ { done_section = ($0 ~ /^##[[:space:]]+Done/); next }
    !done_section && /^[-*][[:space:]]/ && /hold-kind: captain/ {
      sub(/^[-*][[:space:]]+(\[[ xX]\][[:space:]]+)?(\*\*)?/, "")
      sub(/(\*\*|[[:space:]]).*/, "")
      print
    }' "$DATA/backlog.md"
}

# 0 when <task> is idle on purpose: its newest event is a captain decision or a
# declared or held wait, main has answered the captain since, and no
# instruction to the worker is unread.
fm_short_memory_task_waiting() {  # <task>
  local task=$1 status open last verb until kind mtime
  status=$STATE/$task.status
  [ -f "$status" ] || return 1
  ! compgen -G "$STATE/$task.inbox/*.msg" >/dev/null || return 1
  open=$(status_open_decisions "$status")
  case "$open" in *$'\tblocked\t'*) return 1 ;; esac
  last=$(last_status_line "$status")
  verb=$(status_line_verb "$last")
  case "$verb" in
    needs-decision)
      status_has_open_needs_decision "$status" || return 1
      kind='open captain decision'
      ;;
    captain-held) kind='captain hold' ;;
    paused)
      if until=$(status_paused_until "$last") && [ "$(date +%s)" -ge "$until" ]; then return 1; fi
      kind='declared pause'
      ;;
    done | resolved)
      fm_short_memory_captain_holds | grep -qxF "$task" || return 1
      kind='backlog captain hold'
      ;;
    *) return 1 ;;
  esac
  mtime=$(fm_path_mtime "$status") && [ -n "$mtime" ] || return 1
  fm_short_memory_replied_after "$mtime" || return 1
  FM_SHORT_MEMORY_EVIDENCE="task $task: $kind, main replied after its last status change, no unread instruction"
}

# R2: a quiet-worker notification (bin/fm-watch.sh owns the reason shapes).
fm_short_memory_rule_stale() {  # <reason>
  local rest=${1#stale: } window note metas
  window=${rest%% *}
  note=${rest#"$window"}
  note=${note# }
  case "$note" in
    '') ;;
    *demand-deep-inspection* | *'declared clearing time has passed'* | *'wait overdue'*) return 1 ;;
    '(idle '*', possible wedge, escalation '*')') ;;
    '('*'rechecked on a long cadence not a wedge'*')') ;;
    *) return 1 ;;
  esac
  metas=$(grep -lxF "window=$window" "$STATE"/*.meta 2>/dev/null)
  case "$metas" in '' | *$'\n'*) return 1 ;; esac
  metas=${metas##*/}
  fm_short_memory_task_waiting "${metas%.meta}" || return 1
  FM_SHORT_MEMORY_RULE=R2
}

# R3: a finished-worker outcome whose PR the captain was already given.
fm_short_memory_rule_outcome() {  # <row payload>
  local pr
  case "$1" in *'inactive terminal outcome awaiting captain presentation: child='*' state=done pr=http'*) ;; *) return 1 ;; esac
  pr=${1##* pr=}
  pr=${pr%% *}
  fm_short_memory_told_url "$pr" || return 1
  FM_SHORT_MEMORY_RULE=R3
  FM_SHORT_MEMORY_EVIDENCE="state done, main already gave the captain $pr"
}

# R4: a repeat reminder of a decision the captain already has.
fm_short_memory_rule_reminder() {  # <reason>
  local rest=${1#check: open decision overdue: } task key
  task=${rest%% *}
  key=${rest#* key=}
  key=${key%% *}
  status_open_decisions "$STATE/$task.status" | grep -q "^$key"$'\tneeds-decision\t' || return 1
  fm_short_memory_task_waiting "$task" || return 1
  FM_SHORT_MEMORY_RULE=R4
}

# R8: a GitHub read failure that has since recovered.
fm_short_memory_rule_blip() {  # <reason>
  local rest url
  case "$1" in 'check: '*'contributions.check.sh: contributions: observation unavailable for '*) ;; *) return 1 ;; esac
  rest=${1#*contributions.check.sh: }
  FM_SHORT_MEMORY_EVIDENCE=
  while [ -n "$rest" ]; do
    case "$rest" in 'contributions: observation unavailable for '*) ;; *) return 1 ;; esac
    rest=${rest#contributions: observation unavailable for }
    url=${rest%% *}
    cat "$DATA"/*/contributions.json 2>/dev/null \
      | jq -se --arg url "$url" '[.[].records[] | select(.url == $url)] | length > 0 and all(.error == null)' >/dev/null 2>&1 \
      || return 1
    FM_SHORT_MEMORY_EVIDENCE="${FM_SHORT_MEMORY_EVIDENCE:+$FM_SHORT_MEMORY_EVIDENCE; }read recovered for $url"
    case "$rest" in *' contributions: '*) rest="contributions: ${rest#* contributions: }" ;; *) rest= ;; esac
  done
  FM_SHORT_MEMORY_RULE=R8
}

fm_short_memory_row_rule() {  # <kind> <key> <payload>
  case "$1:$2" in
    stale:*) fm_short_memory_rule_stale "$3" ;;
    check:inactive-outcome:*) fm_short_memory_rule_outcome "$3" ;;
    check:open-decision:*) fm_short_memory_rule_reminder "$3" ;;
    check:*contributions.check.sh) fm_short_memory_rule_blip "$3" ;;
    *) return 1 ;;
  esac
}

# Captain rows of the outcome store that main has not processed.
fm_short_memory_outcomes() {
  local out verb
  for verb in unprocessed unread; do
    out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-branch-outcome.sh" "$verb" 2>/dev/null) || return 1
    printf '%s\n' "$out" | jq -r 'select(.verdict == "captain") | .seq' || return 1
  done
}

# 0 when the wake <reason> would show main nothing: it passes a rule, so does
# every queued row, and no other unseen news waits for a drain.
# Sets FM_SHORT_MEMORY_DROPS (one "rule<TAB>seq<TAB>evidence<TAB>wake" line
# each) and FM_SHORT_MEMORY_CUTOFF (the highest queued sequence, else 0).
fm_short_memory_droppable() {  # <reason>
  local reason=$1 unseen _epoch seq kind key payload
  FM_SHORT_MEMORY_DROPS=
  FM_SHORT_MEMORY_CUTOFF=0
  case "$reason" in
    *$'\n'*) return 1 ;;
    'check: rearm-resurface' | 'check: inactive-outcome') ;;
    'stale: '*) fm_short_memory_rule_stale "$reason" || return 1 ;;
    'check: open decision overdue: '*) fm_short_memory_rule_reminder "$reason" || return 1 ;;
    'check: '*) fm_short_memory_rule_blip "$reason" || return 1 ;;
    *) return 1 ;;
  esac
  ! fm_wake_branch_grant_live "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner" || return 1
  unseen=$(fm_short_memory_outcomes) && [ -z "$unseen" ] || return 1
  unseen=$(scan_unread_surface_lines "$STATE") && [ -z "$unseen" ] || return 1
  if [ -s "$FM_WAKE_QUEUE" ]; then
    while IFS=$'\t' read -r _epoch seq kind key payload; do
      case "$seq" in '' | *[!0-9]*) return 1 ;; esac
      fm_short_memory_row_rule "$kind" "$key" "$payload" || return 1
      FM_SHORT_MEMORY_DROPS+="$FM_SHORT_MEMORY_RULE"$'\t'"$seq"$'\t'"$FM_SHORT_MEMORY_EVIDENCE"$'\t'"$payload"$'\n'
      [ "$seq" -le "$FM_SHORT_MEMORY_CUTOFF" ] || FM_SHORT_MEMORY_CUTOFF=$seq
    done < "$FM_WAKE_QUEUE"
  fi
  [ -n "$FM_SHORT_MEMORY_DROPS" ] \
    || FM_SHORT_MEMORY_DROPS="R1"$'\t'"-"$'\t'"nothing queued, no unseen status or outcome"$'\t'"$reason"$'\n'
}

fm_short_memory_log_drops() {
  local line
  while IFS= read -r line; do
    [ -z "$line" ] || fm_short_memory_log "drop"$'\t'"$line"
  done <<< "$FM_SHORT_MEMORY_DROPS"
}

# --- the fresh-session reset -------------------------------------------------

# 0 when the primary is not mid-turn and its composer is provably empty.
# A backend with no native agent state is judged by the harness's busy footer.
fm_short_memory_primary_free() {  # <backend> <target>
  local screen
  # Loaded here, not in a subshell below, so the busy matcher exists.
  fm_backend_source "$1" || return 1
  case "$(fm_backend_busy_state "$1" "$2" 2>/dev/null)" in
    idle) ;;
    unknown)
      screen=$(fm_backend_capture "$1" "$2" 40 2>/dev/null) || return 1
      ! printf '%s\n' "$screen" | grep -v '^[[:space:]]*$' | tail -12 | fm_busy_lines_match claude || return 1
      ;;
    *) return 1 ;;
  esac
  [ "$(fm_backend_composer_state "$1" "$2" 2>/dev/null)" = empty ]
}

# The open items a reset must not lose, one "<kind><TAB><item>" line, sorted.
fm_short_memory_open_items() {
  local file task pr exclude
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  {
    for file in "$STATE"/*.status; do
      [ -f "$file" ] && [ "$file" != "$exclude" ] || continue
      task=${file##*/}
      status_open_decisions "$file" | awk -F '\t' -v task="${task%.status}" 'NF { print "decision\t" task ":" $1 }'
    done
    for file in "$STATE"/*.meta; do
      [ -f "$file" ] || continue
      task=${file##*/}
      printf 'task\t%s\n' "${task%.meta}"
      pr=$(sed -n 's/^pr=//p' "$file" | tail -n 1)
      [ -z "$pr" ] || printf 'pr-ready\t%s %s\n' "${task%.meta}" "$pr"
    done
    fm_short_memory_captain_holds | sed 's/^/held\t/' | tr -d '\r'
    fm_short_memory_outcomes | sed 's/^/outcome\t/'
    sed -n 's/^PROMISE:[[:space:]]*/promise\t/p' "$STATE/.short-memory-handoff.md" 2>/dev/null
  } | LC_ALL=C sort -u
}
