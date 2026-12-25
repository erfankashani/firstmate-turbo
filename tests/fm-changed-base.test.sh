#!/usr/bin/env bash
# Behavior tests for bin/fm-changed-base.sh, the single owner of the diff base
# for every changed-files tool, on a fork whose default branch is not main: the
# pull request target in CI, the default branch locally, an explicit ref over
# both, and no silent fall back to an upstream mainline.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OWNER="$ROOT/bin/fm-changed-base.sh"
LINUX_CHECK="$ROOT/bin/fm-test-linux.sh"
TMP_ROOT=$(fm_test_tmproot fm-changed-base)
assert_present "$OWNER" "bin/fm-changed-base.sh is missing"

GIT_IDENT=(-c user.email=t@example.invalid -c user.name=test)

# A fork: upstream main is behind and unrelated to the fork's default branch
# turbo, whose tests/turbo-only.test.sh is already merged; the feature branch
# adds tests/feature.test.sh.
make_fork() {  # <dir> [with-origin-head]
  local dir=$1
  mkdir -p "$dir/tests"
  git -C "$dir" init -q -b main
  printf 'x\n' > "$dir/README.md"
  git -C "$dir" add -A
  git -C "$dir" "${GIT_IDENT[@]}" commit -q -m upstream
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  git -C "$dir" checkout -q -b turbo
  printf 'x\n' > "$dir/tests/turbo-only.test.sh"
  git -C "$dir" add -A
  git -C "$dir" "${GIT_IDENT[@]}" commit -q -m turbo
  git -C "$dir" update-ref refs/remotes/origin/turbo HEAD
  git -C "$dir" update-ref refs/remotes/origin/release HEAD
  [ "${2:-}" = no-origin-head ] || git -C "$dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/turbo
  git -C "$dir" checkout -q -b feature
  printf 'x\n' > "$dir/tests/feature.test.sh"
  git -C "$dir" add -A
  git -C "$dir" "${GIT_IDENT[@]}" commit -q -m feature
}

base_of() {  # <dir> [explicit] - env is the caller's
  "$BASH" "$OWNER" "$@"
}

test_local_base_is_the_default_branch() {
  local repo="$TMP_ROOT/local"
  make_fork "$repo"
  assert_equals origin/turbo "$(GITHUB_ACTIONS='' GITHUB_BASE_REF='' base_of "$repo")" "local base on a fork"
  pass "locally the default branch is the base, not upstream main"
}

test_ci_base_is_the_pull_request_target() {
  local repo="$TMP_ROOT/ci"
  make_fork "$repo"
  assert_equals origin/turbo "$(GITHUB_ACTIONS=true GITHUB_BASE_REF=turbo base_of "$repo")" "CI base for a turbo pull request"
  assert_equals origin/release "$(GITHUB_ACTIONS=true GITHUB_BASE_REF=release base_of "$repo")" "CI base for a release pull request"
  pass "in CI the pull request's own target is the base, even when it is not the default branch"
}

test_explicit_base_wins() {
  local repo="$TMP_ROOT/explicit"
  make_fork "$repo"
  assert_equals origin/release "$(GITHUB_ACTIONS=true GITHUB_BASE_REF=turbo base_of "$repo" origin/release)" "explicit over CI"
  assert_equals HEAD~1 "$(GITHUB_ACTIONS='' GITHUB_BASE_REF='' base_of "$repo" HEAD~1)" "explicit over local"
  pass "an explicit base wins over CI and local defaults"
}

test_missing_ci_target_stops_instead_of_guessing() {
  local repo="$TMP_ROOT/missing" out rc=0
  make_fork "$repo"
  out=$(GITHUB_ACTIONS=true GITHUB_BASE_REF=gone base_of "$repo" 2>&1) || rc=$?
  assert_equals 2 "$rc" "missing target exit status"
  assert_contains "$out" "origin/gone is not fetched" "missing target message"
  assert_not_contains "$out" "origin/main" "must not name a fallback mainline"
  pass "a pull request target that is not fetched stops with a clear error"
}

test_mainline_is_only_the_last_resort() {
  local repo="$TMP_ROOT/last" out rc=0
  make_fork "$repo" no-origin-head
  assert_equals origin/main "$(GITHUB_ACTIONS='' GITHUB_BASE_REF='' base_of "$repo")" "no origin/HEAD falls back to origin/main"
  git -C "$repo" update-ref -d refs/remotes/origin/main
  assert_equals main "$(GITHUB_ACTIONS='' GITHUB_BASE_REF='' base_of "$repo")" "no origin/main falls back to main"
  git -C "$repo" branch -D main -q 2>/dev/null || git -C "$repo" branch -q -D main
  out=$(GITHUB_ACTIONS='' GITHUB_BASE_REF='' base_of "$repo" 2>&1) || rc=$?
  assert_equals 2 "$rc" "no base exit status"
  assert_contains "$out" "pass --base" "no base message"
  pass "a mainline is used only when nothing better exists"
}

test_test_linux_selects_against_the_fork_default() {
  local repo="$TMP_ROOT/linux" out
  make_fork "$repo"
  out=$(cd "$repo" && GITHUB_ACTIONS='' GITHUB_BASE_REF='' "$BASH" "$LINUX_CHECK" --list 2>&1) || fail "--list failed: $out"
  assert_equals "tests/feature.test.sh" "$out" "local selection diffs against the fork default"
  out=$(cd "$repo" && GITHUB_ACTIONS=true GITHUB_BASE_REF=turbo "$BASH" "$LINUX_CHECK" --list 2>&1) || fail "--list failed: $out"
  assert_equals "tests/feature.test.sh" "$out" "CI selection diffs against the pull request target"
  pass "fm-test-linux.sh selects only the branch's own tests on a fork"
}

fm_test_run test_local_base_is_the_default_branch test_ci_base_is_the_pull_request_target \
  test_explicit_base_wins test_missing_ci_target_stops_instead_of_guessing \
  test_mainline_is_only_the_last_resort test_test_linux_selects_against_the_fork_default
