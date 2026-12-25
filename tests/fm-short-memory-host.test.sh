#!/usr/bin/env bash
# config/short-memory on the real supervision host: an empty re-arm check is
# acknowledged and logged while the host stays parked, a decision still reaches
# main, and without the file the same check reaches main as before.
set -u

# shellcheck source=tests/supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

owe_resurface() {  # <home>
  # shellcheck disable=SC2016
  FM_HOME="$1" bash -c '. "$0/bin/fm-wake-lib.sh"; fm_recovery_marker_publish "$STATE/.watcher-down" downtime' "$ROOT" \
    >/dev/null || fail "fixture: could not record watcher downtime"
}
dropped() { grep -qs 'short-memory	drop	check: rearm-resurface' "$1/state/.supervision-host.log"; }

test_empty_rearm_is_dropped_and_a_decision_still_reaches_main() {
  local home
  home=$(make_home short-on attended)
  : > "$home/config/short-memory"
  owe_resurface "$home"
  start_host "$home"
  wait_until 250 dropped "$home" || fail "the empty re-arm check was not dropped: $(cat "$home/state/.supervision-host.log" "$home/host.out")"
  wait_until 150 watcher_live "$home" || fail "the drop left no live watcher"
  ! host_exited "$home" || fail "the drop ended the park: $(cat "$home/host.out")"
  assert_re '	drop	R1	-	' "$home/state/.short-memory.log" "the drop must be logged with its rule and evidence"
  assert_re '^acked:' "$home/state/.watcher-down" "the dropped episode must be acknowledged"
  append_status "$home" 'which export format?' needs-decision
  wait_until_deadline 60 host_exited "$home" || fail "the decision did not reach main: $(cat "$home/state/.supervision-host.log")"
  assert_re '^signal: .*demo.status' "$home/host.out" "main must receive the decision wake"
  assert_grep 'demo.status' "$home/state/.wake-queue" "the decision wake must stay queued for main"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "the engine ran"
  pass "short memory host: an empty re-arm is dropped and the next decision reaches main"
}

test_without_the_file_the_rearm_reaches_main() {
  local home
  home=$(make_home short-off attended)
  owe_resurface "$home"
  start_host "$home"
  wait_until_deadline 60 host_exited "$home" || fail "the re-arm check did not reach main: $(cat "$home/state/.supervision-host.log")"
  assert_re '^check: rearm-resurface$' "$home/host.out" "main must receive the re-arm check"
  assert_absent "$home/state/.short-memory.log" "an opted-out home must log nothing"
  pass "short memory host: without the file the re-arm check is delivered unchanged"
}

busy_fixture() {  # <home> <finished tasks>
  local home=$1 n=$2 i
  printf 'busy-quiet-seconds=30\nbusy-context-tokens=150000\nbusy-finished-tasks=3\n' > "$home/config/short-memory"
  mkdir -p "$home/state/terminal-outcomes"
  for ((i = 0; i < n; i++)); do
    printf 'task_id=done-%s\nstate=done\ncreated_epoch=%s\n\n' "$i" "$(date +%s)" > "$home/state/terminal-outcomes/done-$i.presented"
  done
  jq -cn '{type:"assistant",message:{usage:{input_tokens:200000}}}' > "$home/transcript.jsonl"
  echo 0 > "$home/park-clock"
}

busy_reset_logged() { grep -qs 'short-memory	reset	trigger=busy' "$1/state/.supervision-host.log"; }

run_busy_host() {  # <home>
  FM_TEST_SEAM=1 FM_TEST_SUPERVISION_HOST_CLOCK="$1/park-clock" FM_WARM_COMPACT_TICK=1 \
    FM_WARM_COMPACT_TRANSCRIPT="$1/transcript.jsonl" FM_SUPERVISOR_TARGET=%1 FM_SUPERVISOR_BACKEND=tmux start_host "$1"
  wait_until 150 watcher_live "$1" || fail "the host never parked: $(cat "$1/host.out")"
  sleep 2
  echo 60 > "$1/park-clock"
}

test_busy_day_starts_a_fresh_session() {
  local home
  home=$(make_home busy-on attended)
  busy_fixture "$home" 3
  run_busy_host "$home"
  wait_until 200 busy_reset_logged "$home" || fail "no busy-day reset: $(cat "$home/state/.supervision-host.log" "$home/host.out")"
  pass "short memory host: a quiet, large, busy park starts a fresh session"
}

test_busy_day_waits_for_enough_finished_tasks() {
  local home
  home=$(make_home busy-short attended)
  busy_fixture "$home" 2
  run_busy_host "$home"
  sleep 4
  ! busy_reset_logged "$home" || fail "two finished tasks started a busy-day reset"
  pass "short memory host: too few finished tasks keep the session"
}

test_empty_rearm_is_dropped_and_a_decision_still_reaches_main
test_busy_day_starts_a_fresh_session
test_busy_day_waits_for_enough_finished_tasks
test_without_the_file_the_rearm_reaches_main
