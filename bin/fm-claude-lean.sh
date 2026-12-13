#!/usr/bin/env bash
# Start this home's main Claude session, lean when config/claude-lean is present
# (bin/fm-claude-lean-lib.sh owns the shape) and plain `claude` when it is not.
# Usage: bin/fm-claude-lean.sh [claude args...]
set -eu

FM_ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
FM_HOME=${FM_HOME:-$FM_ROOT}
# Claude loads project settings and hooks only from the exact project root.
cd "$FM_ROOT"

[ -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/claude-lean" ] || exec claude "$@"

# shellcheck source=bin/fm-claude-lean-lib.sh
. "$FM_ROOT/bin/fm-claude-lean-lib.sh"
cfg=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
state=${FM_STATE_OVERRIDE:-$FM_HOME/state}
mkdir -p "$state"
flags=$(fm_claude_lean_flags "$cfg" "$state")
FM_CLAUDE_LEAN_WINDOW=$(fm_claude_window_setting "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/claude-lean")
fm_claude_lean_settings "$cfg" '{}' "$state/claude-lean.settings.json"
# $flags is shell-quoted by the library.
eval "exec claude $flags--settings \"\$state/claude-lean.settings.json\" \"\$@\""
