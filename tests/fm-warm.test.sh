#!/usr/bin/env bash
# fm-warm.sh: the opt-in warm window, driven through the real fm-send,
# fm-control, fm-spawn --relaunch, and fm-crew-state owners against a fake
# session provider.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-warm)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
TASK_TMPS=()
warm_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap warm_cleanup EXIT
# shellcheck source=tests/relaunch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/relaunch-helpers.sh"

# new_warm <name>: a live idle claude scout whose last report is done:.
new_warm() {
  local dir
  dir=$(new_case "$1")
  add_ship_task "$dir" t1 claude >/dev/null
  sed -i.bak 's/^kind=ship$/kind=scout/' "$dir/home/state/t1.meta"
  mkdir -p "$dir/home/config" "$dir/user-home"
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle >/dev/null
  printf 'done: report ready\n' > "$dir/home/state/t1.status"
  printf '%s\n' "$dir"
}

# run <case-dir> <script> <args...>
run() {
  local dir=$1 script=$2
  shift 2
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_DATA_OVERRIDE \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 FM_SEND_SETTLE=0 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_WARM_QUOTA_SECS=0 "$ROOT/bin/$script" "$@" 2>&1
}
tick() { run "$1" fm-warm.sh tick; }
field() { sed -n "s/^$2=//p" "$1/home/state/t1.warm" 2>/dev/null; }
exits() { grep -c '^/exit$' "$1/fake/literal"; }
requests() { grep -l 'write your handoff note' "$1"/home/state/t1.inbox/*.msg "$1"/home/state/t1.inbox/handled/*.msg 2>/dev/null | wc -l | tr -d ' '; }

# The worker's Claude session log: one request of <tokens>, <seconds> ago.
transcript() {  # <case-dir> <tokens> <age-secs>
  local wt log
  wt=$(cd "$(sed -n 's/^worktree=//p' "$1/home/state/t1.meta")" && pwd -P)
  log="$1/user-home/.claude/projects/${wt//[^A-Za-z0-9]/-}"
  mkdir -p "$log"
  jq -nc --argjson tokens "$2" --argjson age "$3" \
    '{type: "assistant", timestamp: (now - $age | floor | todate), message: {usage: {input_tokens: $tokens}}}' \
    > "$log/session.jsonl"
}

# A quota-axi that reports <five-hour-used>, or fails when it is "fail".
fake_quota() {  # <case-dir> <five-hour-used|fail>
  cat > "$1/fakebin/quota-axi" <<SH
#!/usr/bin/env bash
[ "$2" != fail ] || exit 1
cat <<'JSON'
{"schemaVersion":5,"providers":[{"provider":"claude","windows":[{"id":"five_hour","percentUsed":$2,"resetsAt":"2999-01-01T00:00:00.047350+00:00"},{"id":"seven_day","percentRemaining":90}],"quotaSemantics":{"status":"unknown","effectiveAvailability":[]}}]}
JSON
SH
  chmod +x "$1/fakebin/quota-axi"
}

# on <name> [status line] [tokens] [age]: a case with the switch on and a
# transcript of one request.
on() {
  local dir
  dir=$(new_warm "$1")
  : > "$dir/home/config/warm-window"
  printf '%s\n' "${2:-done: report ready}" > "$dir/home/state/t1.status"
  transcript "$dir" "${3:-200000}" "${4:-60}"
  printf '%s\n' "$dir"
}
relaunched() { grep -c 'Firstmate operational input waiting: read' "$1/fake/literal"; }
write_note() { mkdir -p "$1/home/data/t1"; printf '%s\n' "$2" > "$1/home/data/t1/handoff.md"; }
handle_inbox() {
  mkdir -p "$1/home/state/t1.inbox/handled"
  mv "$1/home/state/t1.inbox"/*.msg "$1/home/state/t1.inbox/handled/"
}

# --- switch off ---
dir=$(new_warm off)
transcript "$dir" 200000 3400
tick "$dir" >/dev/null
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "switch off: nothing is tracked"
assert_absent "$dir/home/state/t1.inbox" "switch off: the worker is sent nothing"
out=$(run "$dir" fm-send.sh t1 'one more change') || fail "switch off: steer failed: $out"
assert_equals 0 "$(exits "$dir")" "switch off: the session is never ended"
assert_equals 0 "$(relaunched "$dir")" "switch off: nothing is relaunched"
pass "without config/warm-window nothing changes"

# --- a finished worker stays up ---
dir=$(on stays 'done: report ready' 200000 600)
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "large, cache warm with time left: nothing"
transcript "$dir" 80000 3400
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "at the threshold, cache nearly cold: nothing"
out=$(run "$dir" fm-send.sh t1 'one more change') || fail "follow-up failed: $out"
assert_equals 0 "$(exits "$dir")" "the session is kept"
assert_equals 0 "$(relaunched "$dir")" "and takes the follow-up itself"
pass "a finished worker stays up and takes the follow-up"

dir=$(on busy-kinds 'working: tests running' 200000 3400)
tick "$dir" >/dev/null
printf 'paused: waiting on a build\n' > "$dir/home/state/t1.status"
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "a working or paused worker is left alone"
pass "a worker that may be waiting on its own job is not stopped for its cache"

# --- large and about to lose its cache ---
dir=$(on cache)
printf 'note_words=20\n' > "$dir/home/config/warm-window"
write_note "$dir" 'EARLIER-NOTE'
transcript "$dir" 200000 3400
tick "$dir" >/dev/null
assert_equals noting "$(field "$dir" phase)" "the worker is asked"
assert_equals cache "$(field "$dir" reason)" "for the cache"
assert_equals 1 "$(requests "$dir")" "through its inbox"
assert_grep 'under 20 words' "$dir/home/state/t1.inbox/001.msg" "with the size cap"
assert_absent "$dir/home/data/t1/handoff.md" "the earlier note is set aside"
tick "$dir" >/dev/null
assert_equals 0 "$(exits "$dir")" "it stays until the note exists"
write_note "$dir" "$(seq 100 | tr '\n' ' ')"
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "and is closed right after"
assert_equals 1 "$(exits "$dir")" "exit is sent once"
assert_equals '1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 ' "$(head -1 "$dir/home/data/t1/handoff.md")" "the note is cut at note_words"
assert_grep 'cut at 20 words' "$dir/home/data/t1/handoff.md" "and says so"
assert_grep 'session.jsonl' "$dir/home/data/t1/handoff.md" "and points to the old transcript"
assert_present "$dir/home/state/t1.meta" "the task record stays"
assert_not_contains "$(run "$dir" fm-crew-state.sh t1)" 'no live agent' "the ended session does not read as dead"
assert_contains "$(run "$dir" fm-send.sh t1 --key Escape; echo "rc=$?")" 'rc=1' "a key for an ended session is refused"
pass "a large worker about to lose its cache writes a capped note and closes"

# --- a follow-up to a closed session ---
write_note "$dir" 'HANDOFF-ONE'
out=$(run "$dir" fm-send.sh t1 'follow up later') || fail "follow-up failed: $out"
assert_equals 1 "$(relaunched "$dir")" "a fresh session is launched"
assert_grep 'HANDOFF-ONE' "$dir/home/data/t1/brief.md" "briefed with the note"
assert_contains "$(cat "$dir/home/state/t1.inbox"/*.msg)" 'follow up later' "the direction is delivered"
assert_absent "$dir/home/state/t1.warm" "the record is cleared"
"$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle >/dev/null
handle_inbox "$dir"
transcript "$dir" 200000 3400
tick "$dir" >/dev/null
write_note "$dir" 'HANDOFF-TWO'
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the second session closes too"
out=$(run "$dir" fm-send.sh t1 'once more') || fail "second follow-up failed: $out"
assert_grep 'HANDOFF-TWO' "$dir/home/data/t1/brief.md" "the brief carries the current note"
assert_no_grep 'HANDOFF-ONE' "$dir/home/data/t1/brief.md" "and drops the earlier one"
assert_equals 1 "$(grep -c 'end warm handoff' "$dir/home/data/t1/brief.md")" "one handoff section"
pass "each follow-up starts fresh from one current handoff note"

# --- a worker waiting on an answer ---
dir=$(on waiting 'needs-decision [key=way]: which way' 200000 3400)
tick "$dir" >/dev/null
write_note "$dir" 'note'
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "a waiting worker is closed the same way"
assert_contains "$(run "$dir" fm-crew-state.sh t1)" 'state: parked' "the open question still shows"
out=$(run "$dir" fm-send.sh t1 --resolve-key way 'go left') || fail "answering an ended worker failed: $out"
assert_equals 1 "$(relaunched "$dir")" "the answer starts a fresh session"
assert_grep 'resolved [key=way]' "$dir/home/state/t1.status" "and closes the question"
pass "answering a closed waiting worker starts it fresh"

# --- a cold session is never woken ---
dir=$(on cold 'blocked: need a key' 200000 7200)
tick "$dir" >/dev/null
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "the expired cache is not re-read for a note"
assert_equals 0 "$(exits "$dir")" "and the session is not ended without one"
assert_equals 1 "$(grep -c 'cache has already expired' "$dir/home/state/.warm-report")" "firstmate is told once"
pass "a session whose cache expired is left up"

# --- a worker that never writes its note ---
dir=$(on silent 'done: report ready' 200000 3400)
FM_WARM_NOTE_SECS=0 tick "$dir" >/dev/null
FM_WARM_NOTE_SECS=0 tick "$dir" >/dev/null
assert_equals failed "$(field "$dir" phase)" "the request is given up"
assert_equals 0 "$(exits "$dir")" "no session is ended without a note"
assert_absent "$dir/home/state/t1.inbox/001.msg" "the request is withdrawn"
assert_grep 'wrote no handoff note' "$dir/home/state/.warm-report" "firstmate is told"
tick "$dir" >/dev/null
assert_equals 1 "$(requests "$dir")" "and it is not asked again"
pass "a silent worker is left up"

# --- a follow-up while the note is being written ---
dir=$(on late 'done: report ready' 200000 3400)
tick "$dir" >/dev/null
write_note "$dir" 'LATE-NOTE'
run "$dir" fm-send.sh t1 'one more thing' >/dev/null || fail "steer during the close failed"
assert_equals 1 "$(exits "$dir")" "the note in hand, the follow-up closes the session first"
assert_grep 'LATE-NOTE' "$dir/home/data/t1/brief.md" "and starts a fresh one from it"
assert_contains "$(cat "$dir/home/state/t1.inbox"/*.msg)" 'one more thing' "which takes the follow-up"
pass "a follow-up during the note hands the round to a fresh session"

# --- a new round for a large idle session ---
# answers_note <case-dir>: plays the worker, writing its note once asked.
answers_note() {
  (
    until grep -qs 'write your handoff note' "$1"/home/state/t1.inbox/*.msg; do sleep 0.05; done
    write_note "$1" "$2"
  ) &
}
send_now() { FM_WARM_POLL_SECS=0.05 run "$@"; }

dir=$(on round 'done: report ready' 200000 60)
answers_note "$dir" ROUND-NOTE
out=$(send_now "$dir" fm-send.sh t1 'new changes') || fail "round failed: $out"
wait
assert_equals 1 "$(requests "$dir")" "a warm cache does not spare a large session: it is asked"
assert_equals 1 "$(exits "$dir")" "its session is closed"
assert_grep 'ROUND-NOTE' "$dir/home/data/t1/brief.md" "the fresh one starts from the note"
assert_contains "$(cat "$dir/home/state/t1.inbox"/*.msg)" 'new changes' "and gets the round"
pass "a steer for a large idle worker is delivered to a fresh session"

dir=$(on board 'needs-decision [key=way]: which way' 200000 60)
answers_note "$dir" BOARD-NOTE
out=$(send_now "$dir" fm-send.sh t1 --resolve-key way 'go left') || fail "board answer failed: $out"
wait
assert_equals 1 "$(exits "$dir")" "a board answer closes the large session too"
assert_grep 'BOARD-NOTE' "$dir/home/data/t1/brief.md" "the answer starts a fresh session"
assert_grep 'resolved [key=way]' "$dir/home/state/t1.status" "and closes the question"
pass "an answer carried by a steer is delivered to a fresh session"

dir=$(on round-cold 'done: report ready' 200000 7200)
answers_note "$dir" COLD-NOTE
out=$(send_now "$dir" fm-send.sh t1 'new changes') || fail "cold round failed: $out"
wait
assert_equals 1 "$(exits "$dir")" "an expired cache does not keep the large session"
pass "the round trigger does not depend on the cache"

dir=$(on round-bg 'done: report ready' 200000 60)
: > "$dir/fake/exit-picker"
answers_note "$dir" BG-NOTE
out=$(send_now "$dir" fm-send.sh t1 'new changes') || fail "round with a background command failed: $out"
wait
[ ! -e "$dir/fake/picker-open" ] || fail "the background-task picker was left open"
assert_grep 'BG-NOTE' "$dir/home/data/t1/brief.md" "the fresh one starts from the note"
pass "a session with a running background command is still closed for the round"

# --- rounds that keep their session ---
for case_name in small busy; do
  case "$case_name" in
    small) dir=$(on keep-small 'done: report ready' 80000 60) ;;
    busy) dir=$(on keep-busy 'working: tests running' 200000 60) ;;
  esac
  out=$(send_now "$dir" fm-send.sh t1 'new changes') || fail "$case_name steer failed: $out"
  assert_equals 0 "$(requests "$dir")" "$case_name: no note is asked for"
  assert_equals 0 "$(exits "$dir")" "$case_name: the session is kept"
  assert_contains "$(cat "$dir/home/state/t1.inbox"/*.msg)" 'new changes' "$case_name: the round lands in it"
done
pass "a small session, or a worker mid-job, keeps its session for a round"

dir=$(on keep-key 'done: report ready' 200000 60)
send_now "$dir" fm-send.sh t1 --key Escape >/dev/null || fail "key failed"
send_now "$dir" fm-send.sh t1 '/status' >/dev/null || fail "slash command failed"
assert_equals 0 "$(requests "$dir")" "a key or a slash command is no round"
assert_equals 0 "$(exits "$dir")" "and ends nothing"
pass "keys and slash commands never end a session"

dir=$(on keep-review 'done: report ready' 200000 60)
: > "$dir/home/state/t1.review-park"
send_now "$dir" fm-send.sh t1 'review feedback' >/dev/null
assert_equals 0 "$(requests "$dir")" "a lane in its review pipeline is not asked"
assert_equals 0 "$(exits "$dir")" "and keeps its session"
pass "a worker inside its review pipeline keeps its session"

dir=$(on keep-silent 'done: report ready' 200000 60)
out=$(FM_WARM_NOTE_SECS=0 send_now "$dir" fm-send.sh t1 'new changes') || fail "silent worker blocked the round: $out"
assert_equals 0 "$(exits "$dir")" "no note, no close"
assert_contains "$(cat "$dir/home/state/t1.inbox"/*.msg)" 'new changes' "the round still lands in the live session"
assert_grep 'wrote no handoff note' "$dir/home/state/.warm-report" "firstmate is told"
pass "a worker that writes no note takes the round in its own session"

# --- quota threshold ---
dir=$(on quota 'working: halfway')
fake_quota "$dir" 79
tick "$dir" >/dev/null
assert_equals 0 "$(requests "$dir")" "below the threshold nothing happens"
fake_quota "$dir" 80
transcript "$dir" 50000 60
tick "$dir" >/dev/null
assert_equals 0 "$(requests "$dir")" "a small worker is left alone at the threshold"
transcript "$dir" 200000 60
tick "$dir" >/dev/null
assert_equals noting "$(field "$dir" phase)" "a large one is asked, busy or not, once it is large"
assert_equals quota "$(field "$dir" reason)" "the reason is recorded"
assert_equals 32472144000 "$(field "$dir" resets)" "the reset time is read in quota-axi's offset form"
assert_grep 'five_hour at 80%' "$dir/home/state/.warm-report" "firstmate is told"
write_note "$dir" 'note'
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the worker is closed after its note"
assert_equals 1 "$(field "$dir" mid)" "unfinished work is marked"
assert_contains "$(run "$dir" fm-crew-state.sh t1)" 'state: paused' "stopped work reads paused"
sed -i.bak 's/^resets=.*/resets=1/' "$dir/home/state/t1.warm"
tick "$dir" >/dev/null
assert_grep 'limit has reset and t1' "$dir/home/state/.warm-report" "the reset is reported for unfinished work"
pass "the usage threshold collects a note from a large worker"

dir=$(on quota-once 'working: halfway')
fake_quota "$dir" 90
tick "$dir" >/dev/null
run "$dir" fm-send.sh t1 'keep going' >/dev/null || fail "steer at quota failed"
tick "$dir" >/dev/null
handle_inbox "$dir"
tick "$dir" >/dev/null
assert_equals 1 "$(requests "$dir")" "one crossing asks a task once"
assert_equals 0 "$(exits "$dir")" "a follow-up keeps the session"
pass "one crossing asks each worker once"

# --- an unreadable context ---
dir=$(on no-log 'done: report ready')
rm -rf "$dir/user-home/.claude"
fake_quota "$dir" 90
tick "$dir" >/dev/null
tick "$dir" >/dev/null
assert_equals 0 "$(requests "$dir")" "an unknown context costs no note"
assert_equals 0 "$(exits "$dir")" "and nothing is stopped"
assert_equals 1 "$(grep -c 'context size of t1 cannot be read' "$dir/home/state/.warm-report")" "the gap is said once"
pass "an unreadable context never blocks work"

# --- quota unavailable ---
dir=$(on noquota 'working: halfway')
fake_quota "$dir" fail
tick "$dir" >/dev/null
tick "$dir" >/dev/null
assert_equals 0 "$(exits "$dir")" "unreadable quota stops nothing"
assert_grep 'could not be read' "$dir/home/state/.warm-quota-unavailable" "it is recorded"
assert_equals 1 "$(wc -l < "$dir/home/state/.warm-quota-unavailable" | tr -d ' ')" "and recorded once"
assert_equals 1 "$(grep -c 'usage stop is not running' "$dir/home/state/.warm-report")" "and said once"
out=$(run "$dir" fm-send.sh t1 'carry on') || fail "quota unavailable blocked a steer: $out"
pass "unavailable quota data does not block work"

# --- quota-axi outside PATH ---
dir=$(on offpath 'working: halfway')
fake_quota "$dir" 80
mkdir -p "$dir/elsewhere"
mv "$dir/fakebin/quota-axi" "$dir/elsewhere/quota-axi"
printf 'quota_axi=%s\n' "$dir/elsewhere/quota-axi" > "$dir/home/config/warm-window"
tick "$dir" >/dev/null
assert_equals noting "$(field "$dir" phase)" "quota_axi= finds a quota-axi that PATH lacks"
printf 'quota_axi=%s\n' "$dir/nowhere/quota-axi" > "$dir/home/config/warm-window"
rm -f "$dir/home/state/t1.warm"
tick "$dir" >/dev/null
assert_grep 'was not found' "$dir/home/state/.warm-report" "a missing quota-axi is reported"
pass "quota-axi is found by its configured path, or reported missing"

# --- a captain-held task ---
command -v tasks-axi >/dev/null 2>&1 || {
  printf 'ok - skipped (tasks-axi is not installed; held items cannot be tracked)\n'
  exit 0
}
# hold <case-dir> <kind>: t1's backlog item in flight and held.
hold() {
  printf '%s\n' 'backend = "markdown"' '[markdown]' 'path = "data/backlog.md"' > "$1/home/.tasks.toml"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$1/home/data/backlog.md"
  (cd "$1/home" && tasks-axi add t1 'held item' --kind scout && tasks-axi start t1 \
    && tasks-axi hold t1 --reason 'merge decision pending' --kind "$2") >/dev/null || fail "hold setup failed"
}
row() { (cd "$1/home" && tasks-axi show t1) | sed -n 's/^  \(state\|held\|hold_kind\): */\1=/p' | tr '\n' ' '; }
close_warm() {  # <case-dir>: the warm window takes the note and ends the session
  tick "$1" >/dev/null
  write_note "$1" 'HELD-NOTE'
  tick "$1" >/dev/null
  assert_equals ended "$(field "$1" phase)" "the held task's session is closed"
}

for report in 'needs-decision [key=way]: merge?' 'done: PR ready' 'working: halfway'; do
  dir=$(on "held-${report%%[ :]*}" "$report" 200000 3400)
  fake_quota "$dir" 90
  hold "$dir" captain
  before=$(row "$dir")
  close_warm "$dir"
  out=$(run "$dir" fm-crew-state.sh t1)
  assert_contains "$out" 'closed by warm window, handoff note data/t1/handoff.md, resumes on next message' "crew state says it plainly ($report)"
  out=$(run "$dir" fm-send.sh t1 'captain follow-up') || fail "held follow-up refused ($report): $out"
  assert_equals 1 "$(relaunched "$dir")" "the same task is resumed"
  assert_equals "$before" "$(row "$dir")" "and the hold is left as it was"
  assert_not_contains "$(run "$dir" fm-crew-state.sh t1)" 'closed by warm window' "a resumed task no longer reads closed"
done
pass "a captain-held warm-ended task resumes and keeps its hold"

refused() {  # <case-dir> <what> [spawn args...]
  local out dir=$1 what=$2
  shift 2
  printf zsh > "$dir/fake/command"
  out=$(run "$dir" fm-spawn.sh t1 "$@") && fail "$what was launched: $out"
  assert_contains "$out" 'not dispatchable' "$what is refused"
  assert_equals 0 "$(relaunched "$dir")" "$what: nothing is launched"
}
dir=$(on held-live)
hold "$dir" captain
before=$(row "$dir")
printf zsh > "$dir/fake/command"
out=$(run "$dir" fm-spawn.sh t1 --relaunch) || fail "a captain-held lane's own relaunch was refused: $out"
assert_equals 1 "$(relaunched "$dir")" "the held lane's relaunch launches"
assert_equals "$before" "$(row "$dir")" "and the hold is left as it was"
# A fresh dispatch carries no resume flag, so the gate refuses a held row.
bash -c '. "$1/bin/fm-backlog-transition-lib.sh"; FM_BACKLOG_ROW_HOLD_KIND=captain; unset FM_BACKLOG_WARM_RESUME; ! fm_backlog_row_dispatchable "in_flight yes no"' _ "$ROOT" \
  || fail "a fresh dispatch of a captain-held task passed the gate"
dir=$(on held-other 'done: PR ready' 200000 3400)
hold "$dir" external
close_warm "$dir"
refused "$dir" "a relaunch of a task held for another reason" --relaunch
pass "a held lane relaunches itself; fresh and other-held dispatches are still refused"
