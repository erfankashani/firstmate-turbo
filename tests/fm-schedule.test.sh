#!/usr/bin/env bash
# Behavior tests for the shared scheduler (bin/fm-schedule.sh and .py): schedule
# file parsing and malformed files, the due rule per cadence, disabled jobs,
# failure isolation, last-run records, and the launchd timer with a fake launchctl.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

SCHED="$ROOT/bin/fm-schedule.sh"
TMP_ROOT=$(fm_test_tmproot fm-schedule)
trap fm_test_cleanup EXIT
export HOME=$TMP_ROOT/user
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
mkdir -p "$HOME" "$TMP_ROOT/firstmate/data" "$TMP_ROOT/firstmate/state" "$TMP_ROOT/firstmate/config/schedules"
MAIN=$(cd "$TMP_ROOT/firstmate" && pwd -P)
export FM_HOME=$MAIN
CONF=$MAIN/config/schedules
STATE=$MAIN/state/schedules
printf '# Projects\n\n- app [direct-PR] - the app\n' > "$MAIN/data/projects.md"

# Wednesday 2026-12-16 12:00 local, so every cadence has a known period.
at() { python3 -c 'import sys, time; print(int(time.mktime((int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), 0, 0, 0, 0, -1))))' "$@"; }
NOW=$(at 2026 12 16 12)
export FM_SCHEDULE_NOW=$NOW

job() {  # <name> <key=value>...
  local name=$1
  shift
  printf '%s\n' "$@" > "$CONF/$name"
}
last() {  # <name> <epoch> <decision> <reason>
  mkdir -p "$STATE"
  printf '%s %s %s\n' "$2" "$3" "$4" > "$STATE/$1.last"
}
reset() { rm -rf "$CONF" "$STATE" "$TMP_ROOT/marks"; mkdir -p "$CONF" "$TMP_ROOT/marks"; }
tick() { bash "$SCHED" tick "$@" 2>&1; }

test_parsing_and_errors() {
  local out
  reset
  job ok 'summary=A fine job' 'scope=firstmate' 'cadence=hourly' 'run=true' '# a comment' 'extra=1'
  job proj 'summary=Scoped' 'scope=project:app' 'cadence=weekly:Mon' 'enabled=no' 'run=true'
  job norun 'cadence=daily'
  job badcad 'cadence=monthly' 'run=true'
  job badscope 'scope=project:ghost' 'cadence=daily' 'run=true'
  job badon 'cadence=daily' 'run=true' 'enabled=maybe'
  printf 'cadence=daily\nrun=true\n' > "$CONF/Bad_Name"
  out=$(bash "$SCHED" list)
  assert_contains "$out" "timer: " "list names the timer"
  assert_contains "$out" "ok " "a valid job is listed"
  assert_contains "$out" "A fine job" "its summary is shown"
  assert_contains "$out" "Weekly on Mon" "the weekly cadence is shown readably"
  assert_contains "$out" "project:app" "the project scope is shown"
  assert_contains "$out" "norun          ERROR missing run=" "a file without run is an error row"
  assert_contains "$out" "badcad         ERROR cadence must be" "an unknown cadence is an error row"
  assert_contains "$out" "badscope       ERROR scope must be firstmate or project:<registered project>" "an unregistered project scope is an error row"
  assert_contains "$out" "badon          ERROR enabled must be yes or no" "a bad enabled value is an error row"
  assert_contains "$out" "Bad_Name       ERROR file name must be" "a bad file name is an error row"
  out=$(tick)
  assert_contains "$out" "norun: error - missing run=" "the tick reports a malformed file instead of skipping it silently"
  rm -rf "$CONF"
  assert_equals "timer: $(bash "$SCHED" list | sed -n '1s/^timer: //p')" "$(bash "$SCHED" list)" "no schedules directory lists nothing but the timer"
  assert_equals "" "$(tick)" "no schedules directory ticks nothing"
  pass "schedule: files are parsed and a malformed one is reported, never skipped silently"
}

test_due_per_cadence() {
  local out
  reset
  job hourly 'cadence=hourly' 'run=true'
  job daily 'cadence=daily' 'run=true'
  job monday 'cadence=weekly:Mon' 'run=true'
  job wed 'cadence=weekly:Wed' 'run=true'
  job friday 'cadence=weekly:Fri' 'run=true'
  out=$(tick --dry-run)
  for n in hourly daily monday wed friday; do
    assert_contains "$out" "$n: due - would run: true" "$n with no record is due"
  done
  assert_absent "$STATE" "a dry run records nothing"

  last hourly "$((NOW - 600))" skip busy
  last daily "$(at 2026 12 16 3)" run ok
  last monday "$(at 2026 12 14 9)" run ok
  last wed "$(at 2026 12 16 1)" run ok
  last friday "$(at 2026 12 11 9)" run ok
  out=$(tick --dry-run)
  for n in hourly daily monday wed friday; do
    assert_contains "$out" "$n: not due" "$n is not due again in the same period"
  done

  last hourly "$((NOW - 3600))" skip busy
  last daily "$(at 2026 12 15 23)" run ok
  last monday "$(at 2026 12 7 9)" run ok
  last wed "$(at 2026 12 9 9)" run ok
  last friday "$(at 2026 12 10 9)" run ok
  out=$(tick --dry-run)
  for n in hourly daily monday wed friday; do
    assert_contains "$out" "$n: due" "$n is due again in the next period (a missed weekday is caught up)"
  done

  last daily "$(at 2026 12 16 3)" skip "usage 85%"
  assert_contains "$(tick --dry-run)" "daily: due" "a skip does not count as done, so a daily retries at the next tick"
  last daily "$(at 2026 12 16 3)" error "exit 1"
  assert_contains "$(tick --dry-run)" "daily: due" "an error is retried too"
  pass "schedule: hourly, daily and weekly jobs are due once per period and retried after a skip or error"
}

test_run_records_and_isolation() {
  local out
  reset
  job a-fails 'cadence=hourly' 'run=echo broke; exit 3'
  job b-works 'cadence=hourly' "run=echo \"\$FM_HOME \$PWD\" > $TMP_ROOT/marks/b; command -v fm-retro.sh >> $TMP_ROOT/marks/b"
  job c-skips 'cadence=daily' 'run=echo "decision: skip - busy: 2 workers"'
  job d-posts 'cadence=daily' 'run=echo "decision: post - quiet, usage 10%"'
  job e-off 'cadence=hourly' 'enabled=no' "run=touch $TMP_ROOT/marks/e"
  out=$(tick)
  assert_contains "$out" "a-fails: error - exit 3: broke" "a failing job is recorded as an error with its last line"
  assert_contains "$out" "b-works: run - ok" "the job after a failing one still runs"
  assert_contains "$out" "c-skips: skip - busy: 2 workers" "a skip line is recorded as a skip with its reason"
  assert_contains "$out" "d-posts: run - quiet, usage 10%" "another decision line is a run with its reason"
  assert_contains "$out" "e-off: disabled" "a disabled job is reported disabled"
  assert_absent "$TMP_ROOT/marks/e" "a disabled job never runs"
  assert_absent "$STATE/e-off.last" "a disabled job leaves no record"
  assert_contains "$(cat "$TMP_ROOT/marks/b")" "$MAIN $MAIN" "a job runs in the home with FM_HOME set"
  assert_contains "$(cat "$TMP_ROOT/marks/b")" "$ROOT/bin/fm-retro.sh" "a job finds the code root's bin on PATH"
  assert_equals "$NOW error exit 3: broke" "$(cat "$STATE/a-fails.last")" "the last-run record holds time, decision and reason"
  assert_equals "$NOW skip busy: 2 workers" "$(cat "$STATE/c-skips.last")" "a skip is recorded with its reason"
  assert_equals "$NOW run quiet, usage 10%" "$(cat "$STATE/d-posts.last")" "a run is recorded with its reason"
  out=$(bash "$SCHED" list)
  assert_contains "$out" "skip: busy: 2 workers" "list shows the last decision and reason"
  pass "schedule: one failing job never stops the others, and every attempt is recorded"
}

test_launchd() {
  local dir=$TMP_ROOT/launchagents plist
  [ "$(uname)" = Darwin ] || { pass "schedule: launchd timer skipped off macOS"; return 0; }
  reset
  job ok 'cadence=hourly' 'run=true'
  cat > "$TMP_ROOT/fakebin/launchctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LAUNCHCTL_LOG"
[ "$1" != print ] || exit "${FAKE_LOADED:-0}"
STUB
  chmod +x "$TMP_ROOT/fakebin/launchctl"
  export LAUNCHCTL_LOG=$TMP_ROOT/launchctl.log FM_LAUNCHD_DIR=$dir
  assert_contains "$(bash "$SCHED" list)" "timer: not installed" "no plist reads as not installed"
  PATH="$TMP_ROOT/fakebin:$PATH" bash "$SCHED" install-launchd >/dev/null || fail "install-launchd failed"
  plist=$(find "$dir" -name 'com.firstmate.schedule.*.plist')
  assert_present "$plist" "the plist is written"
  assert_contains "$(cat "$plist")" "<string>$MAIN</string>" "the plist pins FM_HOME"
  assert_contains "$(cat "$plist")" "<string>$ROOT/bin/fm-schedule.sh</string>" "the plist runs this code root's tick"
  assert_contains "$(cat "$plist")" "<integer>3600</integer>" "the tick is hourly"
  assert_not_contains "$(cat "$plist")" "@" "no placeholder is left"
  python3 -c 'import plistlib,sys; plistlib.load(open(sys.argv[1], "rb"))' "$plist" || fail "the plist is not valid"
  assert_contains "$(cat "$LAUNCHCTL_LOG")" "bootstrap gui/$(id -u) $plist" "the timer is loaded"
  assert_contains "$(PATH="$TMP_ROOT/fakebin:$PATH" bash "$SCHED" list)" "timer: running" "a loaded timer reads as running"
  assert_contains "$(FAKE_LOADED=1 PATH="$TMP_ROOT/fakebin:$PATH" bash "$SCHED" list)" "timer: not loaded" "a plist the system does not know reads as not loaded"
  PATH="$TMP_ROOT/fakebin:$PATH" bash "$SCHED" uninstall-launchd >/dev/null || fail "uninstall failed"
  assert_absent "$plist" "uninstall removes the plist"
  assert_contains "$(cat "$LAUNCHCTL_LOG")" "bootout gui/$(id -u)/com.firstmate.schedule." "uninstall unloads the timer"
  assert_absent "$HOME/Library" "the real LaunchAgents directory is never touched"
  pass "schedule: the launchd timer renders for this home, reports its status and uninstalls"
}

test_retro_example() {
  reset
  cp "$ROOT/docs/examples/schedule-retro" "$CONF/retro"
  assert_not_contains "$(bash "$SCHED" list)" "ERROR" "the documented retro schedule parses"
  assert_contains "$(tick --dry-run)" "retro: due - would run: fm-retro.sh tick --explain" "the retro is a daily job run through its own gate"
  pass "schedule: the example retro schedule is a valid daily job"
}

test_biweekly_and_monthly() {
  local out
  reset
  job every2 'cadence=biweekly:Mon' 'start=2026-12-07' 'run=true'
  job future 'cadence=biweekly:Mon' 'start=2027-01-04' 'run=true'
  job nostart 'cadence=biweekly:Mon' 'run=true'
  job wrongday 'cadence=biweekly:Tue' 'start=2026-12-07' 'run=true'
  job first 'cadence=monthly:Mon' 'run=true'
  out=$(bash "$SCHED" list)
  assert_contains "$out" "Every 2 weeks on Mon" "the biweekly cadence is shown readably"
  assert_contains "$out" "Monthly, first Mon" "the monthly cadence is shown readably"
  assert_contains "$out" "nostart        ERROR biweekly needs start=" "biweekly without an anchor is an error row"
  assert_contains "$out" "wrongday       ERROR biweekly needs start=" "an anchor on the wrong weekday is an error row"
  assert_contains "$out" "next 2027-01-04" "a biweekly job before its anchor shows the anchor as next run"
  assert_contains "$(tick --dry-run)" "future: not due" "a biweekly job waits for its anchor"
  assert_contains "$(tick --dry-run)" "every2: due" "the current biweekly period is due with no record"

  last every2 "$(at 2026 12 8 9)" run ok
  last first "$(at 2026 12 8 9)" run ok
  out=$(tick --dry-run)
  assert_contains "$out" "every2: not due" "a biweekly run this period counts"
  assert_contains "$out" "first: not due" "a monthly run this month counts"
  out=$(bash "$SCHED" list)
  assert_contains "$out" "next 2026-12-21" "the biweekly next run is two weeks after the anchor period"
  assert_contains "$out" "next 2027-01-04" "the monthly next run is the first Monday of next month"

  last every2 "$(at 2026 11 30 9)" run ok
  last first "$(at 2026 11 2 9)" run ok
  out=$(tick --dry-run)
  assert_contains "$out" "every2: due" "a missed biweekly period is caught up"
  assert_contains "$out" "first: due" "a missed month is caught up"
  pass "schedule: biweekly and monthly jobs are due once per period, wait for the anchor and catch up"
}

test_monthly_boundaries() {
  local out
  out=$(python3 -I - "$ROOT/bin" <<'PY'
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("s", sys.argv[1] + "/fm-schedule.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def e(y, mo, dd, h): return int(time.mktime((y, mo, dd, h, 0, 0, 0, 0, -1)))
def d(t): return time.strftime("%Y-%m-%d", time.localtime(t))
# 2027-01-01 is a Friday: January's first Monday is the 4th, so the 1st still counts in December's period.
print("start", d(m.period_start("monthly:Mon", e(2027, 1, 1, 12))))
print("start", d(m.period_start("monthly:Mon", e(2027, 1, 4, 0))))
print("next", d(m.next_run("monthly:Mon", {"at": e(2027, 1, 4, 9), "decision": "run"}, e(2027, 1, 5, 9))))
print("next", d(m.next_run("monthly:Mon", {"at": e(2026, 12, 8, 9), "decision": "run"}, e(2026, 12, 20, 9))))
print("next", d(m.next_run("monthly:Mon", {"at": e(2025, 12, 1, 9), "decision": "run"}, e(2025, 12, 20, 9))))
print("bw", d(m.next_run("biweekly:Mon", {"at": e(2026, 12, 21, 9), "decision": "run"}, e(2026, 12, 25, 9), "2026-12-07")))
PY
)
  assert_contains "$out" "start 2026-12-07" "before the first weekday of a month the previous month still counts"
  assert_contains "$out" "start 2027-01-04" "the first weekday starts the month's period"
  assert_contains "$out" "next 2027-02-01" "monthly next run crosses into February"
  assert_contains "$out" "next 2027-01-04" "monthly next run crosses the year end"
  assert_contains "$out" "next 2026-01-05" "monthly next run for a month starting on a Monday"
  assert_contains "$out" "bw 2027-01-04" "biweekly next run is the anchor plus 14 days"
  pass "schedule: monthly and biweekly next runs are right across month and year boundaries"
}

mkdir -p "$TMP_ROOT/fakebin"
test_biweekly_and_monthly
test_monthly_boundaries
test_parsing_and_errors
test_due_per_cadence
test_run_records_and_isolation
test_launchd
test_retro_example
