#!/usr/bin/env bash
# tests/fm-spawn-summary-required.test.sh - a new ship or scout spawn refuses
# until data/<id>/summary.md has a real title and all four sections filled.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-summary-required)
STUB_BODY='\n## What\n\n## Approach given to the worker\n\n## Why\n\n## Who and where\n'

# run_case <name> <summary-printf-format|-> [spawn-flags...]; sets OUT, STATUS, HOME_DIR, ID.
run_case() {
  local name=$1 summary=$2 case_dir proj wt fakebin
  shift 2
  ID=$name
  case_dir="$TMP_ROOT/$name"
  HOME_DIR="$case_dir/home"; proj="$case_dir/project"; wt="$case_dir/wt"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$ID"
  rm -f "$HOME_DIR/data/$ID/summary.md"
  # shellcheck disable=SC2059
  [ "$summary" = - ] || printf "$summary" > "$HOME_DIR/data/$ID/summary.md"
  OUT=$(FM_TEST_NO_SUMMARY=1 FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" FM_FAKE_PANE_LOG="$case_dir/pane.log" \
    fm_test_run_spawn "$HOME_DIR" "$wt" "$fakebin" "$ID" "$proj" --mode no-mistakes --yolo off "$@")
  STATUS=$?
}

assert_refused() {
  [ "$STATUS" -ne 0 ] || fail "$1: spawn should have refused: $OUT"
  assert_contains "$OUT" "$HOME_DIR/data/$ID/summary.md" "$1: refusal must name the file"
  assert_contains "$OUT" "Orbit card" "$1: refusal must say the summary is read on the card"
  assert_contains "$OUT" "rerun the same spawn command" "$1: refusal must say to rerun"
  [ ! -e "$HOME_DIR/state/$ID.meta" ] || fail "$1: a refused spawn must not publish task state"
}

test_missing_file_writes_stub_and_refuses() {
  run_case missing -
  assert_refused missing
  assert_contains "$OUT" "does not exist" "missing: refusal must say the file is missing"
  assert_grep '## Who and where' "$HOME_DIR/data/$ID/summary.md" "missing: the stub template was not written"
  pass "a missing summary is stubbed and the spawn refuses"
}

test_stub_refuses_listing_every_section() {
  run_case stub "# Real title$STUB_BODY"
  assert_refused stub
  local heading
  for heading in "## What" "## Approach given to the worker" "## Why" "## Who and where"; do
    assert_contains "$OUT" "section '$heading' is missing or empty" "stub: $heading not named"
  done
  pass "an unfilled stub names all four empty sections"
}

test_one_empty_section_refuses() {
  run_case onegap '# Real title\n\n## What\nx\n\n## Approach given to the worker\ny\n\n## Why\n\n## Who and where\nz\n'
  assert_refused onegap
  assert_contains "$OUT" "section '## Why' is missing or empty" "onegap: empty section not named"
  assert_not_contains "$OUT" "section '## What'" "onegap: a filled section was reported"
  pass "one empty section refuses and names only that section"
}

test_bare_id_title_refuses() {
  run_case bareid '# bareid\n\n## What\nx\n\n## Approach given to the worker\ny\n\n## Why\nw\n\n## Who and where\nz\n'
  assert_refused bareid
  assert_contains "$OUT" "bare task id" "bareid: refusal must name the title problem"
  pass "a bare task id title refuses"
}

test_filled_summary_launches() {
  run_case filled '# Real title\n\n## What\nx\n\n## Approach given to the worker\ny\n\n## Why\nw\n\n## Who and where\nz\n'
  [ "$STATUS" -eq 0 ] || fail "filled: spawn should succeed: $OUT"
  pass "a fully filled summary launches"
}

test_relaunch_is_unaffected() {
  run_case relaunch '# Real title\n\n## What\nx\n\n## Approach given to the worker\ny\n\n## Why\nw\n\n## Who and where\nz\n'
  [ "$STATUS" -eq 0 ] || fail "relaunch: first spawn should succeed: $OUT"
  printf '# relaunch\n' > "$HOME_DIR/data/$ID/summary.md"
  local fakebin="$TMP_ROOT/relaunch/fake/fakebin"
  OUT=$(FM_TEST_NO_SUMMARY=1 FM_FAKE_LAUNCH_LOG="$TMP_ROOT/relaunch/launch.log" FM_FAKE_PANE_LOG="$TMP_ROOT/relaunch/pane.log" \
    fm_test_run_spawn "$HOME_DIR" "$TMP_ROOT/relaunch/wt" "$fakebin" "$ID" "$TMP_ROOT/relaunch/project" --relaunch)
  assert_not_contains "$OUT" "captain-facing summary" "relaunch: the summary check must not run"
  pass "a relaunch skips the summary check"
}

test_missing_file_writes_stub_and_refuses
test_stub_refuses_listing_every_section
test_one_empty_section_refuses
test_bare_id_title_refuses
test_filled_summary_launches
test_relaunch_is_unaffected
