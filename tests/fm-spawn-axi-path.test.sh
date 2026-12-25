#!/usr/bin/env bash
# tests/fm-spawn-axi-path.test.sh - a spawned worker must resolve the axi tools
# the spawning first mate resolves, even when the worker pane's PATH lacks them.
# Drives the real spawn, then executes the emitted launch in a synthetic pane.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-axi-path)

# run_case <name> <allowlist: 0|1> [spawn-flags...]; prints what the agent resolves.
run_case() {
  local name=$1 allow=$2 case_dir home proj wt fakebin axi_bin launchlog panelog out launch preamble
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"; proj="$case_dir/project"; wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"; panelog="$case_dir/pane.log"
  axi_bin="$case_dir/axi-bin"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$axi_bin"
  printf '#!/bin/sh\nexit 0\n' > "$axi_bin/tasks-axi"
  chmod +x "$axi_bin/tasks-axi"
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$name"
  [ "$allow" = 0 ] || : > "$home/config/launch-env-allowlist"
  : > "$launchlog"; : > "$panelog"
  # The first mate resolves tasks-axi; the worker pane below does not.
  out=$(PATH="$axi_bin:$PATH" FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="$panelog" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$name" "$proj" --mode no-mistakes --yolo off) \
    || fail "$name: spawn failed: $out"
  cat > "$fakebin/codex" <<'SH'
#!/bin/sh
command -v tasks-axi || echo unresolved
SH
  chmod +x "$fakebin/codex"
  launch=$(cat "$launchlog")
  preamble=$(grep '^export ' "$panelog")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:/usr/bin:/bin" TERM=xterm TMUX=synthetic-pane \
    /bin/sh -c "$preamble
$launch"
}

test_pane_without_axi_dir() {
  local name seen
  for name in open filtered; do
    seen=$(run_case "axi-$name" "$([ "$name" = open ] && echo 0 || echo 1)") \
      || fail "$name: launch failed"
    assert_equals "$TMP_ROOT/axi-$name/axi-bin/tasks-axi" "$seen" \
      "$name: a worker launched from a first mate that resolves tasks-axi must resolve it too"
  done
  pass "workers resolve the spawner's tasks-axi with and without launch-env-allowlist"
}

test_pane_without_axi_dir
