#!/usr/bin/env bash
# tests/fm-spawn-claude-lean.test.sh - config/claude-lean (docs/configuration.md
# "Lean Claude launches"). Drives the real spawn, launcher, and generated
# pipeline claude against fake tmux, claude, and no-mistakes binaries, and
# reads what the agent would actually receive.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-claude-lean)

# A claude that prints one argument per line, then the pipeline home it was given.
install_claude_probe() {  # <fakebin>
  cat > "$1/claude" <<'SH'
#!/bin/sh
printf '%s\n' "$@"
printf 'NM_HOME=%s\n' "${NM_HOME-unset}"
SH
  chmod +x "$1/claude"
}

# A no-mistakes that records which home each init ran against.
install_nm_probe() {  # <fakebin>
  cat > "$1/no-mistakes" <<'SH'
#!/bin/sh
printf '%s %s\n' "${NM_HOME-unset}" "$*" >> "$(dirname "$0")/nm.log"
SH
  chmod +x "$1/no-mistakes"
}

# make_case <name> <id>: a home whose user has settings, a CLAUDE.md, a used and
# an unused skill, and a project gated in the shared no-mistakes home.
make_case() {
  CASE_DIR="$TMP_ROOT/$1"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  USER_HOME="$HOME_DIR/user-home"
  LEAN_ROOT="$USER_HOME/.firstmate-lean"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  fm_test_spawn_home "$HOME_DIR" claude
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$1"
  fm_test_spawn_brief "$HOME_DIR" "$2"
  mkdir -p "$USER_HOME/.claude/skills/no-mistakes" "$USER_HOME/.claude/skills/ponytail" \
    "$USER_HOME/.no-mistakes"
  printf '{"effortLevel":"medium","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"gh-axi"},{"type":"command","command":"herdr-agent-state.sh session"}]}]},"enabledPlugins":{"p@m":true}}\n' \
    > "$USER_HOME/.claude/settings.json"
  printf 'user rule\n' > "$USER_HOME/.claude/CLAUDE.md"
  printf 'agent: claude\n' > "$USER_HOME/.no-mistakes/config.yaml"
  git -C "$PROJ_DIR" remote add no-mistakes "$USER_HOME/.no-mistakes/repos/abc.git"
  install_nm_probe "$FAKEBIN_DIR"
}

run_case_spawn() {
  : > "$LAUNCH_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

# What the agent receives when the emitted launch runs in a pane shell.
launched_argv() {
  install_claude_probe "$FAKEBIN_DIR"
  env -i HOME="$USER_HOME" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm /bin/sh -c "$(cat "$LAUNCH_LOG")"
}

# The value following <flag> in a one-argument-per-line listing.
arg_after() {  # <argv> <flag>
  printf '%s\n' "$1" | awk -v flag="$2" 'found { print; exit } $0 == flag { found = 1 }'
}

gate_url() {
  git -C "$PROJ_DIR" remote get-url no-mistakes
}

assert_lean_argv() {  # <argv> <label>
  local argv=$1 label=$2 settings kit
  assert_contains "$argv" '--strict-mcp-config' "$label: MCP servers must be off"
  assert_contains "$argv" '--no-chrome' "$label: the built-in Chrome MCP server must be off"
  assert_equals 'project,local' "$(arg_after "$argv" --setting-sources)" \
    "$label: user settings, plugins, and skills must be off"
  assert_equals "$USER_HOME/.claude/CLAUDE.md" "$(arg_after "$argv" --append-system-prompt-file)" \
    "$label: the user's instructions must survive"
  kit=$(printf '%s\n' "$argv" | grep '/state/claude-lean-kit') ||
    fail "$label: the skill kit is not added from the home, so Claude would park on a directory question: $argv"
  assert_present "$kit/.claude/skills/no-mistakes" "$label: the used user skill must be handed back"
  assert_absent "$kit/.claude/skills/ponytail" "$label: an unused user skill must stay off"
  settings=$(arg_after "$argv" --settings)
  jq -e '.effortLevel == "medium" and [.hooks.SessionStart[].hooks[].command] == ["herdr-agent-state.sh session"]
    and (has("enabledPlugins") | not)
    and .feedbackDrafts == "off" and .attribution.commit == ""
    and .skillOverrides.dataviz == "off" and (.skillOverrides | has("verify") | not)
    and (.permissions.deny | index("Artifact") != null)' \
    "$settings" >/dev/null || fail "$label: wrong merged settings: $(cat "$settings")"
}

test_switch_off_is_unchanged() {
  local out launch
  make_case off off-a1
  out=$(run_case_spawn off-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  expect_code 0 $? "spawn without the switch should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" '--strict-mcp-config' "an unswitched launch must keep MCP servers"
  assert_not_contains "$launch" '--setting-sources' "an unswitched launch must keep user settings"
  assert_not_contains "$launch" 'NM_HOME' "an unswitched launch must not pick a pipeline home"
  assert_contains "$launch" "--settings '{\"feedbackDrafts\":\"off\"" \
    "an unswitched launch keeps its inline settings"
  assert_absent "$LEAN_ROOT" "an unswitched spawn must generate nothing"
  assert_no_grep " init " "$FAKEBIN_DIR/nm.log" "an unswitched spawn must not initialize a gate"
  assert_equals "$USER_HOME/.no-mistakes/repos/abc.git" "$(gate_url)" "the gate must stay put"
  pass "without config/claude-lean a claude launch is as before"
}

test_ship_and_scout_are_lean() {
  local kind out argv id
  for kind in ship scout; do
    id="on-$kind-a1"
    make_case "on-$kind" "$id"
    : > "$HOME_DIR/config/claude-lean"
    if [ "$kind" = ship ]; then
      out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
    else
      out=$(run_case_spawn "$id" "$PROJ_DIR" --scout)
    fi
    expect_code 0 $? "lean $kind spawn should succeed: $out"
    argv=$(launched_argv) || fail "lean $kind: the emitted launch failed to run"
    assert_lean_argv "$argv" "$kind"
    assert_contains "$argv" "NM_HOME=$LEAN_ROOT/no-mistakes" \
      "$kind: the worker must drive the lean pipeline home"
    assert_equals "$LEAN_ROOT/no-mistakes/repos/abc.git" "$(gate_url)" \
      "$kind: the project's gate must move to the lean pipeline home"
    assert_grep "$LEAN_ROOT/no-mistakes init --skip-user-skill" "$FAKEBIN_DIR/nm.log" \
      "$kind: the gate must be initialized in the lean pipeline home"
    pass "a lean $kind launch gets the lean flags and pipeline home"
  done
}

test_secondmate_is_lean() {
  local out argv sm
  make_case sm sm-lean
  : > "$HOME_DIR/config/claude-lean"
  sm="$CASE_DIR/secondmate-home"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf 'sm-lean\n' > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  out=$(run_case_spawn sm-lean "$sm" --secondmate)
  expect_code 0 $? "lean secondmate spawn should succeed: $out"
  argv=$(launched_argv) || fail "lean secondmate: the emitted launch failed to run"
  assert_lean_argv "$argv" secondmate
  jq -e '.hooks.UserPromptSubmit' "$(arg_after "$argv" --settings)" >/dev/null \
    || fail "a lean secondmate must keep its busy hooks"
  assert_present "$sm/config/claude-lean" "a secondmate home must inherit the switch"
  pass "a lean secondmate launch keeps its hooks and inherits the switch"
}

test_window_is_carried() {
  local out settings account
  make_case window window-a1
  : > "$HOME_DIR/config/claude-lean"
  printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":300000}}}\n' > "$USER_HOME/.claude/settings.json"
  account="$CASE_DIR/account"
  mkdir -p "$account"
  printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":500000,"effortLevel":"low"}}}\n' \
    > "$account/settings.json"
  # shellcheck disable=SC2016  # expanded by the inner shell
  settings='. "$1/bin/fm-claude-lean-lib.sh"; fm_claude_lean_settings "$2" "{}" "$3"'
  HOME="$USER_HOME" bash -c "$settings" _ "$ROOT" "$account" "$CASE_DIR/out.json" || fail "settings failed"
  jq -e '.modelSettings["claude-opus-5-5"] == {"autoCompactWindow":300000,"effortLevel":"low"}
      and (has("env") | not)' "$CASE_DIR/out.json" >/dev/null \
    || fail "an account launch must carry the user's own window: $(cat "$CASE_DIR/out.json")"

  printf 'window=250000\n' > "$HOME_DIR/config/claude-lean"
  out=$(run_case_spawn window-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  expect_code 0 $? "lean spawn should succeed: $out"
  out=$(launched_argv) || fail "lean window: the emitted launch failed to run"
  jq -e '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW == "250000"' "$(arg_after "$out" --settings)" >/dev/null \
    || fail "config/claude-lean window= must reach the worker"
  pass "lean launches carry the user's compaction window, or the turbo override"
}

test_worker_compact_rules() {
  local out local_settings
  make_case rules rules-a1
  out=$(run_case_spawn rules-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  expect_code 0 $? "spawn should succeed: $out"
  local_settings="$WT_DIR/.claude/settings.local.json"
  jq -e '(.hooks | has("PreCompact") or has("SessionStart") | not) and (has("env") | not)' \
    "$local_settings" >/dev/null || fail "off by default: $(cat "$local_settings")"

  make_case rules-on rules-b2
  printf 'window=150000\n' > "$HOME_DIR/config/worker-compact-rules"
  : > "$HOME_DIR/config/claude-lean"
  out=$(run_case_spawn rules-b2 "$PROJ_DIR" --scout)
  expect_code 0 $? "spawn with the rules should succeed: $out"
  local_settings="$WT_DIR/.claude/settings.local.json"
  jq -e '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW == "150000" and .hooks.UserPromptSubmit' \
    "$local_settings" >/dev/null || fail "window and busy hooks: $(cat "$local_settings")"
  out=$(printf '{"transcript_path":"/t.jsonl"}' |
    sh -c "$(jq -r '.hooks.PreCompact[0].hooks[0].command' "$local_settings")")
  assert_contains "$out" "Full transcript of this session: /t.jsonl" "the registered PreCompact command"
  out=$(sh -c "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$local_settings")" </dev/null)
  assert_contains "$out" "small context window" "the registered SessionStart command"
  out=$(launched_argv) || fail "rules: the emitted launch failed to run"
  jq -e '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW == "150000"' "$(arg_after "$out" --settings)" >/dev/null \
    || fail "the lean settings file must carry the worker window"
  pass "config/worker-compact-rules adds the worker rules and window, off by default"
}

test_pipeline_home() {
  local out nm argv wt_db
  make_case pipe pipe-a1
  : > "$HOME_DIR/config/claude-lean"
  out=$(run_case_spawn pipe-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  expect_code 0 $? "lean spawn should succeed: $out"
  nm="$LEAN_ROOT/no-mistakes"
  assert_grep 'agent: claude' "$nm/config.yaml" "the shared pipeline config must carry over"
  assert_grep "claude: $nm/claude-lean" "$nm/config.yaml" "pipeline agents must use the lean launcher"
  install_claude_probe "$FAKEBIN_DIR"
  argv=$(PATH="$FAKEBIN_DIR:$PATH" "$nm/claude-lean" -p)
  assert_contains "$argv" '--strict-mcp-config' "pipeline agent: MCP servers must be off"
  assert_equals 'project,local' "$(arg_after "$argv" --setting-sources)" "pipeline agent: user settings off"
  argv=$(PATH="$FAKEBIN_DIR:$PATH" "$nm/claude-lean" --setting-sources=user -p)
  assert_contains "$argv" '--strict-mcp-config' "neutralized agent: MCP servers must be off"
  assert_not_contains "$argv" 'project,local' \
    "a setting source from no-mistakes keeps project instructions out, so it must win"
  jq -e '.skillOverrides.dataviz == "off" and (.permissions.deny | index("Artifact") != null)' \
    "$(arg_after "$argv" --settings)" >/dev/null || fail "neutralized agent: unused skills must be off"

  # shellcheck disable=SC2016  # expanded by the inner shell
  wt_db=$(env -u NM_HOME HOME="$USER_HOME" bash -c '. "$1/bin/fm-nm-run-lib.sh"; fm_nm_state_db "$2"' \
    _ "$ROOT" "$WT_DIR")
  assert_equals "$nm/state.sqlite" "$wt_db" "host reads must follow the worktree's gate into the lean home"

  rm "$HOME_DIR/config/claude-lean"
  fm_test_spawn_brief "$HOME_DIR" pipe-b2
  out=$(run_case_spawn pipe-b2 "$PROJ_DIR" --scout)
  expect_code 0 $? "spawn after switching off should succeed: $out"
  assert_equals "$USER_HOME/.no-mistakes/repos/abc.git" "$(gate_url)" \
    "switching off must move the gate back"
  pass "the lean pipeline home holds its own config and the gate follows the switch both ways"
}

test_pipeline_refusals() {
  local out
  make_case refuse refuse-a1
  : > "$HOME_DIR/config/claude-lean"
  printf 'agent_path_override:\n  claude: /x\n' >> "$USER_HOME/.no-mistakes/config.yaml"
  if out=$(run_case_spawn refuse-a1 "$PROJ_DIR" --mode no-mistakes --yolo off); then
    fail "a conflicting claude override must refuse the lean spawn"
  fi
  assert_contains "$out" 'agent_path_override' "the refusal must name the conflict"

  make_case initfail initfail-a1
  : > "$HOME_DIR/config/claude-lean"
  printf '#!/bin/sh\nexit 1\n' > "$FAKEBIN_DIR/no-mistakes"
  if out=$(run_case_spawn initfail-a1 "$PROJ_DIR" --mode no-mistakes --yolo off); then
    fail "a failed pipeline init must refuse the lean spawn"
  fi
  assert_equals "$USER_HOME/.no-mistakes/repos/abc.git" "$(gate_url)" \
    "a failed init must leave the gate where it was"
  pass "a lean spawn refuses rather than launching against a half-set-up pipeline"
}

test_main_launcher() {
  local argv
  make_case main main-a1
  install_claude_probe "$FAKEBIN_DIR"
  run_launcher() {
    env -u CLAUDE_CONFIG_DIR -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u NM_HOME \
      HOME="$USER_HOME" FM_HOME="$HOME_DIR" PATH="$FAKEBIN_DIR:$PATH" \
      "$ROOT/bin/fm-claude-lean.sh" --model sonnet "hello there"
  }
  argv=$(run_launcher) || fail "the launcher failed without the switch"
  assert_equals "$(printf -- '--model\nsonnet\nhello there\nNM_HOME=unset')" "$argv" \
    "without the switch the launcher must be plain claude"
  : > "$HOME_DIR/config/claude-lean"
  argv=$(run_launcher) || fail "the launcher failed with the switch"
  assert_contains "$argv" '--strict-mcp-config' "lean main: MCP servers must be off"
  assert_equals 'project,local' "$(arg_after "$argv" --setting-sources)" "lean main: user settings off"
  assert_contains "$argv" "$(printf -- '--model\nsonnet\nhello there')" "the caller's arguments must pass"
  pass "bin/fm-claude-lean.sh starts the main session lean only when switched on"
}

test_switch_off_is_unchanged
test_ship_and_scout_are_lean
test_secondmate_is_lean
test_window_is_carried
test_worker_compact_rules
test_pipeline_home
test_pipeline_refusals
test_main_launcher
