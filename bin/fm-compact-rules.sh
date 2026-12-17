#!/usr/bin/env bash
# fm-compact-rules.sh - Compact Instructions for Claude sessions, one log line
# per primary compaction, and the /stow reminder before one (config/compact-rules,
# config/worker-compact-rules).
# docs/configuration.md "Compaction rules" owns the gates and the contract.
#
# Usage:
#   fm-compact-rules.sh precompact    PreCompact hook: print the instructions and
#                                     record the open items
#   fm-compact-rules.sh postcompact   PostCompact hook: append the log line
#   fm-compact-rules.sh stop          Stop hook: once per session, ask main to
#                                     suggest /stow near the compaction point
#   fm-compact-rules.sh fill          session start: finish earlier log lines
#   fm-compact-rules.sh report        print the log as a table
#   fm-compact-rules.sh worker-precompact  worker PreCompact hook instructions
#   fm-compact-rules.sh worker-rules       worker SessionStart read rules
#
# The hooks read their payload on stdin, always exit 0, and do nothing without
# the config file or outside a primary home. A compaction is never blocked.
# The worker-* forms print unconditionally: bin/fm-spawn.sh registers them only
# in the workers of a home that has config/worker-compact-rules.
#
# The reminder is due when the last request's context is within
# FM_COMPACT_STOW_MARGIN of the point Claude Code compacts at: the effective
# window less FM_COMPACT_BUFFER. The window is CLAUDE_CODE_AUTO_COMPACT_WINDOW,
# else autoCompactWindow (per model first) from the project-local, project, then
# user settings. With none set there is no reminder. It is skipped in a
# secondmate home and while a /stow already ran since the last compaction.
#
# $STATE/compactions.log holds one JSON line per compaction: time, epoch,
# trigger, tokens_before, tokens_after, lost, added (open items that changed
# across the compaction), five_sections, unfiled, stow_in_progress,
# reread_old_transcript, transcript. The token counts and reread_old_transcript start as null: Claude
# Code writes the compaction record after both hooks have run, so a later `fill`
# or `report` reads them from the transcript. reread_old_transcript becomes true
# on a tool call naming the transcript file after the compaction, and false once
# the next compaction or session start passes without one.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-win-env.sh
[ ! -f "$SCRIPT_DIR/fm-win-env.sh" ] || . "$SCRIPT_DIR/fm-win-env.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LOG=$STATE/compactions.log
PENDING=$STATE/.compact-rules-pending.json
NOTED=$STATE/.compact-rules-stow-noted
# What Claude Code keeps free below its window: compaction fires there.
FM_COMPACT_BUFFER=33000
# How long before that point main is told to suggest /stow.
FM_COMPACT_STOW_MARGIN=50000

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh" || exit 0

enabled() {
  [ -f "$CONFIG/compact-rules" ] && fm_primary_scope_matches "$FM_ROOT" "$STATE"
}

# The wake library creates $STATE when sourced, so load only past the gate.
load_libs() {
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  # shellcheck source=bin/fm-short-memory-lib.sh
  . "$SCRIPT_DIR/fm-short-memory-lib.sh"
}

instructions() {  # <transcript>
  cat <<EOF
# Compact Instructions - firstmate main session

Write this summary as a brief for the remaining work, not a story. After it, the
session-start digest is printed again: open decisions, task states, the backlog,
and captain outcomes. Never copy what the digest or another durable record
already holds; point to it.

In this order, under these five headings, writing "none" under an empty one:
1. Captain's open asks: each request or question from the captain that is not yet
   answered or done. Quote the captain's words and name the project and task.
   List a captain question already answered as "answered: <one line>" only if the
   answer changed a decision, so the next turn can tell answered from unanswered.
2. Promises: each thing main told the captain it would do and has not done yet
   ("merge once checks are green", "tell you when X lands"), one line each.
3. Unfiled rulings, preferences and lessons: captain instructions, preferences
   expressed in passing, and lessons learned this session that are not yet in a
   backlog note, captain hold, data/captain.md, or data/learnings.md.
   Quote them and mark each line UNFILED.
4. Live work, one line per task: task id, what it waits on, the next step main
   owes, and its PR URL if any. Do not restate worker state; write
   "check current state".
5. Now: what this turn was doing and its next step.

Drop: finished tasks (merged, cleaned up, or reported). Keep at most their id and
where the deliverable lives (report path or PR URL). Also drop notifications that
changed nothing, tool output, file contents, digests, status lines, and questions
that went nowhere and were never reopened.

End with these two lines:
"First action: file every UNFILED line into its durable record."
"Earlier conversation: $1 - read it only if a needed detail is missing."
EOF
}

worker_instructions() {  # <transcript>
  cat <<EOF
# Compact Instructions

Write the summary as a brief for the remaining work, not a narrative of what happened. Three parts, in this order:

1. **The task**: the input task verbatim or as near verbatim as possible. Copy requirements and constraints word for word; never paraphrase numbers, paths, names or limits.
2. **Now**: what you are doing at this moment, your intentions, and the concrete next steps.
3. **What the remaining work needs**: the decomposed plan with each item marked done / in progress / not started; the "done when" requirements and which are already verified (with the command that verified them); decisions made and why, one line each; pointers to files (path and line or symbol) that hold the details; processes you started that still need stopping.

Leave out history that no longer matters: dead ends, file contents, command output. Anything on disk can be re-read, so point to it instead of copying it.

End the summary with this line:
"Full transcript of this session: $1 - read it only if a detail you really need is missing."
EOF
}

worker_rules() {
  cat <<'EOF'
# Working in a small context window

This session has a small context window: one oversized turn overflows it.
- Locate with `rg` first, then Read only the lines you need (offset/limit, about 150 lines at most). Never print a whole large file or several files at once.
- One read or long command per turn; no parallel reads.
- Cap command output (`| tail -30`).
- After a compaction, do not re-read what the summary already records.
EOF
}

# Print "open" for a /stow with no finished turn after it, "done" once one
# followed, "none" without a /stow since the last compaction.
stow_state() {  # <transcript>
  [ -r "$1" ] || { echo none; return 0; }
  tail -c 2000000 "$1" | jq -Rrn 'reduce (inputs | fromjson?) as $r ("none";
    if $r.subtype? == "compact_boundary" then "none"
    elif ($r.type? == "user" and ((($r.message.content? | strings) // "") | contains("<command-name>/stow</command-name>")))
      or ($r.type? == "assistant" and any($r.message.content? | arrays | .[];
            .type? == "tool_use" and .name == "Skill" and .input.skill == "stow")) then "open"
    elif . == "open" and $r.message.stop_reason? == "end_turn" then "done"
    else . end)' 2>/dev/null
}

# The configured auto-compaction window for <model>, or nothing.
effective_window() {  # <model>
  local file window=${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}
  case "$window" in
    '' | *[!0-9]*) ;;
    *) printf '%s\n' "$window"; return 0 ;;
  esac
  for file in "$FM_ROOT/.claude/settings.local.json" "$FM_ROOT/.claude/settings.json" \
    "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"; do
    [ -r "$file" ] || continue
    window=$(jq -r --arg m "$1" '.modelSettings[$m].autoCompactWindow // .autoCompactWindow // empty | numbers' "$file" 2>/dev/null)
    [ -z "$window" ] || { printf '%s\n' "$window"; return 0; }
  done
}

stow_note() {  # <payload>
  local transcript sid tokens model window point pct=${CLAUDE_AUTOCOMPACT_PCT_OVERRIDE:-}
  ! fm_root_is_secondmate_home "$FM_ROOT" || return 0
  transcript=$(jq -r '.transcript_path // empty' <<<"$1" 2>/dev/null)
  sid=$(jq -r '.session_id // empty' <<<"$1" 2>/dev/null)
  [ -n "$sid" ] && [ -r "$transcript" ] || return 0
  ! grep -qxF "$sid" "$NOTED" 2>/dev/null || return 0
  # shellcheck source=bin/fm-warm-compact-lib.sh
  . "$SCRIPT_DIR/fm-warm-compact-lib.sh"
  tokens=$(fm_warm_compact_context_tokens "$transcript")
  [ -n "$tokens" ] || return 0
  model=$(tail -n 400 "$transcript" | jq -R -r 'fromjson? | select(.type? == "assistant") | .message.model // empty
    | select(startswith("<") | not)' 2>/dev/null | tail -n 1)
  window=$(effective_window "${model%%\[*}")
  [ -n "$window" ] || return 0
  point=$((window - FM_COMPACT_BUFFER))
  case "$pct" in
    '' | *[!0-9]*) ;;
    *) [ $((window * pct / 100)) -ge "$point" ] || point=$((window * pct / 100)) ;;
  esac
  [ "$tokens" -ge $((point - FM_COMPACT_STOW_MARGIN)) ] || return 0
  [ "$(stow_state "$transcript")" = none ] || return 0
  # Unrecorded, the note would block every later turn end, so record it first.
  printf '%s\n' "$sid" >> "$NOTED" || return 0
  jq -nc --arg reason "fm-compact-rules: context is $tokens tokens and auto-compaction fires near $point. Tell the captain that and suggest running /stow now, so lessons and preferences are filed before the summary. Do not run /stow yourself." \
    '{decision: "block", reason: $reason}'
}

# Run <command...> while holding the log's lock.
locked() {
  local rc
  fm_lock_acquire_wait_max "$LOG.lock" 10 || return 1
  "$@"
  rc=$?
  fm_lock_release "$LOG.lock"
  return "$rc"
}

# Complete each log line from its transcript. With <final> = true the earlier
# sessions and compaction windows are over, so "not read yet" means not read.
fill_rows() {  # <final>
  local final=$1 line transcript epoch seen tmp
  [ -s "$LOG" ] || return 0
  tmp=$(mktemp "$LOG.XXXXXX") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    transcript=$(jq -r 'select(.tokens_before == null or .reread_old_transcript == null) | .transcript // empty' <<<"$line" 2>/dev/null)
    if [ -n "$transcript" ] && [ -r "$transcript" ]; then
      epoch=$(jq -r '.epoch' <<<"$line")
      # s: 0 before this row's compaction record, 1 after it, 2 past the next.
      seen=$(jq -Rnc --argjson epoch "$epoch" --arg name "${transcript##*/}" '
        reduce (inputs | fromjson?) as $r ({s: 0};
          if $r.subtype? == "compact_boundary" then
            if .s == 0 and ($r.timestamp | sub("\\.[0-9]+"; "") | fromdateiso8601) >= $epoch then
              {s: 1, read: false, before: $r.compactMetadata.preTokens, after: $r.compactMetadata.postTokens}
            elif .s == 1 then .s = 2 else . end
          elif .s == 1 and any($r.message.content? | arrays | .[] | select(.type? == "tool_use") | .input | tostring; contains($name)) then
            .read = true
          else . end)' "$transcript" 2>/dev/null)
      [ -z "$seen" ] || line=$(jq -c --argjson seen "$seen" --argjson final "$final" '
        if $seen.s == 0 then . else
          .tokens_before = $seen.before | .tokens_after = $seen.after
          | if .reread_old_transcript != null then .
            elif $seen.read then .reread_old_transcript = true
            elif $final or $seen.s == 2 then .reread_old_transcript = false
            else . end
        end' <<<"$line")
    fi
    printf '%s\n' "$line"
  done < "$LOG" > "$tmp"
  mv -f "$tmp" "$LOG"
}

# True when every one of the five headings starts a line of the summary.
five_sections() {  # <summary>
  local name
  for name in "(captain[^ ]* )?open asks" promises unfiled "live work" "now[[:space:]]*([:*(-]|$)"; do
    grep -qiE "^[[:space:]#*>0-9.)-]*$name" <<<"$1" || return 1
  done
}

append_row() {  # <row>
  printf '%s\n' "$1" >> "$LOG"
}

pre_compact() {  # <payload>
  local transcript open stowing=false
  transcript=$(jq -r '.transcript_path // empty' <<<"$1" 2>/dev/null)
  instructions "${transcript:-(transcript path not reported)}"
  load_libs
  # Every earlier line's window closes with this compaction.
  locked fill_rows true
  open=$(fm_short_memory_open_items)
  [ "$(stow_state "$transcript")" != open ] || stowing=true
  jq -n --argjson epoch "$(date +%s)" --arg transcript "$transcript" --arg open "$open" --argjson stow "$stowing" \
    '{epoch: $epoch, transcript: $transcript, stow: $stow, open: ($open | split("\n") | map(select(. != "")))}' \
    > "$PENDING"
}

post_compact() {  # <payload>
  local summary transcript trigger sections=false unfiled now before='null' row
  load_libs
  transcript=$(jq -r '.transcript_path // empty' <<<"$1")
  trigger=$(jq -r '.trigger // "unknown"' <<<"$1")
  summary=$(jq -r '.compact_summary // empty' <<<"$1")
  ! five_sections "$summary" || sections=true
  unfiled=$(grep UNFILED <<<"$summary" | grep -cv 'file every UNFILED')
  now=$(fm_short_memory_open_items)
  if [ -f "$PENDING" ]; then
    before=$(jq -c --arg transcript "$transcript" 'select(.transcript == $transcript)' "$PENDING")
    [ -n "$before" ] || before=null
    rm -f "$PENDING"
  fi
  row=$(jq -nc --argjson before "$before" --arg now "$now" --arg trigger "$trigger" \
    --argjson sections "$sections" --argjson unfiled "$unfiled" --arg transcript "$transcript" '
    ($now | split("\n") | map(select(. != ""))) as $now
    # Without the PreCompact record, look a few seconds back for the boundary.
    | ($before.epoch // (now | floor) - 5) as $epoch
    | {time: ($epoch | todate), epoch: $epoch, trigger: $trigger,
       tokens_before: null, tokens_after: null,
       lost: (if $before then $before.open - $now else null end),
       added: (if $before then $now - $before.open else null end),
       five_sections: $sections, unfiled: $unfiled, stow_in_progress: $before.stow,
       reread_old_transcript: null, transcript: $transcript}') || return 0
  locked append_row "$row"
}

report() {
  if [ ! -s "$LOG" ]; then
    echo "no compactions recorded in $LOG"
    return 0
  fi
  load_libs
  locked fill_rows false
  jq -r '
    def cell: if . == null then "-" elif . == true then "yes" elif . == false then "no" else tostring end;
    [.time, .trigger, .tokens_before, .tokens_after, (.lost | if . then length else . end),
     (.added | if . then length else . end), .five_sections, .unfiled, .stow_in_progress, .reread_old_transcript]
    | map(cell) | @tsv' "$LOG" \
    | awk -F '\t' 'BEGIN { f = "%-20s  %-7s  %8s  %8s  %4s  %5s  %8s  %7s  %4s  %6s\n"
        printf f, "time", "trigger", "before", "after", "lost", "added", "sections", "unfiled", "stow", "reread" }
      { printf f, $1, $2, $3, $4, $5, $6, $7, $8, $9, $10 }'
  jq -r '.time as $t | (.lost // [] | .[] | "lost  \($t)  \(.)"), (.added // [] | .[] | "added \($t)  \(.)")' "$LOG" | tr '\t' ' '
}

parse_window_tokens() {  # <e.g. 300K | 1M | 300000>
  local raw=${1:-} num
  case "$raw" in
    *[Kk]) num=${raw%[Kk]}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; echo $((num * 1000)) ;;
    *[Mm]) num=${raw%[Mm]}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; echo $((num * 1000000)) ;;
    ''|*[!0-9]*) return 1 ;;
    *) echo "$raw" ;;
  esac
}

agy_stow_note() {  # <agy stop hook payload>
  local cid agy_dir transcript tokens win_raw window point
  enabled || return 0
  cid=$(printf '%s' "$1" | jq -r '.conversationId // empty' 2>/dev/null | tr -d '\r' || true)
  [ -n "$cid" ] || return 0
  [ ! -f "$NOTED" ] || [ "$(cat "$NOTED" 2>/dev/null || true)" != "$cid" ] || return 0
  agy_dir=${AGY_BRAIN_DIR:-$HOME/.gemini/antigravity-cli/brain}
  transcript="$agy_dir/$cid/.system_generated/logs/transcript.jsonl"
  [ -r "$transcript" ] || return 0
  tokens=$(tail -n 200 "$transcript" 2>/dev/null | jq -R -r 'fromjson? | select(.type == "PLANNER_RESPONSE" and (.input_tokens != null or .cache_read_tokens != null)) | ((.input_tokens // 0) + (.cache_read_tokens // 0))' 2>/dev/null | tr -d '\r' | tail -n 1)
  case "$tokens" in ''|*[!0-9]*) return 0 ;; esac
  win_raw=${AGY_CLI_AUTO_COMPACT_OVERRIDE:-}
  if [ -z "$win_raw" ] && [ -f "$CONFIG/agy-lean" ]; then
    win_raw=$(sed -n 's/^[[:space:]]*window[[:space:]]*=[[:space:]]*\([0-9A-Za-z]*\).*/\1/p' "$CONFIG/agy-lean" | tail -n 1 || true)
  fi
  window=$(parse_window_tokens "${win_raw:-300K}") || return 0
  point=$((window - FM_COMPACT_BUFFER))
  [ "$point" -gt "$FM_COMPACT_STOW_MARGIN" ] || return 0
  [ "$tokens" -ge $((point - FM_COMPACT_STOW_MARGIN)) ] || return 0
  mkdir -p "$STATE" 2>/dev/null || true
  printf '%s\n' "$cid" > "$NOTED"
  jq -nc --arg reason "fm-compact-rules: context is $tokens tokens and auto-compaction fires near $point (${window} window). Suggest /stow to the captain before continuing." \
    '{decision:"continue",reason:$reason}'
}

case "$#:${1:-}" in
  1:worker-precompact)
    worker_instructions "$(jq -r '.transcript_path // "(path not reported)"' 2>/dev/null)"
    exit 0
    ;;
  1:worker-rules) worker_rules ;;
  1:agy-instructions)
    enabled || exit 0
    instructions "(active agy transcript)"
    exit 0
    ;;
  1:agy-stop)
    enabled || exit 0
    command -v jq >/dev/null 2>&1 || exit 0
    payload=$(cat 2>/dev/null || true)
    agy_stow_note "$payload"
    exit 0
    ;;
  1:precompact | 1:postcompact | 1:stop)
    [ -z "${GROK_AGENT:-}${GROK_HOOK_EVENT:-}" ] || exit 0
    enabled || exit 0
    command -v jq >/dev/null 2>&1 || exit 0
    payload=$(cat 2>/dev/null || true)
    ! fm_hook_payload_is_foreign_host "$payload" || exit 0
    case "$1" in
      precompact) pre_compact "$payload" ;;
      postcompact) post_compact "$payload" ;;
      stop) stow_note "$payload" ;;
    esac
    exit 0
    ;;
  1:fill)
    { enabled && command -v jq >/dev/null 2>&1; } || exit 0
    load_libs
    locked fill_rows true
    exit 0
    ;;
  1:report) report ;;
  *) echo "usage: fm-compact-rules.sh precompact|postcompact|stop|agy-stop|agy-instructions|fill|report|worker-precompact|worker-rules" >&2; exit 2 ;;
esac
