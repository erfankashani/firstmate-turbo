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

test_empty_rearm_is_dropped_and_a_decision_still_reaches_main
test_without_the_file_the_rearm_reaches_main
