#!/usr/bin/env bash
# Behavior tests for the local web dashboard (bin/fm-dashboard.sh and .py):
# launcher lifecycle, request guards, worker and captain-hold collection across
# homes, usage attribution and pricing from fixture session logs, and the
# machine readout, the artifact index, and the schedules and wakes-later endpoint.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

for tool in jq curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done

DASH="$ROOT/bin/fm-dashboard.sh"
TMP_ROOT=$(fm_test_tmproot fm-dashboard)
MAIN=$TMP_ROOT/firstmate
TURBO=$TMP_ROOT/firstmate-turbo
MATE=$TMP_ROOT/mate-home
export HOME=$TMP_ROOT/user
unset CLAUDE_CONFIG_DIR PI_CODING_AGENT_DIR NM_HOME
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/tmux"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/no-mistakes"
chmod +x "$FAKEBIN/tmux" "$FAKEBIN/no-mistakes"
export PATH="$FAKEBIN:$PATH"
FM_DASHBOARD_PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
export FM_DASHBOARD_PORT
URL=http://127.0.0.1:$FM_DASHBOARD_PORT

stop_server() {
  FM_HOME="$MAIN" "$DASH" stop >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap stop_server EXIT

make_home() {  # <dir>
  mkdir -p "$1/state" "$1/data" "$1/config" "$1/projects/app"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
}

write_fixture() {
  local now
  now=$(date +%s)
  make_home "$MAIN"
  make_home "$TURBO"
  make_home "$MATE"
  mkdir -p "$MATE/bin" "$HOME"
  printf '# Firstmate fixture\n' > "$MATE/AGENTS.md"
  printf 'mate\n' > "$MATE/.fm-secondmate-home"
  printf -- '- mate - fixture domain (home: %s; scope: fixture work; projects: app; added 2026-07-11)\n' \
    "$MATE" > "$MAIN/data/secondmates.md"
  printf '%s\n%s\n' "$TURBO" "$TMP_ROOT/not-a-home" > "$MAIN/config/dashboard-homes"

  fm_write_meta "$MAIN/state/ship-task.meta" "window=fm:fm-ship-task" "project=$MAIN/projects/app" \
    "branch=fm/ship-task" "kind=ship" "harness=claude" "model=claude-sonnet-5-5" "spawn_gen=s$((now - 600)).1.1"
  printf 'working [at=%s]: opened https://github.com/a/b/pull/9 with <img src=x>\n' "$now" \
    > "$MAIN/state/ship-task.status"
  mkdir -p "$MAIN/data/ship-task"
  printf 'done explore\nrunning test 2/5 unit suite\n' > "$MAIN/data/ship-task/progress"
  fm_write_meta "$MAIN/state/bare.meta" "window=fm:fm-bare" "mystery=1"
  fm_write_meta "$TURBO/state/side-task.meta" "window=fm:fm-side-task" "project=$TURBO/projects/app" "kind=ship"
  fm_write_meta "$MATE/state/mate-task.meta" "window=fm:fm-mate-task" "project=$MATE/projects/app" "kind=ship"
  cat > "$MAIN/data/backlog.md" <<'MD'
## In flight

## Queued
- [ ] call-me - Merge call on the thing (repo: app) (kind: captain) (since 2026-01-01) (hold: decide it) (hold-kind: captain)
- [ ] wake-me - Revisit the retro cadence (repo: app) (kind: captain) (since 2026-01-01) (hold: later) (hold-kind: captain) (hold-until: 2099-01-01)

## Done
MD
  printf '# Projects\n\n- app [direct-PR] - the app\n' > "$MAIN/data/projects.md"
  mkdir -p "$MAIN/config/schedules" "$MAIN/state/schedules" "$MATE/config/schedules"
  printf 'summary=Daily retro\ncadence=daily\nrun=true\n' > "$MAIN/config/schedules/retro"
  printf 'summary=Scoped <b>x</b>\nscope=project:app\ncadence=weekly:Mon\nenabled=no\nrun=true\n' > "$MAIN/config/schedules/app-sweep"
  printf 'cadence=yearly\nrun=true\n' > "$MAIN/config/schedules/broken"
  printf '%s skip busy: 2 workers working\n' "$now" > "$MAIN/state/schedules/retro.last"
  printf 'cadence=hourly\nrun=true\n' > "$MATE/config/schedules/mate-job"
  touch "$MAIN/state/.lock"

  python3 -I - "$HOME" "$MAIN" "$TURBO" <<'PY'
import json, os, re, sqlite3, sys, time
from datetime import datetime, timezone
home, main, turbo = sys.argv[1:]
now = time.time()
os.utime(main + "/state/.lock", (now - 3600, now - 3600))

os.makedirs(home + "/.no-mistakes")
db = sqlite3.connect(home + "/.no-mistakes/state.sqlite")
db.executescript("""create table repos (id text, working_path text);
create table runs (id text, repo_id text, branch text, status text, created_at int);
create table step_results (run_id text, step_name text, step_order int, status text);""")
db.execute("insert into repos values ('m', ?)", (main + "/projects/app",))
db.execute("insert into repos values ('t', ?)", (turbo + "/projects/app",))
db.execute("insert into runs values ('RUNSHIP', 'm', 'fm/ship-task', 'running', ?)", (int(now - 60),))
db.execute("insert into runs values ('RUNSIDE', 't', 'fm/side-task', 'completed', ?)", (int(now - 60),))
db.execute("insert into step_results values ('RUNSHIP', 'review', 2, 'running')")
db.execute("insert into step_results values ('RUNSHIP', 'intent', 1, 'completed')")
db.commit()

def when(age):
    return datetime.fromtimestamp(now - age, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")

def call(ident, model, age=60, cwd="/x/app", **usage):
    return {"type": "assistant", "timestamp": when(age), "requestId": "r" + ident, "cwd": cwd,
            "message": {"id": "m" + ident, "model": model, "usage": usage}}

def write(path, *records):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for record in records:
            f.write(json.dumps(record, separators=(",", ":")) + "\n")

claude = home + "/.claude/projects/"
first = call("1", "claude-sonnet-5-5", input_tokens=1000, output_tokens=1000)
write(claude + re.sub(r"[^A-Za-z0-9]", "-", main) + "/a.jsonl",
      first, first,
      call("2", "claude-future-9", output_tokens=100),
      call("3", "<synthetic>", output_tokens=100),
      call("4", "claude-sonnet-5-5", age=7200, output_tokens=1000),
      call("5", "claude-sonnet-5-5", age=10 * 86400, output_tokens=1000))
worker = claude + "-x--treehouse-app-1-app/"
write(worker + "s1.jsonl",
      {"type": "user", "content": "read " + main + "/state/ship-task.inbox"},
      call("6", "claude-opus-5-5", input_tokens=1000000))
write(worker + "s1/subagents/agent-1.jsonl", call("7", "claude-haiku-5-5", input_tokens=200000))
write(claude + "-x--no-mistakes-worktrees-abc-RUNSIDE/p.jsonl",
      call("8", "claude-sonnet-5-5", output_tokens=1000))
write(claude + "-x-somewhere-else/o.jsonl", call("9", "claude-opus-5-5", input_tokens=1000000))
write(home + "/.pi/agent/sessions/--x--/s.jsonl",
      {"type": "session", "cwd": main},
      {"type": "message", "id": "p1", "timestamp": when(60),
       "message": {"role": "assistant", "model": "gpt-x", "usage": {"input": 5, "cost": {"total": 0.5}}}})
PY
}

state_json() { curl -fsS --noproxy '*' "$URL/api/state"; }

# The slow reads run in the background, so wait for both of them.
wait_for_state() {
  local i json=''
  for i in $(seq 150); do
    json=$(state_json) || json=''
    if printf '%s' "$json" | jq -e '.usage != null and .snapshot_at != null' >/dev/null 2>&1; then
      printf '%s\n' "$json"
      return 0
    fi
    sleep 0.5
  done
  return 1
}

check() {  # <json> <jq-filter> <message>
  printf '%s' "$1" | jq -e "$2" >/dev/null || fail "$3: $(printf '%s' "$1" | jq -c 'del(.usage."7d", .usage.today, .usage."5h")')"
}

test_lifecycle_and_request_guards() {
  local out code first
  out=$(FM_HOME="$MAIN" "$DASH" status) && fail "status succeeds with no server"
  out=$(FM_HOME="$MAIN" FM_DASHBOARD_ALLOW_HOSTS="mac.example.ts.net:8770, mac.example.ts.net" "$DASH" --no-open) || fail "start failed: $out"
  assert_equals "$URL/" "$out" "start prints the URL"
  first=$(FM_HOME="$MAIN" "$DASH" status) || fail "status after start"
  FM_HOME="$MAIN" "$DASH" start --no-open >/dev/null || fail "second start failed"
  assert_equals "$first" "$(FM_HOME="$MAIN" "$DASH" status)" "a second start keeps the running server"
  out=$(FM_HOME="$TURBO" "$DASH" stop 2>&1) && fail "stop accepted another home's server"
  assert_contains "$out" "another home" "the refusal names the reason"

  code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -H 'Host: rebound.example' "$URL/api/state")
  assert_equals 403 "$code" "a foreign Host header is refused"
  for first in mac.example.ts.net:8770 mac.example.ts.net; do
    code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -H "Host: $first" "$URL/api/state")
    assert_equals 200 "$code" "listed Host $first is served"
  done
  code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -H 'Host: mac.example.ts.net:9999' "$URL/api/state")
  assert_equals 403 "$code" "a listed name on another port is refused"
  code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' "$URL/../state/ship-task.meta")
  assert_equals 404 "$code" "only the page and the API are served"
  curl -fsS --noproxy '*' "$URL/" >/dev/null || fail "the page is not served"
  pass "dashboard: starts once, reports status, refuses foreign hosts and homes"
}

test_workers_and_holds() {
  local json
  json=$(wait_for_state) || fail "the server never finished reading: $(state_json)"
  check "$json" '.homes == ["main", "turbo", "mate-home"]' "this home, the configured home and the second mate"
  check "$json" '[.errors[] | select(test("not-a-home"))] | length == 1' "a configured path that is no home is reported"
  check "$json" '[.workers[].task] | sort == ["bare", "mate-task", "ship-task", "side-task"]' "one card per task record"
  check "$json" '.workers[] | select(.task == "ship-task")
    | .note == "opened PR #9 with <img src=x>" and .project == "app" and .model == "claude-sonnet-5-5"
      and .spawned_at != null and .note_at != null
      and .steps[1] == {"s": "running", "n": "test", "d": 2, "t": 5, "about": "unit suite"}
      and [.pipe[].n] == ["intent", "review"] and .run_status == "running"' "a worker's note, steps and review"
  check "$json" '.workers[] | select(.task == "bare") | .project == "unknown" and .model == null and .steps == [] and .state != null' \
    "a record with missing fields still shows"
  check "$json" '.holds | length == 2 and ([.[] | select(.id == "call-me")] | .[0].project == "app"
    and .[0].reason == "decide it" and (.[0].bucket == "aged" or .[0].bucket == "live"))' "the captain hold"
  check "$json" '[.holds[] | select(.id == "wake-me")] | .[0].bucket == "dated" and .[0].until == "2099-01-01"' "the deferred hold is dated"
  pass "dashboard: workers and captain holds from every home"
}

test_schedules() {
  local json status
  json=$(curl -fsS --noproxy '*' "$URL/api/schedules") || fail "no schedules endpoint"
  status=not\ installed
  [ "$(uname)" = Darwin ] || status=unsupported
  check "$json" '[.schedules[] | select(.home == "main") | .name] == ["app-sweep", "broken", "retro"]' "one record per file, malformed ones included"
  check "$json" '.schedules[] | select(.name == "retro") | .project == "firstmate" and .enabled and .cadence == "daily" and .summary == "Daily retro"
    and .last.decision == "skip" and .last.reason == "busy: 2 workers working" and (.next | type == "number") and .run == null' "an enabled firstmate job with its last run"
  check "$json" '.schedules[] | select(.name == "app-sweep") | .project == "app" and (.enabled | not) and .next == null' "a disabled project job has no next run"
  check "$json" '.schedules[] | select(.name == "broken") | (.error | test("cadence")) and .project == "firstmate"' "a malformed file is an error row"
  check "$json" '[.schedules[] | select(.home == "mate-home")] | length == 1' "a second mate's home has its own schedules"
  check "$json" "[.timers[] | .status] == [\"$status\", \"$status\"]" "each home with schedules reports its timer"
  check "$json" '.wakes | length == 1 and .[0].id == "wake-me" and .[0].title == "Revisit the retro cadence" and .[0].until == "2099-01-01"' "captain holds deferred to a date wake later"
  [ ! -e "$MAIN/state/schedules/app-sweep.last" ] || fail "reading schedules wrote a record"
  pass "dashboard: schedules, timer status and deferred holds are served, read-only"
}

test_usage() {
  local json
  json=$(wait_for_state) || fail "no state"
  # shellcheck disable=SC2016 # $usd is a jq variable
  check "$json" '(.usage.session.rows | map(.usd) | add) as $usd | ($usd - 4.622 | fabs) < 1e-9' \
    "session cost counts each call once, from every log source"
  check "$json" '.usage.session.unpriced == {"claude-future-9": 1}' "an unknown model is unpriced"
  check "$json" '[.usage.session.rows[] | select(.task == "ship-task") | .usd] | add == 4.1' \
    "the worker and its subagent, with the long-prompt tier"
  check "$json" '.usage.session.rows[] | select(.role == "review pipeline")
    | .home == "turbo" and .task == "side-task" and .project == "app"' "pipeline calls join their run"
  check "$json" '[.usage.session.rows[] | select(.role == "first mate" and .model == "claude-sonnet-5-5") | .out] == [1000]' \
    "calls before the session start are left out"
  check "$json" '[.usage."5h".rows[] | select(.role == "first mate" and .model == "claude-sonnet-5-5") | .out] == [2000]' \
    "the five hour window includes them"
  check "$json" '[.usage."7d".rows[].out] | add == 3100' "calls older than the window are left out"
  pass "dashboard: usage is attributed and priced per call"
}

# The same clone name in two homes can be two repos: each item goes under its own.
test_projects_are_named_by_repo() {
  local json
  git init -q "$MAIN/projects/app"
  git -C "$MAIN/projects/app" remote add origin https://github.com/a/app.git
  git init -q "$TURBO/projects/app"
  git -C "$TURBO/projects/app" remote add origin git@github.com:a/app-turbo.git
  git init -q "$MATE/projects/app"
  git -C "$MATE/projects/app" remote add origin "$TMP_ROOT/local/elsewhere.git"
  printf '## Queued\n- [ ] turbo-call - Turbo merge (repo: app) (kind: captain) (since 2026-01-01) (hold: decide it) (hold-kind: captain)\n' \
    > "$TURBO/data/backlog.md"
  FM_HOME="$MAIN" "$DASH" stop >/dev/null || fail "stop failed"
  FM_HOME="$MAIN" "$DASH" start --no-open >/dev/null || fail "restart failed"
  json=$(wait_for_state) || fail "no state after restart"
  check "$json" '[.workers[] | select(.task != "bare") | {(.task): .project}] | add
    == {"ship-task": "app", "side-task": "app-turbo", "mate-task": "app"}' \
    "workers go under their forge repo, or the clone name without one"
  check "$json" '[.holds[] | {(.id): .project}] | add == {"call-me": "app", "wake-me": "app", "turbo-call": "app-turbo"}' \
    "holds go under their forge repo"
  check "$json" '[.usage.session.rows[] | select(.task == "side-task") | .project] == ["app-turbo"]' \
    "usage goes under the same repo, so its chip is not empty"
  pass "dashboard: one repo is one project name across homes"
}

test_transient_unknown_keeps_last_state() {
  python3 - "$ROOT/bin/fm-dashboard.py" <<'PY' || fail "transient unknown handling"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("dash", sys.argv[1])
dash = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(dash)
snapshots = dash.Snapshots(None)
def read(state):
    task = {"id": "t", "spawn_gen": "g", "current_state": {"state": state, "detail": state}}
    snapshots.steady("home", task)
    return task["current_state"]["state"]
assert [read(s) for s in ("working", "unknown", "unknown", "done")] == ["working", "working", "unknown", "done"]
PY
  pass "dashboard: one unknown read keeps the last known state"
}

# The host's own readout must be sane on whichever OS runs this; the strained
# verdicts come from fixed /proc files, so they hold on every host.
test_machine_readout() {
  local json='' i
  for i in $(seq 40); do
    json=$(state_json) || json=''
    printf '%s' "$json" | jq -e '.machine != null' >/dev/null 2>&1 && break
    sleep 0.5
  done
  check "$json" '.machine | .cpu >= 0 and .cpu <= 100 and .cores >= 1 and (.load | length) == 3
    and .mem_total > 0 and .mem_used > 0 and .mem_used <= .mem_total and .swap_used >= 0
    and (.strained | type) == "array"' "this host's CPU, load, memory and swap"
  assert_contains "$(curl -fsS --noproxy '*' "$URL/")" 'id="machine"' "the page has the machine panel"
  mkdir -p "$TMP_ROOT/proc"
  FM_DASHBOARD_PROC="$TMP_ROOT/proc" python3 - "$ROOT/bin/fm-dashboard.py" "$TMP_ROOT/proc" <<'PY' || fail "machine verdicts"
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("dash", sys.argv[1])
dash = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dash)
proc = sys.argv[2]
def write(name, text):
    with open(os.path.join(proc, name), "w") as f:
        f.write(text)
gib = 1 << 20  # meminfo counts kB
cores = os.cpu_count()
machine = dash.Machine()
write("stat", "cpu  100 0 0 900 0 0 0 0 0 0\ncpu0 1 1 1 1\n")
write("meminfo", "MemTotal: %d kB\nMemAvailable: %d kB\nSwapTotal: %d kB\nSwapFree: %d kB\n" % (16 * gib, 8 * gib, 2 * gib, 2 * gib))
write("loadavg", "%.2f 1.00 1.00 1/100 1\n" % (cores / 2))
calm = machine.collect()
assert calm["cpu"] == 10.0 and calm["mem_used"] == 8 << 30 and calm["swap_used"] == 0, calm
assert calm["strained"] == [], calm
write("stat", "cpu  1000 0 0 1000 0 0 0 0 0 0\n")  # 900 of the next 1000 ticks busy
write("meminfo", "MemTotal: %d kB\nMemAvailable: %d kB\nSwapTotal: %d kB\nSwapFree: %d kB\n" % (16 * gib, gib, 8 * gib, 2 * gib))
write("loadavg", "%.2f 1.00 1.00 1/100 1\n" % (cores + 1))
hot = machine.collect()
assert hot["cpu"] == 90.0, hot
assert hot["strained"] == ["CPU 90% busy", "load %.1f on %d cores" % (cores + 1, cores), "memory 93% used", "6.0 GB in swap"], hot
PY
  pass "dashboard: the machine readout is sane here and names each strain"
}

test_artifacts() {
  local json code raw
  mkdir -p "$MAIN/data/artifacts/retro/daily" "$MAIN/data/old-scout" "$TURBO/data/artifacts"
  printf -- '---\ntitle: Daily retro\ndate: 2026-02-03\nproject: general\ntags: [#Retro, daily]\nsummary: One line.\n---\n# Heading\n\nBody text.\n' \
    > "$MAIN/data/artifacts/retro/daily/2026-02-03.md"
  printf '<!-- artifact\ntitle: Board\ndate: not-a-date\ntags: design board\n-->\n<p>board</p>\n' > "$MAIN/data/artifacts/board.html"
  printf '# Found it\n\nNo header here.\n' > "$MAIN/data/old-scout/report.md"
  touch -t 202601021200 "$MAIN/data/old-scout/report.md"
  printf '<title>Plain board</title>' > "$MAIN/data/old-scout/plain.html"
  printf -- '- [x] old-scout - Old (repo: app) (kind: scout) (reported 2026-01-02)\n' > "$MAIN/data/done-archive.md"
  printf 'no title\n' > "$TURBO/data/artifacts/note.md"
  ln -s "$MAIN/state/ship-task.meta" "$MAIN/data/artifacts/leak.md"

  json=$(curl -fsS --noproxy '*' "$URL/api/artifacts") || fail "no artifact list"
  check "$json" 'map(select(.id == "main/artifacts/retro/daily/2026-02-03.md")) | .[0]
    | .title == "Daily retro" and .date == "2026-02-03" and .project == "general" and .tags == ["retro","daily"]
      and .summary == "One line." and .kind == "md" and (has("path") | not)' "a Markdown header sets the fields"
  check "$json" 'map(select(.id == "main/artifacts/board.html")) | .[0]
    | .title == "Board" and .tags == ["design","board"] and .kind == "html" and (.date | test("^\\d{4}-\\d{2}-\\d{2}$"))' \
    "an HTML header sets the fields and a bad date falls back to the file time"
  check "$json" 'map(select(.id == "main/old-scout/report.md")) | .[0]
    | .title == "Found it" and .date == "2026-01-02" and .project == "app" and .tags == ["scout"]' \
    "a headerless task report is inferred from its H1, mtime and backlog repo"
  check "$json" 'map(select(.id == "main/old-scout/plain.html")) | .[0] | .title == "Plain board" and .tags == ["board"]' \
    "a headerless task board takes its title from the page"
  check "$json" 'map(select(.id == "turbo/artifacts/note.md")) | .[0] | .title == "note" and .project == "general" and .tags == []' \
    "a headerless artifact in another home is general and takes its file name"
  check "$json" 'map(.id) | index("main/artifacts/leak.md") == null' "a symlink out of data is not indexed"
  check "$json" '[.[].date] == ([.[].date] | sort | reverse)' "newest first"

  raw=$(curl -fsS --noproxy '*' "$URL/api/artifact?id=main/artifacts/retro/daily/2026-02-03.md" | jq -r .body)
  assert_equals "$(printf '# Heading\n\nBody text.\n')" "$raw" "the opened body has no header block"
  raw=$(curl -fsS --noproxy '*' -D - "$URL/artifact/raw?id=main/artifacts/board.html")
  assert_contains "$raw" "<p>board</p>" "the HTML artifact is served without its header"
  assert_contains "$raw" "sandbox allow-scripts" "the HTML artifact is sandboxed"
  assert_contains "$raw" "script-src 'unsafe-inline' https://cdn.jsdelivr.net; style-src 'unsafe-inline' https://cdn.jsdelivr.net;" \
    "the artifact frame may load jsDelivr scripts and styles"
  case "$raw" in *artifact*title*) fail "the header comment leaked into the page" ;; esac
  for id in "main/artifacts/leak.md" "main/../state/ship-task.meta" "../state/ship-task.meta" "main/artifacts" "" "$MAIN/state/ship-task.meta"; do
    for path in api/artifact artifact/raw; do
      code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --get --data-urlencode "id=$id" "$URL/$path")
      assert_equals 404 "$code" "$path refuses the id '$id'"
    done
  done
  pass "dashboard: artifacts are indexed with headers or inferred, and only indexed files are served"
}

test_page_version_matches_served_page() {
  local page version
  page=$(curl -fsS --noproxy '*' "$URL/") || fail "no page"
  version=$(state_json | jq -r .version)
  case "$page" in *"PAGE_VERSION = '$version'"*) ;; *) fail "the served page does not carry the state version $version" ;; esac
  case "$page" in *__PAGE_VERSION__*) fail "the page version placeholder was not filled in" ;; esac
  pass "dashboard: the served page and the poll report one version"
}

test_stop() {
  FM_HOME="$MAIN" "$DASH" stop >/dev/null || fail "stop failed"
  FM_HOME="$MAIN" "$DASH" status >/dev/null && fail "still running after stop"
  pass "dashboard: stop ends the server"
}

write_fixture
test_lifecycle_and_request_guards
test_workers_and_holds
test_schedules
test_usage
test_projects_are_named_by_repo
test_transient_unknown_keeps_last_state
test_machine_readout
test_artifacts
test_page_version_matches_served_page
test_stop
