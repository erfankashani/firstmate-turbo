#!/usr/bin/env bash
# Captain-hold choices: options and recommended pick through hold, snapshot, answer.
set -u
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-captain-hold-choices)
TASKS_AXI_BIN=$(command -v tasks-axi || true)
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

snapshot_row() {  # <home> <id>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" \
    FM_CONFIG_OVERRIDE="$1/config" PATH="$1/fakebin:$PATH" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json \
    | jq -cS --arg id "$2" '.backlog.records[] | select(.id == $id) | [.hold_options, .hold_recommend]'
}

body_of() { tasks_in "$1" show "$2" --full; }

choose() {  # <home> <id> [extra hold args...]
  local home=$1 id=$2
  shift 2
  run_captain "$home" hold "$id" --title "Pick one" --reason "choice pending" --repo sample \
    --option 'a=Ship it (now)' --option 'b=Wait' --option-detail 'b=until "Friday" = safe' \
    --recommend a "$@"
}

test_hold_records_options_for_the_snapshot() {
  local home row
  home=$(make_home choices-snapshot)
  choose "$home" sample-call >/dev/null || fail "hold with options failed"
  row=$(snapshot_row "$home" sample-call)
  [ "$row" = '[[{"key":"a","label":"Ship it (now)"},{"detail":"until \"Friday\" = safe","key":"b","label":"Wait"}],"a"]' ] \
    || fail "unexpected snapshot choices: $row"
  run_captain "$home" hold sample-call --reason "new question" >/dev/null || fail "re-hold failed"
  row=$(snapshot_row "$home" sample-call)
  [ "$row" = '[null,null]' ] || fail "a re-hold without options kept stale choices: $row"
  pass "hold records options and recommendation for the snapshot"
}

test_invalid_options_are_refused() {
  local home args
  home=$(make_home choices-invalid)
  for args in '--option a=A --recommend z' '--option a=A --option a=B --recommend a' \
    '--option a=A' '--recommend a' '--option a --recommend a' '--option reconcile=R --recommend reconcile' \
    '--option a=A --option-detail z=D --recommend a'; do
    # shellcheck disable=SC2086 # each case is a list of simple words
    ! run_captain "$home" hold sample-bad --title Bad --reason bad --repo sample $args >/dev/null 2>&1 \
      || fail "accepted invalid choices: $args"
  done
  ! grep -q sample-bad "$home/data/backlog.md" || fail "a refused hold still wrote the task"
  pass "invalid option lists are refused before any write"
}

test_answer_records_the_picked_option() {
  local home file body
  home=$(make_home choices-answer)
  file="$home/decision.txt"
  printf 'Ship it\n' > "$file"
  choose "$home" sample-pick >/dev/null || fail "hold failed"
  ! run_captain "$home" answer sample-pick --decision-file "$file" --option z >/dev/null 2>&1 \
    || fail "accepted a pick that was never offered"
  run_captain "$home" answer sample-pick --decision-file "$file" --release --option b >/dev/null \
    || fail "answer with a pick failed"
  body=$(body_of "$home" sample-pick)
  assert_contains "$body" 'Picked option: b' "the answer record lost the pick"
  assert_contains "$body" 'Offered options: fm-hold-v1:' "the answer record lost the offered options"
  assert_not_contains "$body" 'Captain hold options:' "the released task kept live options"
  run_captain "$home" answer sample-pick --decision-file "$file" --release --option b >/dev/null \
    || fail "an exact replay was refused"
  ! run_captain "$home" answer sample-pick --decision-file "$file" --release --option a >/dev/null 2>&1 \
    || fail "a replay with a different pick was accepted"

  choose "$home" sample-keyed >/dev/null || fail "hold failed"
  printf 'sample-keyed\ta\tShip it\n' | run_captain "$home" answers --source board >/dev/null \
    || fail "keyed answer failed"
  assert_contains "$(body_of "$home" sample-keyed)" 'Picked option: a' "a keyed pick was not recorded"
  pass "answers name the picked option"
}

test_land_hold_needs_a_body() {
  local home
  home=$(make_home choices-land)
  run_captain "$home" hold land-call --title "Land it" --reason "all checks green" --repo sample \
    --option 'land=Land it' --option 'wait=Wait' --recommend land >/dev/null 2>&1 && fail "a land hold with a thin reason was accepted"
  run_captain "$home" hold land-call --title "Land it" --repo sample --option 'land=Land it' --option 'wait=Wait' --recommend land \
    --reason "Adds retry to the sync job and leaves the schema alone; tested with the sync suite and one live run. https://github.com/example/repo/pull/1" \
    >/dev/null || fail "a land hold with a full body was refused"
  pass "a land or merge hold needs a body with the PR URL"
}

test_hold_without_options_is_unchanged() {
  local home file body
  home=$(make_home choices-none)
  file="$home/decision.txt"
  printf 'go\n' > "$file"
  run_captain "$home" hold sample-plain --title Plain --reason plain --repo sample >/dev/null || fail "hold failed"
  [ "$(snapshot_row "$home" sample-plain)" = '[null,null]' ] || fail "plain hold grew choices"
  run_captain "$home" answer sample-plain --decision-file "$file" >/dev/null || fail "plain answer failed"
  body=$(body_of "$home" sample-plain)
  assert_not_contains "$body" 'ption' "plain hold records mention options"
  pass "holds without options keep working unchanged"
}

test_hold_records_options_for_the_snapshot
test_invalid_options_are_refused
test_answer_records_the_picked_option
test_hold_without_options_is_unchanged
test_land_hold_needs_a_body
