# shellcheck shell=bash
# Read side of the warm window (bin/fm-warm.sh owns the record and lifecycle).
# Requires fm_meta_get (bin/fm-backend.sh).

# Prints the phase of state/<id>.warm: window, noting, ended, or failed.
# A record from an earlier session (any relaunch mints a new spawn_gen) reads
# as no record.
fm_warm_phase() {  # <state-dir> <task-id>
  local rec="$1/$2.warm"
  [ -f "$rec" ] || return 0
  [ "$(fm_meta_get "$rec" gen)" = "$(fm_meta_get "$1/$2.meta" spawn_gen)" ] || return 0
  fm_meta_get "$rec" phase
}

# True while the warm window is closing or has closed this task's session, so
# its quiet or stopped pane is expected.
fm_warm_quiet() {  # <state-dir> <task-id>
  case "$(fm_warm_phase "$1" "$2")" in noting|ended) return 0 ;; esac
  return 1
}

# True when every file is the bare turn-end of a warm-quiet task.
fm_warm_turnends_only() {  # <state-dir> <file>...
  local state=$1 f base
  shift
  [ "$#" -gt 0 ] || return 1
  for f in "$@"; do
    base=${f##*/}
    case "$base" in *.turn-ended) ;; *) return 1 ;; esac
    fm_warm_quiet "$state" "${base%.turn-ended}" || return 1
  done
}
