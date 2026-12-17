#!/usr/bin/env bash
# Start this home's main Antigravity session, applying config/agy-permission-mode
# and config/agy-lean when present.
# Usage: bin/fm-agy-lean.sh [agy args...]
set -eu

FM_ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=bin/fm-win-env.sh
[ ! -f "$FM_ROOT/bin/fm-win-env.sh" ] || . "$FM_ROOT/bin/fm-win-env.sh"
FM_HOME=${FM_HOME:-$FM_ROOT}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
cd "$FM_ROOT"

args=()
if [ -f "$CONFIG/agy-permission-mode" ]; then
  mode=$(tr -d '[:space:]' <"$CONFIG/agy-permission-mode" || true)
  case "$mode" in
    auto|accept-edits|plan) args+=(--mode "$mode") ;;
    bypass) args+=(--dangerously-skip-permissions) ;;
  esac
fi

if [ -f "$CONFIG/agy-lean" ]; then
  win=$(sed -n 's/^[[:space:]]*window[[:space:]]*=[[:space:]]*\([0-9A-Za-z]*\).*/\1/p' "$CONFIG/agy-lean" | tail -n 1 || true)
  [ -z "$win" ] || export AGY_CLI_AUTO_COMPACT_OVERRIDE="$win"
fi

exec agy "${args[@]}" "$@"
