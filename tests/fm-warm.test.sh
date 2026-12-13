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
expire() {  # <case-dir>: age the open window past any configured length
  sed -i.bak 's/^since=.*/since=1/' "$1/home/state/t1.warm"
}
exits() { grep -c '^/exit$' "$1/fake/literal"; }
requests() { grep -l 'Write your handoff note' "$1"/home/state/t1.inbox/*.msg "$1"/home/state/t1.inbox/handled/*.msg 2>/dev/null | wc -l | tr -d ' '; }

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

# --- switch off ---
dir=$(new_warm off)
transcript "$dir" 200000 3500
printf 'needs-decision: which way\n' >> "$dir/home/state/t1.status"
tick "$dir" >/dev/null
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "switch off: nothing is tracked"
assert_absent "$dir/home/state/t1.inbox" "switch off: the worker is sent nothing"
out=$(run "$dir" fm-send.sh t1 'one more change') || fail "switch off: steer failed: $out"
assert_equals 0 "$(exits "$dir")" "switch off: the session is never ended"
assert_no_grep 'Firstmate operational input waiting: read' "$dir/fake/literal" "switch off: nothing is relaunched"
pass "without config/warm-window nothing changes"

# --- window: reuse inside, free close after, fresh session on follow-up ---
dir=$(new_warm on)
fake_quota "$dir" 10
transcript "$dir" 200000 60
printf 'window_minutes=10\n' > "$dir/home/config/warm-window"
tick "$dir" >/dev/null
assert_equals window "$(field "$dir" phase)" "a done report opens the window"
tick "$dir" >/dev/null
assert_equals 0 "$(exits "$dir")" "inside the window the session stays"

expire "$dir"
out=$(run "$dir" fm-send.sh t1 'one more change') || fail "steer inside the window failed: $out"
tick "$dir" >/dev/null
assert_equals 0 "$(exits "$dir")" "a steer inside the window keeps the session"
assert_no_grep 'Firstmate operational input waiting: read' "$dir/fake/literal" "no replacement is launched"
pass "a steer inside the window reuses the session"

mkdir -p "$dir/home/state/t1.inbox/handled"
mv "$dir/home/state/t1.inbox"/*.msg "$dir/home/state/t1.inbox/handled/"
mkdir -p "$dir/home/data/t1"
printf 'EARLIER-NOTE\n' > "$dir/home/data/t1/handoff.md"
tick "$dir" >/dev/null
expire "$dir"
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the window expiry ends the session"
assert_equals 1 "$(exits "$dir")" "exit is sent once"
assert_equals 0 "$(requests "$dir")" "the window close never asks the worker, even a large one"
assert_grep 'written by firstmate' "$dir/home/data/t1/handoff.md" "firstmate writes the note"
assert_grep 'done: report ready' "$dir/home/data/t1/handoff.md" "with the last report"
assert_no_grep 'EARLIER-NOTE' "$dir/home/data/t1/handoff.md" "the note is rewritten, not appended"
assert_present "$dir/home/state/t1.meta" "the task record stays"
assert_not_contains "$(run "$dir" fm-crew-state.sh t1)" 'no live agent' "the ended session does not read as dead"
pass "window expiry ends the session with firstmate's note"

printf 'HANDOFF-ONE\n' >> "$dir/home/data/t1/handoff.md"
out=$(run "$dir" fm-send.sh t1 'follow up later') || fail "follow-up after expiry failed: $out"
assert_grep 'Firstmate operational input waiting: read' "$dir/fake/literal" "a fresh session is launched"
assert_grep 'HANDOFF-ONE' "$dir/home/data/t1/brief.md" "the fresh session is briefed with the note"
assert_contains "$(cat "$dir/home/state/t1.inbox"/*.msg)" 'follow up later' "the follow-up is delivered"
assert_absent "$dir/home/state/t1.warm" "the record is cleared"
assert_contains "$(run "$dir" fm-send.sh t1 --key Escape; echo "rc=$?")" 'rc=0' "keys reach the new session"
"$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle >/dev/null
mv "$dir/home/state/t1.inbox"/*.msg "$dir/home/state/t1.inbox/handled/"
tick "$dir" >/dev/null
expire "$dir"
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the second session closes too"
out=$(run "$dir" fm-send.sh t1 --key Escape; echo "rc=$?")
assert_contains "$out" 'rc=1' "a key for an ended session is refused"
printf 'HANDOFF-TWO\n' >> "$dir/home/data/t1/handoff.md"
out=$(run "$dir" fm-send.sh t1 'once more') || fail "second follow-up failed: $out"
assert_grep 'HANDOFF-TWO' "$dir/home/data/t1/brief.md" "the brief carries the current note"
assert_no_grep 'HANDOFF-ONE' "$dir/home/data/t1/brief.md" "and drops the earlier one"
assert_equals 1 "$(grep -c 'end warm handoff' "$dir/home/data/t1/brief.md")" "one handoff section"
pass "each follow-up starts fresh from one current handoff note"

# --- a done report firstmate has not accepted still closes ---
dir=$(new_warm blocked)
sed -i.bak -e 's/^kind=scout$/kind=ship/' -e 's/^mode=.*/mode=local-only/' "$dir/home/state/t1.meta"
printf 'local_done_head=%040d\n' 1 >> "$dir/home/state/t1.meta"
printf 'done: ready in branch fm/t1\n' > "$dir/home/state/t1.status"
assert_contains "$(run "$dir" fm-crew-state.sh t1)" 'state: blocked' "a follow-up commit reads as blocked"
printf 'window_minutes=0\n' > "$dir/home/config/warm-window"
tick "$dir" >/dev/null
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the window still expires"
pass "a done report awaiting approval still closes the window"

# --- a waiting worker: a note only when large and the cache is about to expire ---
dir=$(new_warm waiting)
printf 'note_words=20\n' > "$dir/home/config/warm-window"
printf 'needs-decision [key=way]: which way\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 600
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "a warm cache with time left: nothing"
transcript "$dir" 50000 3400
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "a small context: nothing"
printf 'working: tests running\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 3400
tick "$dir" >/dev/null
assert_absent "$dir/home/state/t1.warm" "a working worker is left alone"
printf 'needs-decision [key=way]: which way\n' > "$dir/home/state/t1.status"
tick "$dir" >/dev/null
assert_equals noting "$(field "$dir" phase)" "large and nearly cold: the worker is asked"
assert_equals cache "$(field "$dir" reason)" "for the cache"
seq 100 | tr '\n' ' ' > "$dir/home/data/t1/handoff.md"
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "and closed after its note"
assert_equals '1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 ' "$(head -1 "$dir/home/data/t1/handoff.md")" "the note is cut at note_words"
assert_grep 'cut at 20 words' "$dir/home/data/t1/handoff.md" "and says so"
assert_contains "$(run "$dir" fm-crew-state.sh t1)" 'state: parked' "the open question still shows"
out=$(run "$dir" fm-send.sh t1 --resolve-key way 'go left') || fail "answering an ended worker failed: $out"
assert_grep 'Firstmate operational input waiting: read' "$dir/fake/literal" "the answer starts a fresh session"
assert_grep 'resolved [key=way]' "$dir/home/state/t1.status" "and closes the question"
pass "a waiting worker writes a capped note before its cache expires"

# --- a waiting worker found after its cache expired is never woken ---
dir=$(new_warm cold)
: > "$dir/home/config/warm-window"
printf 'blocked: need a key\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 7200
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the cold session is ended"
assert_equals 0 "$(requests "$dir")" "without asking it anything"
assert_grep 'written by firstmate' "$dir/home/data/t1/handoff.md" "firstmate writes the note"
pass "a cold session is closed with firstmate's note"

# --- a worker that never writes its note ---
dir=$(new_warm silent)
printf 'needs-decision: which way\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 3400
: > "$dir/home/config/warm-window"
FM_WARM_NOTE_SECS=0 tick "$dir" >/dev/null
FM_WARM_NOTE_SECS=0 tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the deadline still ends the session"
assert_grep 'written by firstmate' "$dir/home/data/t1/handoff.md" "a fallback note is written"
pass "a silent worker gets a firstmate-written note"

# --- a steer that lands while the note is being written ---
dir=$(new_warm late)
printf 'needs-decision: which way\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 3400
: > "$dir/home/config/warm-window"
tick "$dir" >/dev/null
assert_equals noting "$(field "$dir" phase)" "the note was requested"
run "$dir" fm-send.sh t1 'one more thing' >/dev/null || fail "steer during the close failed"
mkdir -p "$dir/home/state/t1.inbox/handled"
mv "$dir/home/state/t1.inbox"/*.msg "$dir/home/state/t1.inbox/handled/"
printf 'note\n' > "$dir/home/data/t1/handoff.md"
tick "$dir" >/dev/null
assert_equals 0 "$(exits "$dir")" "a steer during the close keeps the session, even once handled"
pass "a late steer cancels the close"

# --- quota threshold ---
dir=$(new_warm quota)
: > "$dir/home/config/warm-window"
printf 'working: halfway\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 60
fake_quota "$dir" 79
tick "$dir" >/dev/null
assert_equals 0 "$(requests "$dir")" "below the threshold nothing happens"
fake_quota "$dir" 80
tick "$dir" >/dev/null
assert_equals noting "$(field "$dir" phase)" "crossing the threshold asks a large unfinished worker"
assert_equals quota "$(field "$dir" reason)" "the reason is recorded"
assert_equals 32472144000 "$(field "$dir" resets)" "the reset time is read in quota-axi's offset form"
assert_grep 'five_hour at 80%' "$dir/home/state/.warm-report" "firstmate is told once"
printf 'note\n' > "$dir/home/data/t1/handoff.md"
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "the worker is closed after its note"
assert_equals 1 "$(field "$dir" mid)" "unfinished work is marked"
assert_contains "$(run "$dir" fm-crew-state.sh t1)" 'state: paused' "stopped work reads paused"
tick "$dir" >/dev/null
assert_equals 1 "$(requests "$dir")" "one crossing triggers once"
sed -i.bak 's/^resets=.*/resets=1/' "$dir/home/state/t1.warm"
tick "$dir" >/dev/null
assert_grep 'limit has reset and t1' "$dir/home/state/.warm-report" "the reset is reported for unfinished work"
pass "the usage threshold collects a note from a large worker"

dir=$(new_warm quota-small)
: > "$dir/home/config/warm-window"
printf 'working: halfway\n' > "$dir/home/state/t1.status"
transcript "$dir" 50000 60
fake_quota "$dir" 90
tick "$dir" >/dev/null
assert_equals ended "$(field "$dir" phase)" "a small worker is stopped at once"
assert_equals 0 "$(requests "$dir")" "without asking it for a note"
assert_grep 'written by firstmate' "$dir/home/data/t1/handoff.md" "firstmate writes it"
pass "the usage threshold stops a small worker without a worker note"

dir=$(new_warm no-log)
: > "$dir/home/config/warm-window"
printf 'working: halfway\n' > "$dir/home/state/t1.status"
fake_quota "$dir" 90
tick "$dir" >/dev/null
assert_equals 0 "$(requests "$dir")" "an unknown context costs no note"
assert_equals ended "$(field "$dir" phase)" "the worker is still stopped"
assert_grep 'context size of t1 cannot be read' "$dir/home/state/.warm-report" "and the gap is said"
pass "an unreadable context never blocks a stop"

# --- quota unavailable ---
dir=$(new_warm noquota)
: > "$dir/home/config/warm-window"
printf 'working: halfway\n' > "$dir/home/state/t1.status"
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
dir=$(new_warm offpath)
printf 'working: halfway\n' > "$dir/home/state/t1.status"
transcript "$dir" 200000 60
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
