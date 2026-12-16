#!/usr/bin/env bash
# End-to-end behavior tests for Firstmate Turbo capabilities on Windows + agy.
#
# Exercises all 10 Turbo configuration features plus the 1-hour prompt-cache TTL
# guard in fm-short-memory.sh and Windows scheduler integration, using isolated
# fixture homes and fake PATH shims so the suite runs deterministically in CI
# (windows-latest and POSIX) without touching the operator's live home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Ensure Windows Python/jq/Git Bash PATH helpers are available on Windows.
if [ -f "$ROOT/bin/fm-win-env.sh" ]; then
  # shellcheck source=bin/fm-win-env.sh
  . "$ROOT/bin/fm-win-env.sh"
fi

TMP_ROOT=$(fm_test_tmproot fm-win-agy-turbo)

make_fixture_home() {
  local name=$1
  local h="$TMP_ROOT/$name"
  mkdir -p "$h/config" "$h/data" "$h/state" "$h/projects"
  printf 'backend=herdr\n' > "$h/config/backend"
  printf 'agy\n' > "$h/config/crew-harness"
  printf '%s\n' "$h"
}

iso_ago() {
  local secs=$1
  local py=""
  if command -v python >/dev/null 2>&1 && python --version >/dev/null 2>&1; then
    py=python
  elif command -v python3 >/dev/null 2>&1 && python3 --version >/dev/null 2>&1; then
    py=python3
  fi
  if [ -n "$py" ]; then
    "$py" -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=$secs)).strftime('%Y-%m-%dT%H:%M:%SZ'))"
  else
    date -u -d "@$(($(date +%s) - secs))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
      || date -u -v-"${secs}S" +%Y-%m-%dT%H:%M:%SZ
  fi
}

# 1 & 2 & 3: agy-permission-mode + agy-lean
t_agy_lean_and_permission_mode() {
  local h shim out
  h=$(make_fixture_home "agy-lean")
  shim="$TMP_ROOT/shim-agy"
  mkdir -p "$shim"
  printf 'auto\n' > "$h/config/agy-permission-mode"
  printf 'window=300K\n' > "$h/config/agy-lean"
  cat > "$shim/agy" <<'EOF'
#!/usr/bin/env bash
printf 'ARGV=%s\n' "$*"
printf 'AUTO_COMPACT=%s\n' "${AGY_CLI_AUTO_COMPACT_OVERRIDE:-unset}"
EOF
  chmod +x "$shim/agy"

  out=$(env -u AGY_CLI_AUTO_COMPACT_OVERRIDE FM_HOME="$h" PATH="$shim:$PATH" \
    bash "$ROOT/bin/fm-agy-lean.sh" --version 2>&1)
  assert_contains "$out" "ARGV=--mode auto --version" \
    "fm-agy-lean.sh passes --mode from config/agy-permission-mode"
  assert_contains "$out" "AUTO_COMPACT=300K" \
    "fm-agy-lean.sh exports AGY_CLI_AUTO_COMPACT_OVERRIDE from config/agy-lean"
}

# 4: startup-memory-budget
t_startup_memory_budget() {
  local h out
  h=$(make_fixture_home "startup-budget")
  printf '7500\n' > "$h/config/startup-memory-budget"
  printf '# Captain\nKeep replies concise.\n' > "$h/data/captain.md"
  printf '# Learnings\n- Verified on Windows.\n' > "$h/data/learnings.md"

  out=$(FM_HOME="$h" bash "$ROOT/bin/fm-startup-memory-budget.sh" report 2>&1)
  assert_contains "$out" "budget_status=within-budget" \
    "fm-startup-memory-budget.sh reports within-budget on lean fixture home"
}

# 5 & 8: wait-no-turns + worker-compact-rules
t_brief_wait_no_turns_and_worker_compact_rules() {
  local h brief
  h=$(make_fixture_home "brief-rules")
  touch "$h/config/wait-no-turns"
  cat > "$h/config/worker-compact-rules" <<'EOF'
preserve=decisions,file-paths,test-status
drop=raw-logs
EOF
  cat > "$h/data/projects.md" <<'EOF'
# Projects

- **SampleProj**: `projects/SampleProj` (delivery: pr)
EOF
  mkdir -p "$h/projects/SampleProj"

  FM_HOME="$h" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-brief.sh" turbo-probe SampleProj --scout >/dev/null 2>&1
  brief="$h/data/turbo-probe/brief.md"
  assert_present "$brief" "fm-brief.sh generates brief.md"
  local content
  content=$(cat "$brief")
  assert_contains "$content" "# Waiting" \
    "wait-no-turns emits # Waiting section in worker brief"
  assert_contains "$content" "Do not poll or list the inbox while waiting" \
    "wait-no-turns emits no-poll inbox rule"
  assert_contains "$content" "compact" \
    "worker-compact-rules injects compaction guidance into agy worker brief"
}

# 6: scripted-checks
t_scripted_checks() {
  local out
  out=$(bash "$ROOT/bin/fm-precheck.sh" --help 2>&1)
  assert_contains "$out" "fm-precheck.sh" \
    "fm-precheck.sh runs cleanly under Git Bash"
}

# 7: compact-rules (agy-instructions + agy-stop threshold check)
t_compact_rules_agy() {
  local h brain inst stop_high stop_low
  h=$(make_fixture_home "compact-rules")
  brain="$TMP_ROOT/brain-compact"
  mkdir -p "$brain/high-cid/.system_generated/logs" "$brain/low-cid/.system_generated/logs"
  cat > "$h/config/compact-rules" <<'EOF'
preserve=decisions,open-tasks,blockers
drop=verbose-tool-output
EOF

  inst=$(FM_HOME="$h" bash "$ROOT/bin/fm-compact-rules.sh" agy-instructions 2>&1)
  assert_contains "$inst" "Compact Instructions" \
    "fm-compact-rules.sh agy-instructions emits Compact Instructions"

  # 240k tokens > 72.5% of 300K (217.5k) -> triggers /stow continue nudge
  printf '{"type":"PLANNER_RESPONSE","input_tokens":200000,"cache_read_tokens":40000}\n' \
    > "$brain/high-cid/.system_generated/logs/transcript.jsonl"
  stop_high=$(FM_HOME="$h" AGY_BRAIN_DIR="$brain" FM_STATE_OVERRIDE="$h/state" \
    AGY_CLI_AUTO_COMPACT_OVERRIDE=300K \
    bash "$ROOT/bin/fm-compact-rules.sh" agy-stop <<< '{"conversationId":"high-cid"}' 2>&1)
  assert_contains "$stop_high" '"decision":"continue"' \
    "agy-stop fires continue nudge when context exceeds 300K threshold"

  # 80k tokens < 217.5k -> stays silent
  printf '{"type":"PLANNER_RESPONSE","input_tokens":60000,"cache_read_tokens":20000}\n' \
    > "$brain/low-cid/.system_generated/logs/transcript.jsonl"
  stop_low=$(FM_HOME="$h" AGY_BRAIN_DIR="$brain" FM_STATE_OVERRIDE="$h/state" \
    AGY_CLI_AUTO_COMPACT_OVERRIDE=300K \
    bash "$ROOT/bin/fm-compact-rules.sh" agy-stop <<< '{"conversationId":"low-cid"}' 2>&1)
  assert_equals "" "$stop_low" \
    "agy-stop stays silent below compaction threshold"
}

# 9: warm-window agy transcript parsing
t_warm_window_agy() {
  local h brain ts out
  h=$(make_fixture_home "warm-window")
  brain="$TMP_ROOT/brain-warm"
  mkdir -p "$brain/warm-cid/.system_generated/logs"
  ts=$(iso_ago 120)
  printf 'harness=agy\nkind=ship\nworktree=/tmp/wt\n' > "$h/state/warm-task.meta"
  printf '{"type":"USER_INPUT","content":"FIRSTMATE_OP: warm-task"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":95000,"cache_read_tokens":15000}\n' "$ts" \
    > "$brain/warm-cid/.system_generated/logs/transcript.jsonl"

  out=$(ROOT="$ROOT" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" AGY_BRAIN_DIR="$brain" bash -c '
    SCRIPT_DIR="$ROOT/bin"
    STATE="$FM_STATE_OVERRIDE"
    CONFIG="$FM_HOME/config"
    DATA="$FM_HOME/data"
    . "$SCRIPT_DIR/fm-backend.sh"
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    . "$SCRIPT_DIR/fm-warm-compact-lib.sh"
    meta_get() { fm_meta_get "$STATE/$1.meta" "$2"; }
    eval "$(sed -n "/^transcript()/,/^worth_note()/p" "$ROOT/bin/fm-warm.sh" | sed "\$d")"
    context warm-task && echo "TOKENS=$CTX_TOKENS AGE=$CTX_AGE"
  ' 2>&1)
  assert_contains "$out" "TOKENS=110000" \
    "fm-warm.sh parses agy worker transcript input + cache_read tokens"
}

# 10: short-memory warm-cache window (45m..59m) vs cold-cache skip (>=59m) vs young idle (<45m)
t_short_memory_cache_ttl_window() {
  local h shim brain cwd_val ts_warm ts_cold ts_young out_warm out_cold out_young out_low
  h=$(make_fixture_home "short-memory")
  shim="$TMP_ROOT/shim-sm"
  mkdir -p "$shim"

  cat > "$h/config/short-memory" <<'EOF'
fresh=on
idle-seconds=2700
cache-ttl-seconds=3540
min-context-tokens=100000
EOF

  cwd_val=$(cd "$h" && (pwd -W 2>/dev/null || pwd))
  cat > "$shim/herdr" <<EOF
#!/usr/bin/env bash
printf '{"result":{"agents":[{"agent":"agy","agent_status":"done","cwd":"%s","pane_id":"w2:pTEST"}]}}\n' "$cwd_val"
EOF
  chmod +x "$shim/herdr"

  # Case A: 50 minutes idle (3000s) -> inside [2700s, 3540s) warm cache window -> RESET
  brain="$TMP_ROOT/sm-brain-warm"
  mkdir -p "$brain/cid-warm/.system_generated/logs"
  ts_warm=$(iso_ago 3000)
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":150000,"cache_read_tokens":20000}\n' "$ts_warm" "$ts_warm" \
    > "$brain/cid-warm/.system_generated/logs/transcript.jsonl"
  out_warm=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" AGY_BRAIN_DIR="$brain" \
    bash "$ROOT/bin/fm-short-memory.sh" tick --explain --dry-run 2>&1)
  assert_contains "$out_warm" "decision: reset (dry run) - pane=w2:pTEST tokens=170000" \
    "short-memory triggers reset inside warm 45m..59m cache window"

  # Case B: 75 minutes idle (4500s) -> >= 3540s cache TTL -> NOOP (do not wake cold cache)
  brain="$TMP_ROOT/sm-brain-cold"
  mkdir -p "$brain/cid-cold/.system_generated/logs"
  ts_cold=$(iso_ago 4500)
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":150000,"cache_read_tokens":20000}\n' "$ts_cold" "$ts_cold" \
    > "$brain/cid-cold/.system_generated/logs/transcript.jsonl"
  out_cold=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" AGY_BRAIN_DIR="$brain" \
    bash "$ROOT/bin/fm-short-memory.sh" tick --explain --dry-run 2>&1)
  assert_contains "$out_cold" "decision: noop - cache expired" \
    "short-memory skips reset once 1-hour prompt cache has expired"

  # Case C: 10 minutes idle (600s) -> < 2700s -> NOOP (still active)
  brain="$TMP_ROOT/sm-brain-young"
  mkdir -p "$brain/cid-young/.system_generated/logs"
  ts_young=$(iso_ago 600)
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":150000,"cache_read_tokens":20000}\n' "$ts_young" "$ts_young" \
    > "$brain/cid-young/.system_generated/logs/transcript.jsonl"
  out_young=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" AGY_BRAIN_DIR="$brain" \
    bash "$ROOT/bin/fm-short-memory.sh" tick --explain --dry-run 2>&1)
  assert_contains "$out_young" "decision: noop - idle" \
    "short-memory stays noop when idle is below 45m threshold"

  # Case D: 50 minutes idle but only 40k tokens -> < 100k min-context-tokens -> NOOP
  brain="$TMP_ROOT/sm-brain-low"
  mkdir -p "$brain/cid-low/.system_generated/logs"
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":30000,"cache_read_tokens":10000}\n' "$ts_warm" "$ts_warm" \
    > "$brain/cid-low/.system_generated/logs/transcript.jsonl"
  out_low=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" AGY_BRAIN_DIR="$brain" \
    bash "$ROOT/bin/fm-short-memory.sh" tick --explain --dry-run 2>&1)
  assert_contains "$out_low" "decision: noop - context" \
    "short-memory stays noop when context tokens are below minimum"
}

# 11: short-memory timer CLI surface + fm-schedule list
t_scheduler_and_timer_surface() {
  local h help_out sched_out
  h=$(make_fixture_home "sched-surface")
  mkdir -p "$h/config/schedules"
  cat > "$h/config/schedules/retro" <<'EOF'
cadence=daily
quiet_minutes=15
require_signals=yes
command=bin/fm-retro-run.sh
EOF

  help_out=$(bash "$ROOT/bin/fm-short-memory.sh" --help 2>&1)
  assert_contains "$help_out" "install-timer" \
    "fm-short-memory.sh exposes install-timer subcommand"

  sched_out=$(FM_HOME="$h" bash "$ROOT/bin/fm-schedule.sh" list 2>&1)
  assert_contains "$sched_out" "retro" \
    "fm-schedule.sh list reports configured schedules cleanly"
}

# 12: warm-window agy weekly/monthly quota parser (quota-axi + Herdr status bar)
t_warm_agy_quota_parsing() {
  local out
  out=$(ROOT="$ROOT" bash -c '
    eval "$(sed -n "/^agy_duration_to_epoch()/,/^quota_read_agy()/p" "$ROOT/bin/fm-warm.sh" | sed "\$d")"
    agy_parse_status_quota "Gemini 4 Hydrogen (High) | ctx 120k | wk \$92.40/\$110 (\$17.60 left, 16%, in 1d4h) | mo \$360/\$440 (\$80 left, 18%, in 12d2h)" 1700000000
  ' 2>&1)
  assert_contains "$out" "weekly 84 1700100800" \
    "agy_parse_status_quota parses weekly used% and reset epoch"
  assert_contains "$out" "monthly 82 1701044000" \
    "agy_parse_status_quota parses monthly used% and reset epoch"
}

# 13: dashboard Usage reader for agy transcripts (first mate + worker)
t_dashboard_agy_usage() {
  local h h_fwd brain brain_native ts py out
  h=$(make_fixture_home "dash-usage")
  h_fwd=$h
  if command -v cygpath >/dev/null 2>&1; then h_fwd=$(cygpath -m "$h"); fi
  brain="$TMP_ROOT/brain-dash"
  mkdir -p "$brain/fm-cid/.system_generated/logs" "$brain/wk-cid/.system_generated/logs"
  ts=$(iso_ago 60)
  printf '{"type":"USER_INPUT","content":"FM_HOME=%s"}\n{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"%s","model":"gemini-4-neon-medium","input_tokens":5000,"output_tokens":400,"cache_read_tokens":20000}\n' "$h_fwd" "$ts" \
    > "$brain/fm-cid/.system_generated/logs/transcript.jsonl"
  printf '{"type":"USER_INPUT","content":"%s/state/demo-task.inbox projects/DemoProj"}\n{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"%s","model":"gemini-4-hydrogen-high","input_tokens":8000,"output_tokens":600,"cache_read_tokens":30000}\n' "$h_fwd" "$ts" \
    > "$brain/wk-cid/.system_generated/logs/transcript.jsonl"

  py=python
  command -v python >/dev/null 2>&1 && python --version >/dev/null 2>&1 || py=python3
  brain_native=$brain
  if command -v cygpath >/dev/null 2>&1; then brain_native=$(cygpath -w "$brain"); fi
  out=$(AGY_BRAIN_DIR="$brain_native" "$py" - "$ROOT/bin/fm-dashboard.py" "$h" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("d", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
u = mod.Usage(mod.Homes(sys.argv[2])).collect()
rows = u["7d"]["rows"]
print(json.dumps({"count": len(rows), "roles": sorted(r["role"] for r in rows), "inp": sum(r["inp"] for r in rows), "read": sum(r["read"] for r in rows), "usd_pos": sum(r["usd"] for r in rows) > 0, "unpriced": sum(r["unpriced"] for r in rows)}))
PY
  )
  assert_contains "$out" '"count": 2' \
    "fm-dashboard.py collects both first mate and worker agy transcripts"
  assert_contains "$out" '"inp": 13000' \
    "fm-dashboard.py sums agy input_tokens accurately"
  assert_contains "$out" '"read": 50000' \
    "fm-dashboard.py sums agy cache_read_tokens accurately"
  assert_contains "$out" '"usd_pos": true' \
    "fm-dashboard.py computes positive USD cost for Gemini 4 models"
  assert_contains "$out" '"unpriced": 0' \
    "fm-dashboard.py prices Gemini 4 models with zero unpriced calls"
}

# 14: Windows jq.exe CRLF guard (LF-only output, exit code preservation, subshell inheritance, hook coverage)
t_windows_jq_lf_only_and_hook_guard() {
  local val child_val ec hook_scripts s
  # Verify jq output has zero CR bytes and preserves exact equality & error exit codes
  val=$(printf '{"a":"NO_TOOL_CALL"}\n' | jq -r '.a')
  assert_equals "NO_TOOL_CALL" "$val" \
    "jq -r emits LF-only output with no trailing CR after sourcing fm-win-env.sh"

  child_val=$(bash -c 'printf "{\"a\":\"NO_TOOL_CALL\"}\n" | jq -r ".a"')
  assert_equals "NO_TOOL_CALL" "$child_val" \
    "LF-only jq function propagates to child bash subshells"

  ec=0
  printf 'not-json\n' | jq . >/dev/null 2>&1 || ec=$?
  assert_not_equals "0" "$ec" \
    "LF-only jq wrapper preserves non-zero exit code on invalid JSON"

  # Static CI guard: every hook entrypoint in .agents/hooks.json must source fm-win-env.sh
  hook_scripts=$(grep -oE 'bin/fm-[a-z0-9-]+\.sh' "$ROOT/.agents/hooks.json" | sort -u)
  for s in $hook_scripts; do
    assert_grep 'fm-win-env.sh' "$ROOT/$s" \
      "hook entrypoint $s sources bin/fm-win-env.sh for Windows PATH and LF-only jq"
  done
}

# 15: Windows agy hook ancestry fallback when ANTIGRAVITY_LS_ADDRESS is unset
t_windows_agy_hook_ancestry_fallback() {
  local out
  assert_grep 'fm_win_kernel_ancestry_pids' "$ROOT/bin/fm-session-lock-lib.sh" \
    "fm-session-lock-lib.sh defines Windows kernel ancestry fallback for agy hooks"
  case "$(uname -s 2>/dev/null || true)" in
    MINGW*|MSYS*|CYGWIN*)
      out=$(ROOT="$ROOT" env -u ANTIGRAVITY_LS_ADDRESS bash -c '
        . "$ROOT/bin/fm-win-env.sh"
        . "$ROOT/bin/fm-session-lock-lib.sh"
        fm_win_command() { printf "agy\n"; }
        fm_win_harness_ancestry_pids
      ' 2>&1)
      assert_contains "$out" "win:" \
        "fm_win_harness_ancestry_pids resolves win:<pid> via kernel ancestry when ANTIGRAVITY_LS_ADDRESS is unset"
      ;;
  esac
}

# 16: MSYS2 /clear path-conversion guard in short-memory and herdr backend
t_short_memory_no_msys_pathconv() {
  local h shim brain cwd_val ts_warm log_file out
  assert_grep 'MSYS_NO_PATHCONV=1' "$ROOT/bin/backends/herdr.sh" \
    "bin/backends/herdr.sh disables MSYS2 path conversion when sending pane text"

  h=$(make_fixture_home "short-memory-clear")
  shim="$TMP_ROOT/shim-sm-clear"
  brain="$TMP_ROOT/sm-brain-clear"
  log_file="$TMP_ROOT/herdr-clear.log"
  mkdir -p "$shim" "$brain/cid-clear/.system_generated/logs"
  cat > "$h/config/short-memory" <<'EOF'
fresh=on
idle-seconds=2700
cache-ttl-seconds=3540
min-context-tokens=100000
EOF
  ts_warm=$(iso_ago 3000)
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":150000,"cache_read_tokens":20000}\n' "$ts_warm" "$ts_warm" \
    > "$brain/cid-clear/.system_generated/logs/transcript.jsonl"
  cwd_val=$(cd "$h" && (pwd -W 2>/dev/null || pwd))
  cat > "$shim/herdr" <<EOF
#!/usr/bin/env bash
if [ "\$1" = agent ] && [ "\$2" = list ]; then
  printf '{"result":{"agents":[{"agent":"agy","agent_status":"done","cwd":"%s","pane_id":"w2:pCLR"}]}}\n' "$cwd_val"
  exit 0
fi
if [ "\$1" = pane ] && [ "\$2" = run ]; then
  printf 'NO_PATHCONV=%s ARG_CONV=%s CMD=%s\n' "\${MSYS_NO_PATHCONV:-unset}" "\${MSYS2_ARG_CONV_EXCL:-unset}" "\$4" >> "$log_file"
  if [ "\$4" != "/clear" ]; then
    printf 'handoff note\n' > "$h/state/.short-memory-handoff.md"
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "$shim/herdr"

  FM_SHORT_MEMORY_POLL=0 PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" AGY_BRAIN_DIR="$brain" \
    bash "$ROOT/bin/fm-short-memory.sh" tick >/dev/null 2>&1 || true
  out=$(cat "$log_file" 2>/dev/null || true)
  assert_contains "$out" "NO_PATHCONV=1 ARG_CONV=* CMD=/clear" \
    "fm-short-memory.sh sends literal /clear with MSYS_NO_PATHCONV=1 and MSYS2_ARG_CONV_EXCL=*"
}

fm_test_run \
  t_agy_lean_and_permission_mode \
  t_startup_memory_budget \
  t_brief_wait_no_turns_and_worker_compact_rules \
  t_scripted_checks \
  t_compact_rules_agy \
  t_warm_window_agy \
  t_short_memory_cache_ttl_window \
  t_scheduler_and_timer_surface \
  t_warm_agy_quota_parsing \
  t_dashboard_agy_usage \
  t_windows_jq_lf_only_and_hook_guard \
  t_windows_agy_hook_ancestry_fallback \
  t_short_memory_no_msys_pathconv
