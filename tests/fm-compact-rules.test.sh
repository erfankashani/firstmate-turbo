#!/usr/bin/env bash
# config/compact-rules: the compaction hooks act only in an opted-in primary
# home, log one line per compaction, and the report reads that log.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-compact-rules)
PRIMARY="$TMP_ROOT/primary"
WORKER="$TMP_ROOT/worker"
TRANSCRIPT="$TMP_ROOT/session-1.jsonl"
LOG="$PRIMARY/state/compactions.log"

mkdir -p "$PRIMARY/bin" "$PRIMARY/state" "$PRIMARY/config" "$PRIMARY/data"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q
git -C "$PRIMARY" -c user.name=f -c user.email=f@example.test -c commit.gpgsign=false \
  commit -q --allow-empty -m fixture
git -C "$PRIMARY" worktree add -q "$WORKER"
mkdir -p "$WORKER/bin" "$WORKER/state" "$WORKER/config"
printf '# fixture\n' > "$WORKER/AGENTS.md"
: > "$WORKER/config/compact-rules"

# rules <root> <subcommand> [env assignments...]; the payload is on stdin.
rules() {
  local root=$1 sub=$2
  shift 2
  env -u GROK_AGENT -u GROK_HOOK_EVENT -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$root" "$@" bash "$ROOT/bin/fm-compact-rules.sh" "$sub"
}

payload() {  # [jq object to merge]
  local extra='{}'
  [ -z "${1:-}" ] || extra=$1
  jq -nc --arg t "$TRANSCRIPT" "{session_id: \"s1\", transcript_path: \$t, trigger: \"auto\"} + $extra"
}

post() {  # <summary>
  payload "{compact_summary: $(jq -n --arg s "$1" '$s')}" | rules "$PRIMARY" postcompact
}

boundary() {  # <before> <after>
  jq -nc --argjson b "$1" --argjson a "$2" --argjson now "$(date +%s)" \
    '{type:"system",subtype:"compact_boundary",timestamp:($now|todate),compactMetadata:{preTokens:$b,postTokens:$a}}' \
    >> "$TRANSCRIPT"
}

read_of() {  # <path>
  jq -nc --arg p "$1" '{type:"assistant",message:{content:[{type:"tool_use",name:"Read",input:{file_path:$p}}]}}' \
    >> "$TRANSCRIPT"
}

field() {  # <line number> <jq filter>
  sed -n "$1p" "$LOG" | jq -rc "$2"
}

SUMMARY='## 1. Captain'"'"'s open asks
none
**Promises:** none
3. Unfiled rulings, preferences and lessons
- UNFILED: "use tabs"
- UNFILED: "ask before merging"
### Live work
none
Now: waiting.
First action: file every UNFILED line into its durable record.'

test_off_without_the_switch() {
  local out
  rm -f "$PRIMARY/config/compact-rules"
  out=$(payload | rules "$PRIMARY" precompact) || fail "precompact must exit 0"
  assert_equals "" "$out" "switch off printed instructions"
  post "$SUMMARY" || fail "postcompact must exit 0"
  rules "$PRIMARY" fill </dev/null || fail "fill must exit 0"
  assert_equals "" "$(ls -A "$PRIMARY/state")" "switch off wrote state"
  pass "compaction rules: without config/compact-rules nothing changes"
}

test_primary_only() {
  local out
  : > "$PRIMARY/config/compact-rules"
  out=$(payload | rules "$WORKER" precompact)
  assert_equals "" "$out" "a worker worktree got the instructions"
  out=$(payload | rules "$PRIMARY" precompact GROK_AGENT=1)
  assert_equals "" "$out" "grok got the instructions"
  out=$(payload '{cursor_version: "1"}' | rules "$PRIMARY" precompact)
  assert_equals "" "$out" "cursor got the instructions"
  assert_equals "" "$(ls -A "$WORKER/state")" "a worker wrote state"
  pass "compaction rules: silent in a worker worktree and under other harnesses"
}

test_instructions() {
  local out
  : > "$PRIMARY/config/compact-rules"
  out=$(payload | rules "$PRIMARY" precompact)
  assert_contains "$out" "# Compact Instructions - firstmate main session" "heading"
  assert_contains "$out" "lessons learned this session" "unfiled lessons"
  assert_contains "$out" '"answered: <one line>"' "answered questions"
  assert_equals "Earlier conversation: $TRANSCRIPT - read it only if a needed detail is missing." \
    "$(printf '%s' "$out" | tail -n 1 | tr -d '"')" "transcript line"
  [ "${#out}" -lt 10000 ] || fail "instructions are ${#out} characters; the hook cap is 10000"
  pass "compaction rules: the primary gets the instructions with its transcript path"
}

test_log_and_report() {
  local out
  rm -rf "$PRIMARY/state"/* "$TRANSCRIPT"
  : > "$PRIMARY/config/compact-rules"
  : > "$TRANSCRIPT"
  printf 'window=a\n' > "$PRIMARY/state/kept.meta"
  printf 'window=b\n' > "$PRIMARY/state/gone.meta"
  payload | rules "$PRIMARY" precompact >/dev/null
  rm "$PRIMARY/state/gone.meta"
  printf 'window=c\n' > "$PRIMARY/state/new.meta"
  post "$SUMMARY" || fail "postcompact must exit 0"
  assert_equals 'auto ["task\tgone"] ["task\tnew"] true 2 null null' \
    "$(field 1 '"\(.trigger) \(.lost|tojson) \(.added|tojson) \(.five_sections) \(.unfiled) \(.tokens_before) \(.reread_old_transcript)"')" \
    "log line"

  boundary 210000 18000
  out=$(rules "$PRIMARY" report </dev/null)
  assert_equals "210000 18000 null" "$(field 1 '"\(.tokens_before) \(.tokens_after) \(.reread_old_transcript)"')" \
    "tokens filled while the window is open"
  assert_contains "$out" "trigger" "report header"
  assert_contains "$out" "210000" "report tokens"
  assert_contains "$out" "lost  $(field 1 .time)  task gone" "report lost item"

  read_of /elsewhere/notes.md
  rules "$PRIMARY" fill </dev/null
  assert_equals false "$(field 1 .reread_old_transcript)" "session start closes an unread window"
  pass "compaction rules: one log line, tokens from the transcript, and the report"
}

test_reread_and_missing_sections() {
  rm -rf "$PRIMARY/state"/* "$TRANSCRIPT"
  : > "$PRIMARY/config/compact-rules"
  : > "$TRANSCRIPT"
  payload | rules "$PRIMARY" precompact >/dev/null
  post 'A story about what happened. Nothing was filed.'
  assert_equals "false 0" "$(field 1 '"\(.five_sections) \(.unfiled)"')" "a summary without the headings"
  boundary 100 10
  read_of "$TRANSCRIPT"
  # The next compaction finishes the earlier line; its own window stays apart.
  sleep 1
  payload | rules "$PRIMARY" precompact >/dev/null
  assert_equals true "$(field 1 .reread_old_transcript)" "a read after the compaction"
  post "$SUMMARY"
  boundary 200 20
  rules "$PRIMARY" fill </dev/null
  assert_equals "200 false" "$(field 2 '"\(.tokens_before) \(.reread_old_transcript)"')" \
    "the earlier read does not count for the later compaction"
  pass "compaction rules: an old-transcript read is charged to its own compaction"
}

# turn <tokens> [stop_reason]: one assistant request of that context size.
turn() {
  jq -nc --argjson n "$1" --arg stop "${2:-end_turn}" \
    '{type:"assistant",message:{model:"claude-opus-5-5",stop_reason:$stop,usage:{input_tokens:$n},content:[]}}' \
    >> "$TRANSCRIPT"
}

stow_command() {
  jq -nc '{type:"user",message:{content:"<command-name>/stow</command-name>"}}' >> "$TRANSCRIPT"
}

stop_hook() {  # [session id] [env assignments...]
  local sid=${1:-s1}
  [ $# -eq 0 ] || shift
  payload "{session_id: \"$sid\"}" | rules "$PRIMARY" stop \
    HOME="$TMP_ROOT/user" CLAUDE_CONFIG_DIR="$TMP_ROOT/user" "$@"
}

test_stow_reminder() {
  local out
  rm -rf "$PRIMARY/state"/* "$PRIMARY/config/compact-rules" "$TRANSCRIPT"
  mkdir -p "$TMP_ROOT/user"
  printf '{"autoCompactWindow":900000,"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":300000}}}\n' \
    > "$TMP_ROOT/user/settings.json"
  turn 216999
  assert_equals "" "$(stop_hook s1 CLAUDE_CODE_AUTO_COMPACT_WINDOW=)" "no switch, no reminder"
  : > "$PRIMARY/config/compact-rules"
  assert_equals "" "$(stop_hook s1 CLAUDE_CODE_AUTO_COMPACT_WINDOW=)" "quiet below the margin"
  turn 217000
  out=$(stop_hook s1 CLAUDE_CODE_AUTO_COMPACT_WINDOW=)
  assert_equals block "$(jq -r .decision <<<"$out")" "due at window - 33k - 50k"
  assert_contains "$out" "near 267000" "the per-model window sets the point"
  assert_contains "$out" "/stow" "the reminder names /stow"
  assert_equals "" "$(stop_hook s1 CLAUDE_CODE_AUTO_COMPACT_WINDOW=)" "once per session"
  assert_equals "" "$(stop_hook s2 CLAUDE_CODE_AUTO_COMPACT_WINDOW=400000)" "the env window wins"
  assert_contains "$(stop_hook s3 CLAUDE_CODE_AUTO_COMPACT_WINDOW= CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=40)" \
    "near 120000" "a percentage override lowers the point"
  stow_command
  turn 217000
  assert_equals "" "$(stop_hook s4 CLAUDE_CODE_AUTO_COMPACT_WINDOW=)" "quiet once /stow ran"
  printf '{}\n' > "$TMP_ROOT/user/settings.json"
  boundary 250000 20000
  turn 250000
  assert_equals "" "$(stop_hook s5 CLAUDE_CODE_AUTO_COMPACT_WINDOW=)" "no window, no reminder"
  printf 'sm1\n' > "$PRIMARY/.fm-secondmate-home"
  assert_equals "" "$(stop_hook s6 CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000)" "not in a secondmate home"
  rm "$PRIMARY/.fm-secondmate-home"
  assert_equals block "$(stop_hook s6 CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000 | jq -r .decision)" \
    "due again in a new session"
  pass "compaction rules: one /stow reminder before the compaction point"
}

test_stow_in_progress() {
  rm -rf "$PRIMARY/state"/* "$TRANSCRIPT"
  : > "$PRIMARY/config/compact-rules"
  : > "$TRANSCRIPT"
  stow_command
  turn 100 tool_use
  payload | rules "$PRIMARY" precompact >/dev/null
  post "$SUMMARY"
  assert_equals true "$(field 1 .stow_in_progress)" "compaction inside a /stow turn"
  turn 100
  payload | rules "$PRIMARY" precompact >/dev/null
  post "$SUMMARY"
  assert_equals false "$(field 2 .stow_in_progress)" "compaction after /stow finished"
  pass "compaction rules: the log records a /stow in progress"
}

test_worker_forms() {
  local out
  out=$(payload | rules "$WORKER" worker-precompact)
  assert_contains "$out" "# Compact Instructions" "worker instructions"
  assert_contains "$out" "Full transcript of this session: $TRANSCRIPT" "the real transcript path"
  assert_contains "$(rules "$WORKER" worker-rules </dev/null)" \
    "# Working in a small context window" "worker read rules"
  pass "compaction rules: the worker forms print in a worktree without the primary switch"
}

test_tracked_registration() {
  local event sub command out
  : > "$PRIMARY/config/compact-rules"
  for event in PreCompact:precompact PostCompact:postcompact Stop:stop; do
    sub=${event#*:}
    event=${event%:*}
    command=$(jq -r --arg e "$event" '.hooks[$e][].hooks[].command | select(contains("fm-compact-rules"))' \
      "$ROOT/.claude/settings.json")
    assert_contains "$command" "fm-compact-rules.sh $sub" "$event registration"
    out=$(payload | env GROK_AGENT=1 CLAUDE_PROJECT_DIR="$ROOT" sh -c "$command") || fail "$event under grok"
    assert_equals "" "$out" "$event is not inert under grok"
  done
  pass "tracked Claude settings register the compaction hooks, inert under grok"
}

fm_test_run \
  test_off_without_the_switch \
  test_primary_only \
  test_instructions \
  test_log_and_report \
  test_reread_and_missing_sections \
  test_stow_reminder \
  test_stow_in_progress \
  test_worker_forms \
  test_tracked_registration
