#!/usr/bin/env bash
# Behavior tests for the retro's deterministic half (bin/fm-retro.sh and
# bin/fm-retro-digest.py): the digest and its flagged anomalies over fixture
# records, the watermark that completed retros move, the tick gate (config,
# quiet, quota, double-post guard) and the move into config/schedules/retro.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

RETRO="$ROOT/bin/fm-retro.sh"
TMP_ROOT=$(fm_test_tmproot fm-retro)
trap fm_test_cleanup EXIT
export HOME=$TMP_ROOT/user
unset CLAUDE_CONFIG_DIR PI_CODING_AGENT_DIR NM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
mkdir -p "$HOME" "$TMP_ROOT/firstmate/data/token-usage-study" "$TMP_ROOT/firstmate/state" "$TMP_ROOT/firstmate/config"
MAIN=$(cd "$TMP_ROOT/firstmate" && pwd -P)
export FM_HOME=$MAIN
SESSION=$HOME/.claude/projects/$(printf '%s' "$MAIN" | sed 's/[^A-Za-z0-9]/-/g')/session.jsonl

write_fixture() {
  cat > "$MAIN/data/backlog.md" <<'MD'
## In flight
- [ ] heavy - Heavy task (repo: app) (kind: ship) (since 2026-12-01)

## Queued
- [ ] held - Merge call (repo: app) (kind: captain) (since 2026-01-01) (hold: decide) (hold-kind: captain)

## Done
MD
  : > "$MAIN/data/done-archive.md"
  printf '\n## Archived 2026-12-06\n' >> "$MAIN/data/done-archive.md"
  for id in fast-a fast-b fast-c noisy idle; do
    printf -- '- [x] %s - Task %s (repo: app) (kind: scout) (done %s)\n' "$id" "$id" "$(date +%Y-%m-%d)" >> "$MAIN/data/done-archive.md"
  done
  mkdir -p "$MAIN/data/fast-a"
  printf '# Report\n' > "$MAIN/data/fast-a/report.md"
  printf '# Study\n' > "$MAIN/data/token-usage-study/report.md"
  printf 'one learning\n' > "$MAIN/data/learnings.md"
  printf 'done [at=%s]: ready in branch\n' "$(($(date +%s) - 120))" > "$MAIN/state/heavy.status"

  python3 -I - "$HOME" "$MAIN" <<'PY'
import json, os, re, sqlite3, sys, time
from datetime import datetime, timezone
home, main = sys.argv[1:]
now = time.time()

def when(age):
    return datetime.fromtimestamp(now - age, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")

def call(ident, model, age, **usage):
    return {"type": "assistant", "timestamp": when(age), "requestId": "r" + ident, "cwd": "/x/app",
            "message": {"id": "m" + ident, "model": model, "usage": usage}}

def worker(task, *calls):
    path = "%s/.claude/projects/-x--treehouse-app-%s-app/s.jsonl" % (home, task)
    os.makedirs(os.path.dirname(path))
    with open(path, "w") as f:
        for record in [{"type": "user", "content": "read %s/state/%s.inbox" % (main, task)}, *calls]:
            f.write(json.dumps(record, separators=(",", ":")) + "\n")

for n, task in enumerate(("fast-a", "fast-b", "fast-c")):
    worker(task, call(task + "1", "claude-sonnet-5-5", 7200 + n, input_tokens=100000),
           call(task + "2", "claude-sonnet-5-5", 6600 + n, input_tokens=100000))
# Ten 1M-token calls 25 minutes apart: about $40 over almost four hours of work.
worker("heavy", *[call("h%d" % i, "claude-opus-5-5", 20000 - i * 1500, input_tokens=1000000) for i in range(10)])
# A call from before the window must not count.
worker("old", call("o", "claude-opus-5-5", 9 * 86400, input_tokens=9000000))

with open(main + "/state/branch-outcomes.jsonl", "w") as f:
    for i in range(16):
        f.write(json.dumps({"epoch": int(now - 3600 - i), "task": "noisy", "wake": "stale: x", "verdict": "routine", "silent": True}) + "\n")
    f.write(json.dumps({"epoch": int(now - 9 * 86400), "task": "noisy", "wake": "stale: old", "verdict": "routine", "silent": True}) + "\n")
    f.write(json.dumps({"epoch": int(now - 60), "task": "fast-a", "wake": "signal: done", "verdict": "captain", "silent": False}) + "\n")

os.makedirs(home + "/.no-mistakes")
db = sqlite3.connect(home + "/.no-mistakes/state.sqlite")
db.executescript("""create table repos (id text, working_path text);
create table runs (id text, repo_id text, branch text, status text, created_at int);
create table step_results (id text, run_id text, step_name text, step_order int, status text, duration_ms int);
create table step_rounds (step_result_id text, round int);""")
for n in range(3):
    db.execute("insert into runs values (?, 'r', 'fm/heavy', 'failed', ?)", ("run%d" % n, int(now - 3600 * (n + 1))))
    db.execute("insert into step_results values (?, ?, 'review', 1, 'failed', 60000)", ("step%d" % n, "run%d" % n))
    for rnd in range(1, 4):
        db.execute("insert into step_rounds values (?, ?)", ("step%d" % n, rnd))
db.commit()
PY
}

digest() { bash "$RETRO" digest "$@"; }
matches() { printf '%s\n' "$2" | grep -Eq -- "$1" || fail "$3 (no match for $1)"$'\n'"$2"; }
lacks() { ! printf '%s\n' "$2" | grep -Eq -- "$1" || fail "$3 (unexpected match for $1)"; }

test_digest_flags_outliers() {
  local out
  out=$(digest --since 1d) || fail "digest failed"
  assert_contains "$out" "# Retro digest" "the digest has its heading"
  assert_contains "$out" "wakes handled: 17 (16 silent)  by verdict: routine 16, captain 1" "wakes in the window are counted, an older one is not"
  matches "^heavy ship app in flight active=3h" "$out" "a task's active time is the gaps between its records"
  matches "^heavy .* runs=3/rounds=6 .* cost=\\\$40\\.00 claude-opus-5-5" "$out" "review runs, fix rounds, cost and model come from the records"
  matches "^fast-a scout app archived active=10m .* cost=\\\$0\\.40 claude-sonnet-5-5" "$out" "an archived task is listed with its own cost"
  assert_contains "$out" "- heavy: [time]" "a long task is flagged"
  assert_contains "$out" "[tokens] \$40.00 vs window median" "a costly task is flagged against the window median"
  assert_contains "$out" "[iterations] 3 review runs, 6 fix rounds, 3 failed steps" "repeated review is flagged"
  assert_contains "$out" "- noisy: [ways of working] 16 stale wakes" "repeated stale wakes are flagged"
  matches "^- held: \\[ways of working\\] captain hold open for [0-9]+ days" "$out" "a long captain hold is flagged"
  matches "^    session log: .*/-x--treehouse-app-heavy-app/s.jsonl" "$out" "a flagged task names its worker session log"
  lacks "^- fast-" "$out" "ordinary tasks are not flagged"
  assert_contains "$out" "more tasks with no recorded activity in the window: idle" "idle tasks are folded into one line"
  lacks "^old " "$out" "a call from before the window is left out"
  assert_contains "$out" "fast-a/report.md" "a task's scout report in the window is listed"
  assert_not_contains "$out" "token-usage-study" "the token usage study is never read"
  pass "retro: the digest flags time, cost, iteration, steering and hold outliers with their session logs"
}

test_since_forms_and_watermark() {
  local out mark want
  out=$(digest --since 1h) || fail "digest --since 1h failed"
  lacks "^fast-b " "$out" "a narrower window drops older work of a task that began inside it"
  assert_contains "$out" "- heavy:" "a task that began earlier is still counted from its start"
  digest --since nonsense >/dev/null 2>&1 && fail "a bad time was accepted"
  mark=$(($(date +%s) - 7200))
  printf 'daily 2026-12-13 %s\nweekly 2026-W50 %s\n' "$mark" "$(date +%s)" > "$MAIN/state/retro.done"
  want=$(python3 -c 'import sys,datetime; print(datetime.datetime.fromtimestamp(int(sys.argv[1])).strftime("%Y-%m-%d %H:%M"))' "$mark")
  assert_contains "$(digest)" "window: $want to" "the default window starts at the last completed daily"
  rm -f "$MAIN/state/retro.done"
  bash "$RETRO" complete daily 2026-12-14 >/dev/null || fail "complete failed"
  bash "$RETRO" complete weekly >/dev/null || fail "complete weekly failed"
  matches "^daily 2026-12-14 [0-9]+$" "$(cat "$MAIN/state/retro.done")" "complete records the daily"
  matches "^weekly [0-9]{4}-W[0-9]{2} [0-9]+$" "$(cat "$MAIN/state/retro.done")" "complete records the weekly with this ISO week"
  bash "$RETRO" complete monthly >/dev/null 2>&1 && fail "an unknown kind was accepted"
  assert_contains "$(digest --weekly)" "# Retro digest" "the weekly digest runs"
  pass "retro: time forms, the watermark and completed-retro records"
}

# A quota-axi stub whose five_hour and seven_day percentUsed come from the call's environment ("none" drops the window).
fake_quota() {
  mkdir -p "$TMP_ROOT/fakebin"
  cat > "$TMP_ROOT/fakebin/quota-axi" <<'STUB'
#!/usr/bin/env bash
[ "${FAKE_QUOTA_FAIL:-}" != 1 ] || exit 1
w=
[ "${FAKE_5H:-10}" = none ] || w="{\"id\":\"five_hour\",\"percentUsed\":${FAKE_5H:-10}}"
[ "${FAKE_7D:-10}" = none ] || w="$w${w:+,}{\"id\":\"seven_day\",\"percentUsed\":${FAKE_7D:-10}}"
printf '{"generatedAt":"t","schemaVersion":5,"providers":[{"provider":"claude","label":"Claude","source":"oauth","plan":"team","account":{"accountId":"x","email":"a@b.c","organization":"o","identityStatus":"verified"},"windows":[%s],"attempts":[],"state":{"status":"fresh","stale":false,"refreshedAt":"t","sourcesTried":[]},"quotaSemantics":{"status":"known","description":"d","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":50,"boundedBy":["five_hour"],"limitingWindowIds":["five_hour"],"runway":{"status":"through_reset"}}]}}]}\n' "$w"
STUB
  chmod +x "$TMP_ROOT/fakebin/quota-axi"
}

tick() { PATH="$TMP_ROOT/fakebin:$PATH" bash "$RETRO" tick "$@"; }
notes() { find "$MAIN/state/inbox" -maxdepth 1 -type f -name '*.note' 2>/dev/null | wc -l | tr -d ' '; }
reset_tick() {
  rm -f "$MAIN/state/retro.posted" "$MAIN/state/retro.done" "$MAIN"/state/*.meta
  mv -f "$SESSION" "$SESSION.off" 2>/dev/null || true
  unset FAKE_5H FAKE_7D FAKE_QUOTA_FAIL
}

test_tick_gate() {
  local out
  fake_quota
  reset_tick
  out=$(tick --explain)
  assert_equals "decision: skip - off: no config/schedules/retro" "$out" "no config means the feature is off"
  assert_equals "" "$(tick)" "a skipping tick is silent"

  mkdir -p "$MAIN/config/schedules"
  printf '# retro\nquiet_minutes=15\nmax_used_percent=80\nweekly_day=Mon\n' > "$MAIN/config/schedules/retro"
  out=$(tick --explain --dry-run)
  assert_contains "$out" "decision: post (dry run, nothing posted) - quiet, five_hour 10%, seven_day 10%" "a quiet, low-usage home passes"
  assert_equals 0 "$(notes)" "a dry run posts nothing"
  assert_absent "$MAIN/state/retro.posted" "a dry run records nothing"

  out=$(FAKE_5H=80 FAKE_7D=80 tick --explain --dry-run)
  assert_contains "$out" "decision: post" "exactly the threshold still runs"
  out=$(FAKE_5H=81 tick --explain)
  assert_contains "$out" "skip - usage over 80%: five_hour 81%, seven_day 10%" "the 5-hour window over the threshold stops the retro"
  out=$(FAKE_7D=95.5 tick --explain)
  assert_contains "$out" "skip - usage over 80%: five_hour 10%, seven_day 95.5%" "the 7-day window over the threshold stops the retro"
  out=$(FAKE_QUOTA_FAIL=1 tick --explain)
  assert_contains "$out" "skip - quota unreadable" "an unreadable quota means do not run"
  out=$(FAKE_7D=none tick --explain)
  assert_contains "$out" "skip - quota unreadable: no five_hour and seven_day window" "a missing window means do not run"
  assert_equals 0 "$(notes)" "no skip posted a note"

  mkdir -p "$(dirname "$SESSION")"
  : > "$SESSION"
  assert_contains "$(tick --explain)" "skip - busy: main session active 0 min ago" "recent main-session chat is busy"
  touch -t 202001010000 "$SESSION"
  assert_contains "$(tick --explain --dry-run)" "decision: post" "old chat activity is quiet"

  printf '{"type":"user","entrypoint":"sdk-cli","timestamp":"2026-01-01T00:00:00Z"}\n' > "$(dirname "$SESSION")/headless.jsonl"
  assert_contains "$(tick --explain --dry-run)" "decision: post" "a newer headless session log does not make main busy"
  rm -f "$(dirname "$SESSION")/headless.jsonl"

  printf 'window=fm:fm-m\nkind=secondmate\n' > "$MAIN/state/w.meta"
  assert_contains "$(tick --explain --dry-run)" "decision: post" "a persistent secondmate does not count"
  pass "retro: the tick gate skips on off, chat activity, usage over either window and unreadable quota"
}

# Workers, live or idle, never gate the tick; quiet_minutes defaults to 15 and 0 disables it.
test_tick_ignores_workers_and_quiet_default() {
  local out
  reset_tick
  touch -t 202001010000 "$SESSION.off"
  mv -f "$SESSION.off" "$SESSION"
  printf 'window=fm:fm-w\nkind=ship\n' > "$MAIN/state/w.meta"
  printf 'working [at=1]: on it\n' > "$MAIN/state/w.status"
  cat > "$TMP_ROOT/fakebin/crew-state" <<'STUB'
#!/usr/bin/env bash
printf 'state: %s · source: pane · stub detail\n' "$FAKE_LANE"
STUB
  chmod +x "$TMP_ROOT/fakebin/crew-state"
  export FM_CREW_STATE_CMD=$TMP_ROOT/fakebin/crew-state
  for state in working idle unknown parked exited; do
    out=$(FAKE_LANE=$state tick --explain --dry-run)
    assert_contains "$out" "decision: post" "a lane reading $state does not block the retro"
  done
  unset FM_CREW_STATE_CMD
  rm -f "$MAIN/state/w.status" "$MAIN/state/w.meta"

  printf '# retro\nenabled=yes\n' > "$MAIN/config/schedules/retro"
  touch "$SESSION"
  assert_contains "$(tick --explain)" "skip - busy: main session active 0 min ago (quiet needs 15)" "quiet_minutes defaults to 15"
  touch -t "$(date -v-20M +%Y%m%d%H%M 2>/dev/null || date -d '20 minutes ago' +%Y%m%d%H%M)" "$SESSION"
  assert_contains "$(tick --explain --dry-run)" "decision: post" "20 minutes of quiet passes the 15 minute default"
  touch "$SESSION"
  printf '# retro\nquiet_minutes=0\n' > "$MAIN/config/schedules/retro"
  assert_contains "$(tick --explain --dry-run)" "decision: post" "quiet_minutes=0 disables the chat gate"
  pass "retro: workers never block the tick, quiet_minutes defaults to 15 and 0 disables it"
}

test_tick_posts_once() {
  local out today week
  today=$(date +%Y-%m-%d) week=$(date +%G-W%V)
  reset_tick
  out=$(tick --explain) || fail "tick failed"
  assert_contains "$out" "decision: post - quiet" "the first tick posts"
  assert_equals 1 "$(notes)" "one note was posted"
  assert_contains "$(find "$MAIN/state/inbox" -maxdepth 1 -type f -name '*.note' -exec cat {} +)" "load the retro skill" "the note names the retro skill"
  assert_contains "$(cat "$MAIN/state/retro.posted")" "daily $today " "the post is recorded"
  out=$(tick --explain)
  assert_contains "$out" "skip - a daily retro is already posted or done for $today" "a second tick the same day does not post"
  assert_equals 1 "$(notes)" "no second note"

  reset_tick
  printf 'daily %s 1\n' "$today" > "$MAIN/state/retro.done"
  assert_contains "$(tick --explain)" "skip - a daily retro is already posted or done" "a retro done today also stops it"

  reset_tick
  printf 'weekly_day=%s\n' "$(LC_ALL=C date +%a)" >> "$MAIN/config/schedules/retro"
  out=$(tick --explain)
  assert_contains "$out" "Also dispatch the weekly recap for $week" "the configured weekday adds the weekly recap"
  assert_contains "$(cat "$MAIN/state/retro.posted")" "weekly $week " "the weekly post is recorded"

  reset_tick
  printf 'weekly_day=%s\n' "$(LC_ALL=C date -v+1d +%a 2>/dev/null || LC_ALL=C date -d tomorrow +%a)" >> "$MAIN/config/schedules/retro"
  assert_not_contains "$(tick --explain --dry-run)" "weekly recap" "another weekday posts the daily only"
  pass "retro: a passing tick posts one note, records it and never double-posts"
}

test_digest_defers_unsettled() {
  local out now
  now=$(date +%s)
  printf 'working [at=%s]: busy\n' "$((now - 600))" > "$MAIN/state/wip.status"
  out=$(digest --since 1d)
  lacks "^wip " "$out" "a task still being worked on is left out of the window"
  assert_contains "$out" "not settled in the window, left for the first retro after they settle: wip" "the deferred task is named"
  printf 'ready [at=%s]: PR\n' "$((now - 5))" >> "$MAIN/state/wip.status"
  out=$(digest --since "$((now - 300))")
  matches "^wip " "$out" "a task that settled after the watermark is in the next window though it started before it"
  printf 'working [at=%s]: again\n' "$((now - 1))" >> "$MAIN/state/wip.status"
  lacks "^wip " "$(digest --since "$((now - 300))")" "a task that resumed is in flight again"
  rm -f "$MAIN/state/wip.status"
  pass "retro: the digest reviews only settled work and picks a task up after it settles"
}

test_digest_counts_settled_task_from_its_start() {
  local out now dir
  now=$(date +%s)
  dir=$HOME/.claude/projects/-x--treehouse-app-longrun-app
  mkdir -p "$dir"
  python3 -I - "$dir/s.jsonl" "$MAIN" "$now" <<'PY'
import json, sys
from datetime import datetime, timezone
path, main, now = sys.argv[1], sys.argv[2], int(sys.argv[3])
def call(ident, age):
    ts = datetime.fromtimestamp(now - age, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    return {"type": "assistant", "timestamp": ts, "requestId": "r" + ident, "cwd": "/x/app",
            "message": {"id": "m" + ident, "model": "claude-sonnet-5-5", "usage": {"input_tokens": 1000000}}}
with open(path, "w") as f:
    for record in [{"type": "user", "content": "read %s/state/longrun.inbox" % main}, call("l1", 2 * 86400), call("l2", 100)]:
        f.write(json.dumps(record, separators=(",", ":")) + "\n")
PY
  printf 'working [at=%s]: start\ndone [at=%s]: PR\n' "$((now - 2 * 86400))" "$((now - 60))" > "$MAIN/state/longrun.status"
  out=$(digest --since 1d)
  matches "^longrun .* cost=\\\$4\\.00 " "$out" "spend made before the window counts once the task settles in it"
  rm -rf "$MAIN/state/longrun.status" "$dir"
  pass "retro: a task that settled in the window is counted from its start"
}

test_digest_compares_supervision_with_all_task_cost() {
  local out
  printf 'working [at=%s]: busy\n' "$(($(date +%s) - 600))" > "$MAIN/state/wip.status"
  python3 -I - "$HOME" "$MAIN" <<'PY'
import json, os, re, sys, time
from datetime import datetime, timezone
home, main = sys.argv[1:]
ts = datetime.fromtimestamp(time.time() - 600, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
for name, folder, first, tokens in (
        ("mate", re.sub("[^A-Za-z0-9]", "-", os.path.realpath(main)), "hello", 10000000),
        ("wip", "-x--treehouse-app-wip-app", "read %s/state/wip.inbox" % main, 20000000)):
    os.makedirs("%s/.claude/projects/%s" % (home, folder), exist_ok=True)
    with open("%s/.claude/projects/%s/%s.jsonl" % (home, folder, name), "w") as f:
        for record in ({"type": "user", "content": first},
                       {"type": "assistant", "timestamp": ts, "requestId": "r" + name, "cwd": "/x/app",
                        "message": {"id": "m" + name, "model": "claude-opus-5-5", "usage": {"input_tokens": tokens}}}):
            f.write(json.dumps(record, separators=(",", ":")) + "\n")
PY
  out=$(digest --since 1d) || fail "digest failed"
  rm -rf "$MAIN/state/wip.status" "$HOME"/.claude/projects/*/mate.jsonl "$HOME"/.claude/projects/*/wip.jsonl
  matches "cost of all tasks, settled or not: \\\$121\.20  first mate cost: \\\$40\.00" "$out" "the summary counts unsettled task cost"
  lacks "^- \(supervision\)" "$out" "first mate cost under the share of all cost is not flagged"
  pass "retro: the first mate share is measured against all task cost in the window"
}

test_disabled_and_moved() {
  local out
  printf 'enabled=no\n' >> "$MAIN/config/schedules/retro"
  out=$(bash "$RETRO" tick --explain) || fail "tick failed on a disabled retro"
  assert_equals "decision: skip - off: enabled=no in config/schedules/retro" "$out" "enabled=no switches the retro off"
  rm -f "$MAIN/config/schedules/retro"
  printf 'quiet_minutes=60\n' > "$MAIN/config/retro"
  assert_contains "$(bash "$RETRO" tick --explain)" "skip - off: no config/schedules/retro" "the legacy config/retro no longer turns it on"
  bash "$RETRO" install-launchd >/dev/null 2>&1 && fail "the retro still installs its own launchd job"
  pass "retro: enabled=no stops the tick, and the settings now live in config/schedules/retro"
}

write_fixture
test_digest_flags_outliers
test_since_forms_and_watermark
test_tick_gate
test_tick_ignores_workers_and_quiet_default
test_digest_defers_unsettled
test_digest_counts_settled_task_from_its_start
test_digest_compares_supervision_with_all_task_cost
test_tick_posts_once
test_disabled_and_moved
