#!/usr/bin/env bash
# Lean Claude launches, opted into by config/claude-lean (docs/configuration.md
# "Lean Claude launches"). This file owns what "lean" means:
#   - no MCP servers, including the built-in Chrome one, and no user setting
#     source, so no user hooks, plugins, agents, or skills;
#   - the user's other settings, their CLAUDE.md, and the few user skills
#     Firstmate uses are handed back explicitly;
#   - built-in skills Firstmate does not use are switched off, and so is the
#     Artifact tool, which Claude loads in full once MCP servers are off;
#   - this home's pipeline runs use a separate no-mistakes home whose claude
#     is lean, so the shared ~/.no-mistakes is never edited.
# FM_CLAUDE_LEAN_ROOT (default ~/.firstmate-lean) holds the pipeline home.
# FM_CLAUDE_LEAN_WINDOW, when a caller sets it, is the auto-compaction window
# the generated settings force; otherwise the user's own windows apply.

# User skills handed back, and built-in skills switched off.
FM_CLAUDE_LEAN_USER_SKILLS='no-mistakes lavish chrome-devtools-axi'
FM_CLAUDE_LEAN_OFF_SKILLS='design design-sync dataviz update-config debug code-review simplify batch fewer-permission-prompts doctor claude-approvals loop schedule eval-builder claude-api run run-skill-generator plugin-authoring artifact-design artifact-diagramming artifact-capabilities keybindings-help ship ship-local steward claude-in-chrome computer-use init security-review'

# The window=<tokens> line of a turbo config file, or nothing.
fm_claude_window_setting() {  # <config-file>
  [ ! -f "$1" ] || sed -n 's/^window=\([1-9][0-9]*\)$/\1/p' "$1" | tail -n 1
}

fm_claude_lean_root() {
  printf '%s\n' "${FM_CLAUDE_LEAN_ROOT:-${HOME:-}/.firstmate-lean}"
}

fm_claude_lean_nm_home() {
  printf '%s/no-mistakes\n' "$(fm_claude_lean_root)"
}

fm_claude_lean_quote() {
  local q="'\\''"
  printf "'%s'" "${1//\'/$q}"
}

# The MCP and setting-source flags, plus the user's CLAUDE.md, which the
# dropped user source would otherwise take with it (its @imports are not
# expanded).
fm_claude_lean_base_flags() {  # <claude-config-dir>
  printf -- '--strict-mcp-config --no-chrome --setting-sources project,local '
  [ ! -f "$1/CLAUDE.md" ] ||
    printf -- '--append-system-prompt-file %s ' "$(fm_claude_lean_quote "$1/CLAUDE.md")"
}

# Every flag but --settings, which Claude takes only once. The kit directory
# carries the handed-back user skills through --add-dir. It lives in the home's
# state because Claude parks an interactive session on a question for an added
# directory outside a trusted repository, and the home is already trusted.
# Follow these flags with another option: --add-dir would swallow a positional
# prompt.
fm_claude_lean_flags() {  # <claude-config-dir> <state-dir>
  local cfg=$1 kit skill
  kit="$2/claude-lean-kit$(printf '%s' "$cfg" | tr -c 'A-Za-z0-9' '-')"
  mkdir -p "$kit/.claude/skills" || return 1
  for skill in $FM_CLAUDE_LEAN_USER_SKILLS; do
    [ -d "$cfg/skills/$skill" ] || continue
    [ "$(readlink "$kit/.claude/skills/$skill")" = "$cfg/skills/$skill" ] ||
      ln -sfn "$cfg/skills/$skill" "$kit/.claude/skills/$skill" || return 1
  done
  fm_claude_lean_base_flags "$cfg"
  printf -- '--add-dir %s ' "$(fm_claude_lean_quote "$kit")"
}

# Write <out>: the user's settings without plugins or hooks, except Herdr's
# session reporter (Herdr relaunch reads what it reports), then <base-json>,
# then the unused built-in skills off and the Artifact tool denied. The
# auto-compaction windows in ~/.claude/settings.json are carried even when
# <claude-config-dir> is another account's. Private
# because user settings may hold env secrets. <base-json> may be the contents of
# <out> itself.
fm_claude_lean_settings() {  # <claude-config-dir> <base-json> <out>
  local user='{}' own='{}' merged
  [ ! -f "$1/settings.json" ] || user=$(cat "$1/settings.json") || return 1
  [ "$1" = "${HOME:-}/.claude" ] || [ ! -f "${HOME:-}/.claude/settings.json" ] ||
    own=$(cat "$HOME/.claude/settings.json") || return 1
  merged=$(printf '%s\n%s\n%s\n' "$user" "$2" "$own" | jq -s --arg off "$FM_CLAUDE_LEAN_OFF_SKILLS" \
    --arg window "${FM_CLAUDE_LEAN_WINDOW:-}" '
    .[2] as $own |
    ([.[0].hooks.SessionStart[]?
      | .hooks |= map(select(.command | test("herdr-agent-state")))
      | select(.hooks != [])]) as $herdr
    | (.[0] | del(.hooks, .enabledPlugins, .extraKnownMarketplaces)
       | if $herdr == [] then . else .hooks.SessionStart = $herdr end) * .[1]
    | .skillOverrides += ($off | split(" ") | map({(.): "off"}) | add)
    | .permissions.deny += ["Artifact"]
    | (if $own.autoCompactWindow then .autoCompactWindow = $own.autoCompactWindow else . end)
    | reduce ($own.modelSettings // {} | to_entries[] | select(.value.autoCompactWindow)) as $m
        (.; .modelSettings[$m.key].autoCompactWindow = $m.value.autoCompactWindow)
    | if $window == "" then . else .env.CLAUDE_CODE_AUTO_COMPACT_WINDOW = $window end') || {
    echo "error: config/claude-lean could not merge $1/settings.json into this launch's settings; fix that file" >&2
    return 1
  }
  (umask 077 && printf '%s\n' "$merged" >"$3.tmp.$$") && mv -f "$3.tmp.$$" "$3"
}

# Write <out>: overrides for a pipeline agent that must keep the user setting
# source, switching its plugins, user skills, and the lean off list off.
fm_claude_lean_overrides() {  # <claude-config-dir> <out>
  local user='{}' skills
  [ ! -f "$1/settings.json" ] || user=$(cat "$1/settings.json") || return 1
  skills=$(for skill in "$1"/skills/*/; do [ ! -d "$skill" ] || basename "$skill"; done)
  printf '%s\n' "$user" | jq --arg off "$FM_CLAUDE_LEAN_OFF_SKILLS $skills" '{
    enabledPlugins: ((.enabledPlugins // {}) | map_values(false)),
    skillOverrides: ($off | [splits("\\s+") | select(. != "") | {(.): "off"}] | add),
    permissions: {deny: ["Artifact"]}}' >"$2.tmp.$$" && mv -f "$2.tmp.$$" "$2"
}

# (Re)write the lean pipeline home: the shared config.yaml plus a claude
# launcher. A launcher, not agent_args_override: naming --setting-sources there
# makes no-mistakes refuse every repository with disable_project_settings.
fm_claude_lean_nm_prepare() {
  local nm shared cfg=$HOME/.claude flags
  nm=$(fm_claude_lean_nm_home)
  shared=${NM_HOME:-$HOME/.no-mistakes}
  [ "$shared" != "$nm" ] || shared=$HOME/.no-mistakes
  if [ -f "$shared/config.yaml" ] && grep -q '^agent_path_override:' "$shared/config.yaml"; then
    echo "error: config/claude-lean cannot add its claude launcher because $shared/config.yaml already sets agent_path_override" >&2
    return 1
  fi
  mkdir -p "$nm" || return 1
  fm_claude_lean_settings "$cfg" '{}' "$nm/claude-settings.json" || return 1
  fm_claude_lean_overrides "$cfg" "$nm/claude-overrides.json" || return 1
  flags="$(fm_claude_lean_base_flags "$cfg")--settings $(fm_claude_lean_quote "$nm/claude-settings.json")"
  cat >"$nm/claude-lean" <<SH || return 1
#!/bin/sh
# Generated by Firstmate (bin/fm-claude-lean-lib.sh); do not edit.
# A --setting-sources from no-mistakes keeps project instructions out; keep it.
for arg in "\$@"; do
  case \$arg in --setting-sources | --setting-sources=*) exec claude --strict-mcp-config --no-chrome --settings $(fm_claude_lean_quote "$nm/claude-overrides.json") "\$@" ;; esac
done
exec claude $flags "\$@"
SH
  chmod +x "$nm/claude-lean" || return 1
  {
    [ ! -f "$shared/config.yaml" ] || cat "$shared/config.yaml"
    printf '\nagent_path_override:\n  claude: %s\n' "$nm/claude-lean"
  } >"$nm/config.yaml.tmp.$$" && mv -f "$nm/config.yaml.tmp.$$" "$nm/config.yaml"
}

# Point an already-gated project at the no-mistakes home the switch selects.
# A project never gated, or one already in the right home, is left alone.
# The remote's URL is rewritten rather than removed so its tracking refs, which
# the landed-work checks read, survive.
fm_claude_lean_gate() {  # <project-dir> <0|1 lean>
  local proj=$1 lean=$2 url nm in_lean=0 target out
  if [ "$lean" = 1 ]; then
    fm_claude_lean_nm_prepare || return 1
  fi
  url=$(git -C "$proj" remote get-url no-mistakes 2>/dev/null) || return 0
  nm=$(fm_claude_lean_nm_home)
  case "$url" in "$nm/repos/"*) in_lean=1 ;; esac
  [ "$lean" != "$in_lean" ] || return 0
  target=${NM_HOME:-$HOME/.no-mistakes}
  [ "$target" != "$nm" ] || target=$HOME/.no-mistakes
  [ "$lean" != 1 ] || target=$nm
  git -C "$proj" remote set-url no-mistakes "$target/repos/${url##*/}" || return 1
  out=$(cd "$proj" && NM_HOME=$target no-mistakes init --skip-user-skill 2>&1) || {
    git -C "$proj" remote set-url no-mistakes "$url"
    printf 'error: no-mistakes init failed for %s in %s:\n%s\n' "$proj" "$target" "$out" >&2
    return 1
  }
}
