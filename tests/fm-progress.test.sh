#!/usr/bin/env bash
# Behavior tests for bin/fm-progress.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-progress)
FILE="$TMP_ROOT/data/t1/progress"

progress() { FM_HOME="$TMP_ROOT" FM_DATA_OVERRIDE='' "$ROOT/bin/fm-progress.sh" t1 "$@"; }

is_file() {
  [ "$(cat "$FILE")" = "$1" ] || fail "$2: got
$(cat "$FILE")"
}

test_lifecycle() {
  progress plan lint unit e2e || fail "plan failed"
  is_file $'pending lint\npending unit\npending e2e' "plan lists steps in order"
  progress start unit --about 'unit  tests' --total 40 || fail "start failed"
  progress tick unit 12 || fail "tick failed"
  is_file $'pending lint\nrunning unit 12/40 unit  tests\npending e2e' "tick keeps the description"
  progress "done" unit || fail "done failed"
  progress start e2e --about 'browser flow' || fail "start failed"
  progress fail e2e || fail "fail failed"
  progress plan lint ship || fail "replan failed"
  is_file $'pending lint\ndone unit 40/40 unit  tests\nfail e2e browser flow\npending ship' "done fills the count; replan only adds"
  progress start 'extra[1]*' || fail "unplanned start failed"
  assert_grep 'running extra[1]*' "$FILE" "unplanned step is added"
  pass "fm-progress: plan, start, tick, done, fail rewrite one line per step"
}

test_refusals() {
  local before
  before=$(cat "$FILE")
  progress start 'two words' 2>/dev/null && fail "accepted a two-word step name"
  progress tick lint 3 2>/dev/null && fail "accepted a tick without a total"
  progress start lint --total none 2>/dev/null && fail "accepted a non-numeric total"
  is_file "$before" "refused calls must not change the file"
  [ ! -e "$FILE.lock" ] || fail "a refused call left the lock behind"
  env -u FM_HOME -u FM_DATA_OVERRIDE "$ROOT/bin/fm-progress.sh" t1 plan x 2>/dev/null \
    && fail "ran without a home"
  pass "fm-progress: refuses bad input without touching the record"
}

test_parallel_writers() {
  local i
  rm -f "$FILE"
  for i in 1 2 3 4 5 6 7 8; do progress start "s$i" & done
  wait
  [ "$(grep -c '^running ' "$FILE")" = 8 ] || fail "parallel writers lost a step: $(cat "$FILE")"
  pass "fm-progress: parallel writers keep every step"
}

test_lifecycle
test_refusals
test_parallel_writers
