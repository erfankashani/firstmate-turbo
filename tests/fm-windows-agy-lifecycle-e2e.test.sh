#!/usr/bin/env bash
# Deterministic Windows + agy full-lifecycle E2E test for Firstmate Turbo.
#
# Drives the real Firstmate engine scripts end-to-end on an isolated fixture
# home, isolated git repo + worktree, and deterministic fake Herdr/agy shims:
#   1. Project registration, brief generation (wait-no-turns), and worker worktree
#   2. Stub worker commits work and emits status updates -> wake reconciliation
#   3. Windows agy hook ancestry wakeup without ANTIGRAVITY_LS_ADDRESS
#   4. Short-memory engine with a short cache TTL (2s idle / 15s TTL):
#      active noop -> warm handoff + literal /clear (MSYS_NO_PATHCONV=1) ->
#      next-session handoff -> expired cold-cache noop
#   5. Unlanded-work teardown refusal (Hard Rule 3), then landed merge +
#      full fm-teardown.sh cleanup (pane close, worktree removal, backlog close)
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ -f "$ROOT/bin/fm-win-env.sh" ]; then
  # shellcheck source=bin/fm-win-env.sh
  . "$ROOT/bin/fm-win-env.sh"
fi

TMP_ROOT=$(fm_test_tmproot fm-win-agy-lifecycle-e2e)

iso_ago() {
  local secs=$1 py=""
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

t_windows_agy_full_lifecycle_e2e() {
  local h shim bare proj wt wt_root brain herdr_log pane_state cwd_val
  h="$TMP_ROOT/home"
  shim="$TMP_ROOT/shim"
  bare="$TMP_ROOT/origin.git"
  proj="$h/projects/DemoApp"
  wt_root="$TMP_ROOT/worktrees"
  wt="$wt_root/demo-e2e-task"
  brain="$TMP_ROOT/brain"
  herdr_log="$TMP_ROOT/herdr.log"
  pane_state="$TMP_ROOT/pane-alive"

  mkdir -p "$h/config" "$h/data" "$h/state" "$h/projects" "$shim" "$wt_root" "$brain"
  : > "$herdr_log"
  printf 'alive\n' > "$pane_state"

  # --- Stage 1: Configure Turbo home, git repo, backlog, brief & worktree ---
  printf 'backend=herdr\n' > "$h/config/backend"
  printf 'agy\n' > "$h/config/crew-harness"
  touch "$h/config/wait-no-turns"
  cat > "$h/config/worker-compact-rules" <<'EOF'
preserve=decisions,file-paths,test-status
drop=raw-logs
EOF
  # Very short cache TTL window: active <10s, warm [10s, 25s), cold >=25s
  cat > "$h/config/short-memory" <<'EOF'
fresh=on
idle-seconds=10
cache-ttl-seconds=25
min-context-tokens=1000
EOF

  git init --bare "$bare" >/dev/null 2>&1
  git -C "$bare" symbolic-ref HEAD refs/heads/main
  git clone "$bare" "$proj" >/dev/null 2>&1
  git -C "$proj" config user.name "Firstmate E2E"
  git -C "$proj" config user.email "e2e@firstmate.local"
  git -C "$proj" checkout -b main >/dev/null 2>&1
  printf 'hello\n' > "$proj/README.md"
  git -C "$proj" add README.md
  git -C "$proj" commit -m "Initial commit" >/dev/null 2>&1
  git -C "$proj" push -u origin main >/dev/null 2>&1

  cat > "$h/data/projects.md" <<'EOF'
# Projects

- **DemoApp**: `projects/DemoApp` (delivery: pr)
EOF
  cat > "$h/data/backlog.md" <<'EOF'
# Backlog

## Queued
- [ ] demo-e2e-task - Add feature.txt via stub worker (repo: DemoApp) (kind: ship)

## Done
EOF

  # Deterministic fake herdr CLI shim supporting both short-memory and teardown
  cwd_val=$(cd "$h" && (pwd -W 2>/dev/null || pwd))
  cat > "$shim/herdr" <<EOF
#!/usr/bin/env bash
printf 'HERDR_CALL: %s | NO_PATHCONV=%s | ARG_CONV=%s\n' "\$*" "\${MSYS_NO_PATHCONV:-unset}" "\${MSYS2_ARG_CONV_EXCL:-unset}" >> "$herdr_log"
case "\${1:-} \${2:-}" in
  "status --json")
    printf '{"client":{"version":"0.9.3","protocol":22},"server":{"running":true}}\n'
    exit 0
    ;;
  "agent list")
    printf '{"result":{"agents":[{"agent":"agy","agent_status":"done","cwd":"%s","pane_id":"w1:pMAIN"}]}}\n' "$cwd_val"
    exit 0
    ;;
  "pane get")
    if [ -f "$pane_state" ]; then
      printf '{"result":{"pane":{"pane_id":"%s","alive":true,"foreground_cwd":"%s"}}}\n' "\${3:-w1:pE2E}" "$cwd_val"
      exit 0
    fi
    printf '{"error":{"code":"pane_not_found"}}\n' >&2
    exit 1
    ;;
  "pane close")
    rm -f "$pane_state"
    printf '{"result":{"closed":true}}\n'
    exit 0
    ;;
  "pane run")
    if [ "\${4:-}" != "/clear" ]; then
      printf 'handoff note for demo-e2e-task\n' > "$h/state/.short-memory-handoff.md"
    fi
    printf '{"result":{"ok":true}}\n'
    exit 0
    ;;
  "session list")
    printf '{"sessions":[{"name":"default","running":true,"socket_path":"%s/fake.sock"}]}\n' "$TMP_ROOT"
    exit 0
    ;;
  "workspace list")
    printf '{"result":{"workspaces":[]}}\n'
    exit 0
    ;;
esac
printf '{"result":{}}\n'
exit 0
EOF
  chmod +x "$shim/herdr"

  # Deterministic fake treehouse CLI shim so Stage 5 teardown works without
  # requiring treehouse pre-installed on CI runners (e.g. windows-latest).
  cat > "$shim/treehouse" <<EOF
#!/usr/bin/env bash
printf 'TREEHOUSE_CALL: %s\n' "\$*" >> "$herdr_log"
exit 0
EOF
  chmod +x "$shim/treehouse"

  # Generate worker brief via real fm-brief.sh
  FM_HOME="$h" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-brief.sh" demo-e2e-task DemoApp --mode direct-PR >/dev/null 2>&1
  assert_present "$h/data/demo-e2e-task/brief.md" \
    "Stage 1: fm-brief.sh creates brief.md for demo-e2e-task"
  assert_contains "$(cat "$h/data/demo-e2e-task/brief.md")" "# Waiting" \
    "Stage 1: worker brief includes wait-no-turns # Waiting contract"

  # Create real worker git worktree and task metadata
  git -C "$proj" worktree add -b fm/demo-e2e-task "$wt" main >/dev/null 2>&1
  cat > "$h/state/demo-e2e-task.meta" <<EOF
id=demo-e2e-task
endpoint_task_id=demo-e2e-task
project=$proj
kind=ship
mode=direct-PR
harness=agy
backend=herdr
window=default:w1:pE2E
herdr_session=default
herdr_workspace_id=w1
herdr_tab_id=w1:t1
herdr_pane_id=w1:pE2E
worktree=$wt
branch=fm/demo-e2e-task
spawn_gen=s1796408236.487027.1
EOF

  # --- Stage 2 & 3: Real worker status publication + real Stop-hook wakeup ---
  printf 'implemented by e2e stub worker\n' > "$wt/feature.txt"
  git -C "$wt" add feature.txt
  git -C "$wt" commit -m "Add feature.txt" >/dev/null 2>&1
  git -C "$wt" push -u origin fm/demo-e2e-task >/dev/null 2>&1

  case "$(uname -s 2>/dev/null || true)" in
    MINGW*|MSYS*|CYGWIN*)
      assert_contains "$(cat "$h/data/demo-e2e-task/brief.md")" "fm-status-append.sh" \
        "Stage 2a: Windows worker brief provides PowerShell-safe fm-status-append.sh command"

      local root_m state_m neg_status host_dir agy_exe driver_py py_real py_home_w py_home_u
      local stop_cmd stop_out_file stop_err_file agy_bg_pid ticks reclaimed_lock stop_out agy_winpid
      root_m=$(cygpath -m "$ROOT")
      state_m=$(cygpath -m "$h/state")
      neg_status="$h/state/dropped-by-ps.status"

      # Negative control: prove PowerShell 5.1 strips inner quotes in `bash -c '...'`
      # and drops `>>` with exit code 0 (the exact bug that silenced worker wakes).
      MSYS_NO_PATHCONV=1 powershell.exe -NoProfile -NonInteractive -Command \
        "bash -c 'echo \"done [at=123]: dropped\" >> \"$(cygpath -m "$neg_status")\"'" >/dev/null 2>&1 || true
      assert_absent "$neg_status" \
        "Stage 2b: negative control confirms PowerShell 5.1 bash -c inner-quote bug drops >> status file"

      # Stage a real signed native Win32 console binary named agy.EXE (uppercase .EXE,
      # in a directory NOT named /agy/) by copying the signed base python.exe (avoids
      # Windows 11 Smart App Control / WDAC blocking unsigned Add-Type binaries).
      # It strips ANTIGRAVITY_* env vars and runs the verbatim .agents/hooks.json Stop
      # command via cmd.exe /d /s /c.
      host_dir="$TMP_ROOT/antigravity-host"
      mkdir -p "$host_dir"
      agy_exe="$host_dir/agy.EXE"
      driver_py="$host_dir/agy_driver.py"
      py_real=$(python -c "import sys; print(getattr(sys, '_base_executable', sys.executable))" | tr -d '\r')
      py_home_w=$(python -c "import sys; print(sys.base_prefix)" | tr -d '\r')
      py_home_u=$(cygpath -u "$py_home_w")
      cp "$(cygpath -u "$py_real")" "$agy_exe"
      chmod +x "$agy_exe"
      cat > "$driver_py" <<'PYEOF'
import os
import subprocess
import sys

sys.stderr.write(f"AGY_WINPID={os.getpid()}\n")
sys.stderr.flush()
env = dict(os.environ)
for k in (
    "PYTHONHOME",
    "ANTIGRAVITY_LS_ADDRESS",
    "ANTIGRAVITY_AGENT",
    "ANTIGRAVITY_CONVERSATION_ID",
    "FM_TASK_ID",
):
    env.pop(k, None)
cmd = env["FM_E2E_HOOK_CMD"]
p = subprocess.Popen(
    f'cmd.exe /d /s /c "{cmd}"',
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    env=env,
)
out, err = p.communicate(
    b'{"terminationReason":"NO_TOOL_CALL","executionNum":1,"conversationId":"e2e-stop-conv"}\n'
)
sys.stdout.buffer.write(out)
sys.stdout.buffer.flush()
if err:
    sys.stderr.buffer.write(err)
    sys.stderr.buffer.flush()
raise SystemExit(p.returncode)
PYEOF
      assert_present "$agy_exe" \
        "Stage 3a: staged signed native Win32 agy.EXE host binary"

      # Seed a stale dead Windows PID in state/.lock (simulating an agy restart)
      printf 'win:999999\n' > "$h/state/.lock"
      stop_cmd=$(jq -r '.firstmate.Stop[0].command' "$ROOT/.agents/hooks.json")
      stop_out_file="$TMP_ROOT/stop-hook.stdout"
      stop_err_file="$TMP_ROOT/stop-hook.stderr"

      # Launch agy.EXE running the verbatim .agents/hooks.json Stop hook
      (
        cd "$ROOT" || exit 1
        PATH="$shim:$py_home_u:$PATH" \
        PYTHONHOME="$py_home_w" \
        FM_HOME="$h" \
        FM_STATE_OVERRIDE="$h/state" \
        FM_CONFIG_OVERRIDE="$h/config" \
        FM_DATA_OVERRIDE="$h/data" \
        FM_POLL=1 \
        FM_AGY_PARK_POLL=1 \
        FM_AGY_PARK_TIMEOUT=60 \
        FM_E2E_HOOK_CMD="$stop_cmd" \
        "$agy_exe" "$(cygpath -m "$driver_py")" >"$stop_out_file" 2>"$stop_err_file"
      ) &
      agy_bg_pid=$!

      # Wait until Stop hook reclaims stale lock and arms a live watcher beacon
      ticks=0
      while [ "$ticks" -lt 80 ]; do
        if [ -f "$h/state/.agy-park-owner" ] && [ -f "$h/state/.last-watcher-beat" ]; then
          break
        fi
        kill -0 "$agy_bg_pid" 2>/dev/null || break
        sleep 0.5
        ticks=$((ticks + 1))
      done

      reclaimed_lock=$(cat "$h/state/.lock" 2>/dev/null | tr -d '\r')
      agy_winpid=$(sed -n 's/^AGY_WINPID=//p' "$stop_err_file" 2>/dev/null | tr -d '\r' | head -n 1)
      if [ "$reclaimed_lock" = "win:999999" ]; then
        printf 'DIAG stop_cmd=%s\nDIAG stdout=%s\nDIAG stderr=%s\n' \
          "$stop_cmd" "$(cat "$stop_out_file" 2>/dev/null || true)" "$(cat "$stop_err_file" 2>/dev/null || true)" >&2
      fi
      assert_not_equals "win:999999" "$reclaimed_lock" \
        "Stage 3b: Stop hook reclaimed stale win:999999 lock without ANTIGRAVITY_LS_ADDRESS"
      assert_equals "win:$agy_winpid" "$reclaimed_lock" \
        "Stage 3b: Stop hook bound state/.lock to exact native agy.EXE PID (win:$agy_winpid)"

      # While Stop hook is parked on fm-watch-arm.sh, publish worker status via real PowerShell 5.1
      MSYS_NO_PATHCONV=1 powershell.exe -NoProfile -NonInteractive -Command \
        "bash '$root_m/bin/fm-status-append.sh' '$state_m/demo-e2e-task.status' working 'implementing feature.txt via PowerShell'" >/dev/null 2>&1
      MSYS_NO_PATHCONV=1 powershell.exe -NoProfile -NonInteractive -Command \
        "bash '$root_m/bin/fm-status-append.sh' '$state_m/demo-e2e-task.status' done 'committed and pushed feature.txt (\$1.23) on fm/demo-e2e-task'" >/dev/null 2>&1
      assert_present "$h/state/demo-e2e-task.status" \
        "Stage 3c: worker PowerShell 5.1 fm-status-append.sh wrote status file on disk"

      wait "$agy_bg_pid" 2>/dev/null || true
      stop_out=$(cat "$stop_out_file" 2>/dev/null || true)
      case "$stop_out" in
        *$'\r'*) fail "Stage 3d: Stop hook emitted CR byte in JSON wakeup payload" ;;
        *) pass "Stage 3d: Stop hook JSON wakeup payload is strictly LF-only" ;;
      esac
      assert_contains "$stop_out" '"decision":"continue"' \
        "Stage 3d: Stop hook woke up and returned decision:continue when PowerShell worker appended done"
      assert_contains "$stop_out" "firstmate watcher wake" \
        "Stage 3d: Stop hook wakeup reason carries watcher wake banner"
      assert_contains "$stop_out" "signal:" \
        "Stage 3d: Stop hook wakeup reason carries signal line for demo-e2e-task"
      ;;
    *)
      FM_HOME="$h" bash "$ROOT/bin/fm-status-append.sh" "$h/state/demo-e2e-task.status" \
        working "implementing feature.txt" >/dev/null 2>&1
      FM_HOME="$h" bash "$ROOT/bin/fm-status-append.sh" "$h/state/demo-e2e-task.status" \
        done "committed and pushed feature.txt on fm/demo-e2e-task" >/dev/null 2>&1
      ;;
  esac

  local crew_out wake_out
  crew_out=$(PATH="$shim:$PATH" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" \
    FM_CONFIG_OVERRIDE="$h/config" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-crew-state.sh" demo-e2e-task 2>&1 || true)
  assert_contains "$crew_out" "done" \
    "Stage 2: fm-crew-state.sh reconciles worker done status"

  wake_out=$(PATH="$shim:$PATH" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" \
    FM_CONFIG_OVERRIDE="$h/config" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-wake-drain.sh" 2>&1 || true)
  assert_contains "$wake_out" "demo-e2e-task" \
    "Stage 2: fm-wake-drain.sh surfaces worker update for primary"

  # --- Stage 4: Short-memory with short cache TTL (idle=10s, ttl=25s) ---
  local b_active b_warm b_cold out_active out_handoff out_cold log_out

  # 4a: 0s idle (< 10s) -> active noop
  b_active="$brain/active"
  mkdir -p "$b_active/cid-a/.system_generated/logs"
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":2000,"cache_read_tokens":500}\n' \
    "$(iso_ago 0)" "$(iso_ago 0)" > "$b_active/cid-a/.system_generated/logs/transcript.jsonl"
  out_active=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" AGY_BRAIN_DIR="$b_active" \
    bash "$ROOT/bin/fm-short-memory.sh" tick --explain --dry-run 2>&1)
  assert_contains "$out_active" "decision: noop - idle" \
    "Stage 4a: short-memory stays noop while session is active (<10s)"

  # 4b: 15s idle (inside [10s, 25s) warm window) -> real handoff + /clear with MSYS_NO_PATHCONV=1
  b_warm="$brain/warm"
  mkdir -p "$b_warm/cid-w/.system_generated/logs"
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":2000,"cache_read_tokens":500}\n' \
    "$(iso_ago 15)" "$(iso_ago 15)" > "$b_warm/cid-w/.system_generated/logs/transcript.jsonl"
  FM_SHORT_MEMORY_POLL=0 PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" AGY_BRAIN_DIR="$b_warm" \
    bash "$ROOT/bin/fm-short-memory.sh" tick >/dev/null 2>&1
  assert_present "$h/state/.short-memory-pending" \
    "Stage 4b: short-memory records .short-memory-pending after warm reset"
  log_out=$(cat "$herdr_log")
  assert_contains "$log_out" "HERDR_CALL: pane run w1:pMAIN /clear | NO_PATHCONV=1 | ARG_CONV=*" \
    "Stage 4b: short-memory sends literal /clear with MSYS_NO_PATHCONV=1"

  # 4c: Next session consumes handoff note cleanly
  out_handoff=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-short-memory.sh" handoff 2>&1)
  assert_contains "$out_handoff" "handoff note for demo-e2e-task" \
    "Stage 4c: next session reads handoff note written before /clear"
  assert_absent "$h/state/.short-memory-pending" \
    "Stage 4c: .short-memory-pending is cleared after handoff delivery"

  # 4d: 40s idle (>= 25s TTL) -> cold cache expired noop
  b_cold="$brain/cold"
  mkdir -p "$b_cold/cid-c/.system_generated/logs"
  printf '{"type":"USER_INPUT","source":"USER_EXPLICIT","created_at":"%s"}\n{"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":2000,"cache_read_tokens":500}\n' \
    "$(iso_ago 40)" "$(iso_ago 40)" > "$b_cold/cid-c/.system_generated/logs/transcript.jsonl"
  out_cold=$(PATH="$shim:$PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" AGY_BRAIN_DIR="$b_cold" \
    bash "$ROOT/bin/fm-short-memory.sh" tick --explain --dry-run 2>&1)
  assert_contains "$out_cold" "decision: noop - cache expired" \
    "Stage 4d: short-memory skips reset once short 25s cache TTL expires"

  # --- Stage 5: Unlanded refusal (Hard Rule 3), then landed teardown cleanup ---
  printf 'uncommitted wip\n' > "$wt/uncommitted.txt"
  local td_rc=0 td_refuse_out=""
  td_refuse_out=$(PATH="$shim:$PATH" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" \
    FM_CONFIG_OVERRIDE="$h/config" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-teardown.sh" demo-e2e-task 2>&1) || td_rc=$?
  assert_not_equals "0" "$td_rc" \
    "Stage 5a: fm-teardown.sh refuses to tear down unlanded work ($td_refuse_out)"
  assert_present "$h/state/demo-e2e-task.meta" \
    "Stage 5a: refused teardown preserves task metadata"
  assert_present "$wt" \
    "Stage 5a: refused teardown preserves worker worktree"
  rm -f "$wt/uncommitted.txt"

  # Simulate landing PR onto origin/main, then tear down cleanly
  git -C "$proj" merge --ff-only fm/demo-e2e-task >/dev/null 2>&1
  git -C "$proj" push origin main >/dev/null 2>&1

  local td_out
  td_out=$(PATH="$shim:$PATH" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" \
    FM_CONFIG_OVERRIDE="$h/config" FM_DATA_OVERRIDE="$h/data" \
    bash "$ROOT/bin/fm-teardown.sh" demo-e2e-task 2>&1)
  assert_contains "$td_out" "teardown demo-e2e-task complete" \
    "Stage 5b: fm-teardown.sh completes cleanup after branch lands on main"
  assert_absent "$h/state/demo-e2e-task.meta" \
    "Stage 5b: task metadata removed by teardown"
  assert_contains "$(cat "$herdr_log")" "HERDR_CALL: pane close w1:pE2E" \
    "Stage 5b: herdr pane close invoked for worker pane"
  assert_contains "$(cat "$herdr_log")" "TREEHOUSE_CALL: return" \
    "Stage 5b: treehouse return invoked for worker worktree"
  assert_contains "$(cat "$h/data/backlog.md")" "- [x] demo-e2e-task" \
    "Stage 5b: backlog entry marked closed by teardown"
}

fm_test_run t_windows_agy_full_lifecycle_e2e
