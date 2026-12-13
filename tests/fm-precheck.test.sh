#!/usr/bin/env bash
# Behavior tests for bin/fm-precheck.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity
TMP_ROOT=$(fm_test_tmproot fm-precheck)
PRECHECK="$ROOT/bin/fm-precheck.sh"
RUNS="$TMP_ROOT/runs"

make_repo() {  # <name> -> prints a clone on branch work, with an origin
  local origin="$TMP_ROOT/$1-origin" repo="$TMP_ROOT/$1"
  git init -q -b main "$origin"
  git -C "$origin" commit -q --allow-empty -m base
  git clone -q "$origin" "$repo"
  git -C "$repo" checkout -q -b work
  printf '%s\n' "$repo"
}

declare_checks() {  # <repo> <line>...
  local repo=$1
  shift
  printf '%s\n' "$@" > "$repo/.fm-precheck"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m checks
}

precheck() {  # <repo> [args] -> sets OUT and RC
  local repo=$1
  shift
  OUT=$( cd "$repo" && RUNS="$RUNS" bash "$PRECHECK" "$@" 2>&1 )
  RC=$?
}

runs() { wc -l < "$RUNS" 2>/dev/null | tr -d ' '; }

test_pass_then_skip_on_the_same_tree() {
  local repo
  repo=$(make_repo pass)
  : > "$RUNS"
  # shellcheck disable=SC2016 # RUNS expands when the check runs.
  declare_checks "$repo" '# comment' '' 'echo ran >> "$RUNS"' 'true'
  precheck "$repo"
  expect_code 0 "$RC" "a passing pre-check ($OUT)"
  assert_contains "$OUT" "PASS - 2 command(s); log: " "pass summary"
  git -C "$repo" commit -q --allow-empty -m 'same tree'
  precheck "$repo"
  expect_code 0 "$RC" "a repeat pre-check ($OUT)"
  assert_contains "$OUT" "skipped, this tree already passed" "same tree was not skipped"
  [ "$(runs)" = 1 ] || fail "checks ran again on the same tree"
  echo new > "$repo/file"
  git -C "$repo" add file
  git -C "$repo" commit -q -m change
  precheck "$repo"
  [ "$(runs)" = 2 ] || fail "a changed tree was not checked again"
  pass "fm-precheck: passes, and skips an unchanged tree"
}

test_failure_names_the_command_and_is_not_saved() {
  local repo log
  repo=$(make_repo failing)
  declare_checks "$repo" 'true' 'echo boom; exit 3' 'echo never >> never'
  precheck "$repo"
  expect_code 1 "$RC" "a failing pre-check"
  assert_contains "$OUT" "FAIL - exit 3 from: echo boom; exit 3 (log: " "failure summary"
  log=${OUT##*log: }
  assert_grep boom "${log%)}" "the log lacks the command output"
  assert_absent "$repo/never" "a command ran after the failure"
  precheck "$repo"
  expect_code 1 "$RC" "a failed tree must run again"
  pass "fm-precheck: a failure stops with the command and log, and is rerun"
}

test_no_config_skips() {
  local repo
  repo=$(make_repo none)
  precheck "$repo"
  expect_code 0 "$RC" "a project without .fm-precheck ($OUT)"
  assert_contains "$OUT" "SKIP - no checks declared in .fm-precheck" "skip note"
  pass "fm-precheck: a project with no config is skipped with a note"
}

test_stale_base_dirty_tree_and_writing_checks_fail() {
  local repo
  repo=$(make_repo stale)
  declare_checks "$repo" 'true'
  precheck "$repo"
  git -C "$TMP_ROOT/stale-origin" commit -q --allow-empty -m moved
  precheck "$repo"
  expect_code 1 "$RC" "a branch behind its base, even on a passed tree"
  assert_contains "$OUT" "does not contain the current main" "stale base summary"
  git -C "$repo" rebase -q origin/main
  : > "$repo/untracked"
  precheck "$repo"
  assert_contains "$OUT" "uncommitted changes" "dirty tree summary"
  rm "$repo/untracked"
  declare_checks "$repo" 'echo x > written'
  precheck "$repo"
  expect_code 1 "$RC" "checks that write into the tree"
  assert_contains "$OUT" "the checks changed the worktree" "writing checks summary"
  pass "fm-precheck: refuses a stale base, a dirty tree, and checks that write"
}

test_pass_then_skip_on_the_same_tree
test_failure_names_the_command_and_is_not_saved
test_no_config_skips
test_stale_base_dirty_tree_and_writing_checks_fail
