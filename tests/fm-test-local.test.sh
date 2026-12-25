#!/usr/bin/env bash
# Behavior tests for bin/fm-test-local.sh: hint-derived bounds, the CI-only
# list, a bound hit deferred to CI with its leftovers stopped, the changed-file
# lint, the dashboard progress record, and the orphan leak check. Runs the real
# runner against fixture scripts, never the real suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-test-local)

# A fixture repository holding the real local entry, runner and progress
# writer, a timeout stub that records each bound and reports a bound hit after
# running any script named *hang*, a lint stub that records its paths, and the
# given test scripts (name=body pairs).
make_repo() {  # <dir> <name=body>...
  local repo=$1 pair
  shift
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$ROOT/bin/fm-test-local.sh" "$ROOT/bin/fm-changed-base.sh" "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-progress.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  local bound=$1 arg
  shift
  for arg in "$@"; do
    case "$arg" in tests/*) printf '%s %s\n' "$arg" "$bound" >>"$BOUNDS" ;; esac
    case "$arg" in *hang*) "$@"; return 124 ;; esac
  done
  "$@"
}
SH
  # shellcheck disable=SC2016 # expands inside the stub
  printf '#!/usr/bin/env bash\necho "${FM_LINT_JOBS:-} $*" >>"$LINTED"\nexit "${LINT_RC:-0}"\n' >"$repo/bin/fm-lint.sh"
  chmod +x "$repo/bin/fm-lint.sh"
  printf 'tests/fm-a.test.sh\t100000\n' >"$repo/tests/fm-test-ci-timings.tsv"
  for pair in "$@"; do
    printf '#!/usr/bin/env bash\n%s\n' "${pair#*=}" >"$repo/tests/${pair%%=*}.test.sh"
  done
}

test_local_run_applies_bounds_ci_list_and_progress() {
  local repo=$TMP_ROOT/run out rc progress
  # shellcheck disable=SC2016 # bodies expand inside the fixture scripts
  make_repo "$repo" \
    'fm-a=for _ in $(seq 50); do grep -q "now fm-a" "$PROGRESS_FILE" && break; sleep 0.1; done; cp "$PROGRESS_FILE" "$SNAPSHOT"; echo "ok - a"' \
    'fm-b=echo "not ok - b"; exit 3' \
    'fm-hang=sleep 0' \
    'fm-secondmate-harness=: >"$RAN"' \
    'fm-control-relaunch=: >"$RAN"'
  progress=$TMP_ROOT/data/t1/progress
  rc=0
  out=$(cd "$repo" && BOUNDS="$TMP_ROOT/bounds" RAN="$TMP_ROOT/ran" \
    PROGRESS_FILE="$progress" SNAPSHOT="$TMP_ROOT/snapshot" \
    FM_TASK_ID=t1 FM_DATA_OVERRIDE="$TMP_ROOT/data" \
    bin/fm-test-local.sh tests/fm-a.test.sh tests/fm-b.test.sh tests/fm-hang.test.sh \
      tests/fm-secondmate-harness.test.sh tests/fm-control-relaunch.test.sh 2>&1) || rc=$?
  expect_code 1 "$rc" "a run with a real failure"
  [ ! -e "$TMP_ROOT/ran" ] || fail "a CI-only script ran locally"
  assert_contains "$out" 'tests/fm-b.test.sh FAILED: exit 3' "a failure is named with its exit"
  assert_contains "$out" 'tests/fm-hang.test.sh skipped locally - exceeded local bound, left for GitHub CI (Mac/Linux mismatch)' "a bound hit is deferred, not failed"
  assert_contains "$out" 'tests/fm-secondmate-harness.test.sh left for GitHub CI (Mac/Linux mismatch)' "a CI-only script is named"
  assert_contains "$out" 'fm-test-local: 5 of 5 (100%): 1 passed, 1 failed, 3 deferred to CI' "the summary counts every script"
  assert_grep 'tests/fm-a.test.sh 300' "$TMP_ROOT/bounds" "a hinted script is bound at 3x its hint"
  assert_grep 'tests/fm-b.test.sh 180' "$TMP_ROOT/bounds" "an unhinted script is bound at the floor"
  [ ! -e "$TMP_ROOT/linted" ] || fail "named scripts must not trigger the changed-file lint"
  [ "$(cat "$progress")" = 'fail tests 5/5 5 of 5 (100%): 1 passed, 1 failed, 3 deferred to CI' ] \
    || fail "final progress record: $(cat "$progress")"
  [ "$(cat "$TMP_ROOT/snapshot")" = 'running tests 0/5 0 of 5 (0%): 0 passed, 0 failed, 0 deferred to CI; now fm-a.test.sh' ] \
    || fail "mid-run progress record: $(cat "$TMP_ROOT/snapshot")"
  pass "fm-test-local: hinted bounds, the CI-only list, bound hits deferred, and the progress record"
}

test_bound_hit_leftovers_are_stopped_and_verified() {
  local repo=$TMP_ROOT/cut out rc pid
  # shellcheck disable=SC2016 # the body expands inside the fixture script
  make_repo "$repo" 'fm-hang=( sleep 300 >"$TMPDIR/held" 2>&1 & echo $! >"$LINGER" ); echo "ok - started"'
  rc=0
  out=$(cd "$repo" && BOUNDS="$TMP_ROOT/bounds2" LINGER="$TMP_ROOT/linger2" \
    fm_run_timed 60 bin/fm-test-local.sh tests/fm-hang.test.sh 2>&1) || rc=$?
  pid=$(cat "$TMP_ROOT/linger2")
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    fail "the cut script's leftover $pid was left running"
  fi
  expect_code 0 "$rc" "a bound hit is not a failure"
  assert_contains "$out" 'left running after tests/fm-hang.test.sh; stopped:' "the stopped leftover is named"
  assert_contains "$out" 'fm-test-local: 1 of 1 (100%): 0 passed, 0 failed, 1 deferred to CI' "deferred, and not counted as a leak"
  pass "fm-test-local: a script cut at its bound is deferred to CI and every leftover it left is stopped"
}

test_changed_selection_is_the_default_and_lints_changed_files() {
  local repo=$TMP_ROOT/changed out rc
  make_repo "$repo" 'fm-a=echo "ok - a"' 'fm-b=exit 1'
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$repo/tests/fm-a.test.sh"
  rc=0
  out=$(cd "$repo" && BOUNDS="$TMP_ROOT/bounds3" LINTED="$TMP_ROOT/linted3" bin/fm-test-local.sh --base HEAD 2>&1) || rc=$?
  expect_code 0 "$rc" "only the changed passing script runs"
  assert_contains "$out" 'fm-test-local: 1 of 1 (100%): 1 passed, 0 failed, 0 deferred to CI' "the changed script alone"
  [ "$(cat "$TMP_ROOT/linted3")" = '1 tests/fm-a.test.sh' ] || fail "lint call: $(cat "$TMP_ROOT/linted3")"
  rc=0
  out=$(cd "$repo" && BOUNDS="$TMP_ROOT/bounds3" LINTED="$TMP_ROOT/linted3" LINT_RC=1 bin/fm-test-local.sh --base HEAD 2>&1) || rc=$?
  expect_code 1 "$rc" "a lint failure fails the run"
  assert_contains "$out" '1 passed, 0 failed, 0 deferred to CI; lint failed' "the summary names the lint failure"
  rc=0
  out=$(cd "$repo" && bin/fm-test-local.sh --base HEAD tests/fm-b.test.sh 2>&1) || rc=$?
  expect_code 2 "$rc" "--base with script paths"
  pass "fm-test-local: changed-file selection is the default, lints the changed files one job at a time, and --base cannot mix with paths"
}

test_orphan_left_by_a_test_is_reported_and_stopped() {
  local repo=$TMP_ROOT/leak out rc pid keep
  # The first linger holds a file in the run's TMPDIR, as a leaked watcher holds
  # its test home; the second only runs the same code, as a dashboard started
  # meanwhile would, and must be left alone.
  # shellcheck disable=SC2016 # the body expands inside the fixture script
  make_repo "$repo" 'fm-leak=bin=$(pwd -P)/bin/fm-linger.sh; ( "$bin" >"$TMPDIR/linger.out" 2>&1 & echo $! >"$LINGER" ); ( cd / || exit; "$bin" >/dev/null 2>&1 & echo $! >"$KEEP" ); echo "ok - leak"'
  printf '#!/usr/bin/env bash\nwhile :; do sleep 1; done\n' >"$repo/bin/fm-linger.sh"
  chmod +x "$repo/bin/fm-linger.sh"
  rc=0
  out=$(cd "$repo" && BOUNDS="$TMP_ROOT/bounds4" LINGER="$TMP_ROOT/linger" KEEP="$TMP_ROOT/keep" \
    fm_run_timed 60 bin/fm-test-local.sh tests/fm-leak.test.sh 2>&1) || rc=$?
  [ "$rc" -ne 124 ] || fail "the leak check did not end within 60s: $out"
  pid=$(cat "$TMP_ROOT/linger")
  keep=$(cat "$TMP_ROOT/keep")
  kill -0 "$keep" 2>/dev/null || fail "a process holding nothing of the run was stopped"
  kill "$keep" 2>/dev/null
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    fail "the orphaned process $pid was left running"
  fi
  expect_code 0 "$rc" "a leak is reported, not a test failure"
  assert_contains "$out" 'LEAKED: 1 process(es) left running after tests/fm-leak.test.sh; stopped:' "the leak is named with its script"
  assert_contains "$out" "$pid " "the leaked process is shown"
  assert_contains "$out" 'fm-test-local: 1 of 1 (100%): 1 passed, 0 failed, 0 deferred to CI, 1 leaked' "the summary counts the leak"
  pass "fm-test-local: a process a test leaves orphaned is reported and stopped, and nothing else is"
}

fm_test_run \
  test_local_run_applies_bounds_ci_list_and_progress \
  test_bound_hit_leftovers_are_stopped_and_verified \
  test_changed_selection_is_the_default_and_lints_changed_files \
  test_orphan_left_by_a_test_is_reported_and_stopped
