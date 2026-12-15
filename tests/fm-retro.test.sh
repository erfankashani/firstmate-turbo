#!/usr/bin/env bash
# Behavior tests for the retro's deterministic half (bin/fm-retro.sh and
# bin/fm-retro-digest.py): the digest and its flagged anomalies over fixture
# records, and the watermark that completed retros move.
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
  assert_not_contains "$out" "- heavy:" "a narrower window drops the older work"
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

write_fixture
test_digest_flags_outliers
test_since_forms_and_watermark
