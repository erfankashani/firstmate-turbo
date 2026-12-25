#!/usr/bin/env bash
# config/short-memory: each script rule drops only what it can prove empty, and
# a fresh-session reset records the open items, clears, hands over, and logs a
# loss. The backend calls are stubbed; the rules and records are the real ones.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-short-memory)
export FM_HOME="$TMP_ROOT/home" FM_STATE_OVERRIDE="$TMP_ROOT/home/state" FM_DATA_OVERRIDE="$TMP_ROOT/home/data" \
  FM_CONFIG_OVERRIDE="$TMP_ROOT/home/config" FM_SHORT_MEMORY_POLL=0.05 FM_SHORT_MEMORY_FREE_WAIT=1 \
  FM_SHORT_MEMORY_NOTE_WAIT=2 FM_SHORT_MEMORY_START_WAIT=0
unset TMUX TMUX_PANE FM_SUPERVISION_ACTOR

# shellcheck source=bin/fm-short-memory.sh
. "$ROOT/bin/fm-short-memory.sh"

PR=https://github.com/o/r/pull/12

fresh_home() {
  rm -rf "$FM_HOME"
  mkdir -p "$STATE" "$DATA" "$CONFIG"
  : > "$CONFIG/short-memory"
}

row() {  # <kind> <key> <payload>
  fm_wake_append "$1" "$2" "$3" || fail "fixture: could not queue a wake"
}

said() {  # <captain|main> <text> [epoch]; by default later than every status write in a case
  jq -cn --arg tag "$1" --arg text "$2" --argjson epoch "${3:-$(($(date +%s) + 600))}" \
    '{seq:1,epoch:$epoch,key:"k",id:"",tag:$tag,text:$text}' >> "$STATE/.host-mirror.jsonl"
}

worker() {  # <status line...>
  printf 'window=fm-demo\nharness=claude\n' > "$STATE/demo.meta"
  printf '%s\n' "$@" > "$STATE/demo.status"
}

drops() {  # <rule> <reason> <label>
  fm_short_memory_droppable "$2" || fail "$3: the wake was kept"
  assert_contains "$FM_SHORT_MEMORY_DROPS" "$1"$'\t' "$3: wrong rule"
}

keeps() {  # <reason> <label>
  ! fm_short_memory_droppable "$1" || fail "$2: the wake was dropped: $FM_SHORT_MEMORY_DROPS"
}

test_switch_file() {
  fresh_home
  printf 'rules=off\nfresh=maybe\nidle-seconds=60\nmin-context-tokens=abc\n' > "$CONFIG/short-memory"
  fm_short_memory_config "$CONFIG" || fail "the switch file was not read"
  assert_equals "off on 60 100000" \
    "$FM_SHORT_MEMORY_RULES $FM_SHORT_MEMORY_FRESH $FM_SHORT_MEMORY_IDLE $FM_SHORT_MEMORY_MIN" "parsed settings"
  assert_equals "150000 900 3" \
    "$FM_SHORT_MEMORY_BUSY_TOKENS $FM_SHORT_MEMORY_BUSY_QUIET $FM_SHORT_MEMORY_BUSY_TASKS" "busy-day defaults"
  printf 'busy-context-tokens=200000\nbusy-quiet-seconds=600\nbusy-finished-tasks=5\n' > "$CONFIG/short-memory"
  fm_short_memory_config "$CONFIG" || fail "the busy settings were not read"
  assert_equals "200000 600 5" \
    "$FM_SHORT_MEMORY_BUSY_TOKENS $FM_SHORT_MEMORY_BUSY_QUIET $FM_SHORT_MEMORY_BUSY_TASKS" "busy-day settings"
  rm "$CONFIG/short-memory"
  ! fm_short_memory_config "$CONFIG" || fail "an absent file must leave the home off"
  pass "short memory: optional lines, with unusable values keeping their defaults"
}

test_r1_empty_rearm() {
  fresh_home
  drops R1 'check: rearm-resurface' "R1 empty queue"
  assert_equals 0 "$FM_SHORT_MEMORY_CUTOFF" "R1 cutoff"
  keeps $'check: rearm-resurface\nsignal: x' "R1 more than one reason"
  keeps 'heartbeat' "a heartbeat"
  keeps 'check: warm window: demo closed' "an unknown check"
  row signal demo 'signal: demo.status'
  keeps 'check: rearm-resurface' "R1 with a queued signal"
  fresh_home
  FM_STATE_OVERRIDE="$STATE" bash "$ROOT/bin/fm-branch-outcome.sh" append --task demo --verdict captain \
    --summary 'PR is ready' >/dev/null || fail "fixture: could not record an outcome"
  keeps 'check: rearm-resurface' "R1 with an unseen captain outcome"
  pass "short memory: R1 drops only a re-arm check with nothing queued or unseen"
}

test_r2_quiet_worker() {
  local stale='stale: fm-demo'
  fresh_home
  worker 'needs-decision [key=fmt]: which format?'
  row stale fm-demo "$stale"
  keeps "$stale" "R2 before main told the captain"
  said main 'Captain, shipshape.'
  keeps "$stale" "R2 after a bare acknowledgement"
  said main 'Which format should the export use?'
  drops R2 "$stale" "R2 open decision"
  drops R2 'stale: fm-demo (idle 300s, possible wedge, escalation 2)' "R2 wedge form"
  keeps 'stale: fm-demo (idle 300s, demand-deep-inspection)' "R2 deep inspection"
  keeps 'stale: fm-demo (unread firstmate instruction: 001)' "R2 unread reason"
  keeps 'stale: fm-other' "R2 unknown window"
  mkdir -p "$STATE/demo.inbox"
  : > "$STATE/demo.inbox/001.msg"
  keeps "$stale" "R2 unread instruction"
  rm "$STATE/demo.inbox/001.msg"
  worker 'blocked [key=net]: no network'
  keeps "$stale" "R2 blocker"
  worker 'paused: waiting on CI until 2000-01-01T00:00Z'
  keeps "$stale" "R2 pause past its time"
  worker 'paused: waiting on CI'
  drops R2 "$stale" "R2 declared pause"
  worker 'failed: tests'
  keeps "$stale" "R2 failure"
  pass "short memory: R2 drops a quiet-worker check only for a wait main already presented"
}

test_r3_finished_worker() {
  local payload="check: inactive terminal outcome awaiting captain presentation: child=demo state=done pr=$PR"
  fresh_home
  row check inactive-outcome:abc "$payload"
  keeps 'check: inactive-outcome' "R3 before main gave the PR"
  said main "Ready for review: ${PR}3"
  keeps 'check: inactive-outcome' "R3 a different PR number"
  said main "Ready for review: $PR."
  drops R3 'check: inactive-outcome' "R3 PR already given"
  fresh_home
  said main "Ready for review: $PR"
  row check inactive-outcome:abc "${payload/state=done/state=failed}"
  keeps 'check: inactive-outcome' "R3 failure"
  pass "short memory: R3 drops a finished-worker check only for a PR already given"
}

test_r4_repeat_reminder() {
  local reason='check: open decision overdue: demo key=fmt age=1900s'
  fresh_home
  worker 'needs-decision [key=fmt]: which format?'
  row check open-decision:demo:fmt "$reason"
  keeps "$reason" "R4 before main told the captain"
  said main 'Which format should the export use?'
  drops R4 "$reason" "R4 repeat"
  keeps "${reason/key=fmt/key=other}" "R4 a decision that is not open"
  pass "short memory: R4 drops a repeat reminder of a presented decision"
}

test_r8_recovered_blip() {
  local url=https://github.com/o/r/issues/3 reason
  reason="check: $STATE/contributions.check.sh: contributions: observation unavailable for $url - HTTP 502"
  fresh_home
  mkdir -p "$DATA/demo"
  row check "$STATE/contributions.check.sh" "$reason"
  printf '{"records":[{"url":"%s","error":"HTTP 502"}]}\n' "$url" > "$DATA/demo/contributions.json"
  keeps "$reason" "R8 still failing"
  printf '{"records":[{"url":"%s","error":null}]}\n' "$url" > "$DATA/demo/contributions.json"
  drops R8 "$reason" "R8 recovered"
  keeps "$reason contributions: new review for $url" "R8 mixed with news"
  pass "short memory: R8 drops a GitHub blip only after a good later read"
}

# --- reset -------------------------------------------------------------------

BUSY=idle
COMPOSER=empty
NOTE_TEXT=
CAPTAIN_INTERRUPTS=0
SCREEN=
fm_backend_busy_state() { printf '%s' "$BUSY"; }
fm_backend_composer_state() { printf '%s' "$COMPOSER"; }
fm_backend_capture() { printf '%s\n' "$SCREEN"; }
fm_backend_send_text_submit() {
  printf '%s\n' "$3" >> "$TMP_ROOT/sent"
  case "$3" in
    /clear) ;;
    *)
      [ -z "$NOTE_TEXT" ] || printf '%s\n' "$NOTE_TEXT" > "$NOTE"
      [ "$CAPTAIN_INTERRUPTS" -eq 0 ] || said captain 'wait, one more thing'
      ;;
  esac
  printf 'empty'
}

reset_home() {
  fresh_home
  : > "$TMP_ROOT/sent"
  BUSY=idle COMPOSER=empty CAPTAIN_INTERRUPTS=0
  NOTE_TEXT=$'Waiting on the export decision.\nPROMISE: send the numbers tonight'
  worker 'needs-decision [key=fmt]: which format?'
  printf 'pr=%s\n' "$PR" >> "$STATE/demo.meta"
  printf '## Queued\n- [ ] pick-name - Pick a name (hold: captain) (hold-kind: captain)\n- [ ] ready-one - Ready one (repo: x) (kind: ship)\n- [ ] waits - Waits blocked-by: ready-one (repo: x)\n- [ ] parked - Parked (repo: x) (hold: fm-hold-v1:abc)\n## Done\n- [x] old - Old finished\n' > "$DATA/backlog.md"
  printf 'backend=tmux\ntarget=%%1\ntmux=\ntranscript=/old/transcript.jsonl\n' > "$STATE/.short-memory-session"
  said captain 'how is the export going?' 1000
}

run_reset() { ( reset_session ) 2>"$TMP_ROOT/err"; }

test_reset_records_hands_off_and_matches() {
  local before out
  reset_home
  run_reset || fail "reset refused: $(cat "$TMP_ROOT/err")"
  assert_equals /clear "$(tail -n 1 "$TMP_ROOT/sent")" "the last thing sent"
  assert_contains "$(head -n 1 "$TMP_ROOT/sent")" "Firstmate operational input waiting" "the handoff request carrier"
  assert_contains "$(cat "$STATE"/operational-inbox/*.msg 2>/dev/null)" "$DATA/rules-candidates.md" "the handoff request names the candidates file"
  before=$(cat "$BEFORE")
  for item in $'decision\tdemo:fmt' $'task\tdemo' $'pr-ready\tdemo '"$PR" $'held\tpick-name' $'promise\tsend the numbers tonight'; do
    assert_contains "$before" "$item" "open-items snapshot"
  done
  assert_equals /old/transcript.jsonl "$(cat "$DONE")" "the cleared conversation"
  out=$(handoff)
  assert_contains "$out" "Waiting on the export decision." "handoff note"
  assert_contains "$out" "[captain] how is the export going?" "recent dialog"
  assert_contains "$out" "/old/transcript.jsonl" "earlier transcript"
  assert_contains "$out" "all of them are still recorded" "open-items check"
  assert_contains "$(cat "$STATE/.short-memory.log")" $'open-items\tmatch' "match log"
  assert_equals "" "$(handoff)" "the handoff is printed once"
  pass "short memory: a reset records the open items, clears, and hands over"
}

test_reset_logs_a_loss() {
  local out
  reset_home
  run_reset || fail "reset refused: $(cat "$TMP_ROOT/err")"
  printf 'resolved [key=fmt]: dropped\n' >> "$STATE/demo.status"
  out=$(handoff)
  assert_contains "$out" "NOT STILL RECORDED" "loss notice"
  assert_contains "$out" $'decision\tdemo:fmt' "lost item"
  # The hook preview keeps only the digest's head, so the loss leads the section.
  assert_contains "${out%%Its handoff note:*}" "NOT STILL RECORDED" "loss notice comes first"
  assert_contains "$(cat "$STATE/.short-memory.log")" $'open-items\tlost: decision demo:fmt' "loss log"
  pass "short memory: an open item missing after the clear is listed and logged"
}

assert_not_cleared() {  # <why> <label>
  ! run_reset || fail "$2: the reset went through"
  assert_contains "$(cat "$TMP_ROOT/err")" "$1" "$2"
  assert_no_grep /clear "$TMP_ROOT/sent" "$2: /clear was sent"
  assert_absent "$PENDING" "$2: a handoff was left pending"
  assert_absent "$HANDOFF_TURN" "$2: the handoff-turn flag was left behind"
}

test_reset_refusals() {
  reset_home
  BUSY=busy
  assert_not_cleared "busy" "busy main"
  BUSY=idle COMPOSER=pending
  assert_not_cleared "composer" "text in the composer"
  reset_home
  BUSY=unknown SCREEN='* Working (12s - esc to interrupt)'
  assert_not_cleared "busy" "a busy footer on a backend with no agent state"
  reset_home
  NOTE_TEXT=
  assert_not_cleared "no handoff note" "no note"
  reset_home
  CAPTAIN_INTERRUPTS=1
  assert_not_cleared "captain spoke" "captain mid-handoff"
  pass "short memory: a reset stops without clearing when it cannot be sure"
}

# --- the busy-day trigger and the brief ----------------------------------------

outcome() {  # <task> <done|failed|working> <epoch>
  mkdir -p "$STATE/terminal-outcomes"
  printf 'schema=fm-terminal-outcome.v1\ntask_id=%s\nstate=%s\ncreated_epoch=%s\n' "$1" "$2" "$3" \
    > "$STATE/terminal-outcomes/$1.presented"
}

test_busy_day_gates() {
  fresh_home
  fm_short_memory_config "$CONFIG"
  outcome a 'done' 100
  outcome b 'failed' 101
  outcome c 'done' 102
  outcome d 'working' 103
  fm_short_memory_busy_due 900 150000 || fail "every gate is met but the busy day is not due"
  ! fm_short_memory_busy_due 899 150000 || fail "a short quiet spell alone must block"
  ! fm_short_memory_busy_due 900 149999 || fail "a small context alone must block"
  outcome c 'working' 102
  ! fm_short_memory_busy_due 900 150000 || fail "two finished tasks alone must block"
  outcome c 'done' 102
  printf '101\treset\tcleared with 0 open item(s) recorded\n' > "$STATE/.short-memory.log"
  assert_equals "c" "$(fm_short_memory_finished_since "$(fm_short_memory_last_reset)")" "only tasks after the last reset count"
  ! fm_short_memory_busy_due 900 150000 || fail "tasks finished before the last reset must not count"
  pass "short memory: the busy-day trigger needs quiet, a large context, and finished tasks, each alone"
}

test_brief_fields() {
  local out transcript_dir=$TMP_ROOT/transcripts
  reset_home
  mkdir -p "$transcript_dir"
  printf 'backend=tmux\ntarget=%%1\ntmux=\ntranscript=%s/old.jsonl\n' "$transcript_dir" > "$STATE/.short-memory-session"
  usage() { jq -cn --argjson n "$1" '{type:"assistant",message:{usage:{input_tokens:$n}}}'; }
  usage 180000 > "$transcript_dir/old.jsonl"
  printf 'window=fm-other\nharness=claude\n' > "$STATE/other.meta"
  outcome fin-one 'done' "$(($(date +%s) + 1))"
  NOTE_TEXT=$'Waiting on the export decision.\nTHEME: export pipeline\nPROMISE: send the numbers tonight'
  FM_SHORT_MEMORY_TRIGGER=busy FM_SHORT_MEMORY_QUIET=960 run_reset || fail "reset refused: $(cat "$TMP_ROOT/err")"
  usage 22000 > "$transcript_dir/new.jsonl"
  out=$(brief)
  assert_contains "$out" "Handoff after 16 minutes with no notification that needed action." "trigger and quiet minutes"
  assert_contains "$out" "Old context: 180k tokens." "old context size"
  assert_contains "$out" "Finished since the last fresh session: fin-one" "finished tasks"
  assert_contains "$out" "Ongoing: demo other" "ongoing tasks"
  assert_contains "$out" "  - export pipeline" "themes"
  assert_contains "$out" "  - promise: send the numbers tonight" "waiting for the captain"
  assert_contains "$out" "  - decision: demo:fmt" "open decision"
  assert_contains "$out" "Ready to start:"$'\n'"  - ready-one - Ready one" "ready queued item"
  case "$out" in *waits*|*parked*|*"old - "*|*"pick-name - "*) fail "held, blocked, or done items must not be listed as ready" ;; esac
  assert_contains "$out" "New context after reading the handoff: 22k tokens (was 180k tokens)." "new context size"
  assert_contains "$out" "/old.jsonl" "old transcript"
  assert_contains "$(handoff)" "brief" "the handoff tells main to open with the brief"
  pass "short memory: the brief carries trigger, sizes, finished and ongoing tasks, themes, and waiting items"
}

# A transcript line: <type> <iso time> [jq-object of extra fields].
tline() {  # <user|assistant> <time> <content json> [extra json]
  local extra=${4:-}
  jq -cn --arg t "$1" --arg ts "$2" --argjson c "$3" --argjson x "${extra:-null}" \
    '{type:$t,timestamp:$ts,message:{role:$t,content:$c}} + ($x // {})'
}

last_real() { fm_short_memory_last_real_message "$1"; }

test_last_real_message_ignores_automated_turns() {
  local f=$TMP_ROOT/t.jsonl cap=2026-12-15T10:00:00Z now
  {
    tline user 2026-12-15T09:00:00Z '"old ask"' '{"origin":{"kind":"human"}}'
    tline assistant 2026-12-15T09:00:30Z '[{"type":"text","text":"ok"}]'
    tline user "$cap" '"later ask"' '{"origin":{"kind":"human"}}'
    tline user 2026-12-15T10:00:05Z '[{"type":"tool_result","content":"x"}]'
    tline user 2026-12-15T10:00:06Z '[{"type":"text","text":"skill"}]' '{"isMeta":true}'
    tline assistant 2026-12-15T10:00:40Z '[{"type":"text","text":"done"}]'
    tline user 2026-12-15T10:30:00Z '"<task-notification>x"' '{"origin":{"kind":"task-notification"}}'
    tline assistant 2026-12-15T10:30:10Z '[{"type":"text","text":"wake"}]'
    tline user 2026-12-15T10:40:00Z '": Firstmate operational input waiting: read x"' '{"origin":{"kind":"human"}}'
    tline assistant 2026-12-15T10:40:09Z '[{"type":"text","text":"handled"}]'
    tline user 2026-12-15T10:50:00Z '"Stop hook feedback: x"' '{"origin":{"kind":"human"}}'
    tline assistant 2026-12-15T10:50:09Z '[{"type":"text","text":"again"}]'
  } > "$f"
  assert_equals "$(date -u -d 2026-12-15T10:00:40Z +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ 2026-12-15T10:00:40Z +%s)" "$(last_real "$f")" \
    "the reply to the last captain message ends the clock, wake turns do not extend it"
  # A captain message inside a long park keeps the clock recent; only wake turns follow it.
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    tline user 2026-12-15T09:00:00Z '"old"' '{"origin":{"kind":"human"}}'
    tline user "$now" '"fresh"' '{"origin":{"kind":"human"}}'
    tline user 2026-12-15T11:00:00Z '"<task-notification>x"' '{"origin":{"kind":"task-notification"}}'
  } > "$f"
  [ $(($(date +%s) - $(last_real "$f"))) -lt 60 ] || fail "a recent captain message did not keep the idle clock recent"
  assert_equals "" "$(last_real "$TMP_ROOT/absent.jsonl")" "no transcript means no answer"
  pass "short memory: the last real message ignores tool results, hook feedback, notifications and wake turns"
}

test_switch_file
test_r1_empty_rearm
test_r2_quiet_worker
test_r3_finished_worker
test_r4_repeat_reminder
test_r8_recovered_blip
test_reset_records_hands_off_and_matches
test_reset_logs_a_loss
test_reset_refusals
test_last_real_message_ignores_automated_turns
test_busy_day_gates
test_brief_fields
