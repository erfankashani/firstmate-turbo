#!/usr/bin/env bash
# fm-progress.sh - record a task's script steps (tests, builds, lab runs,
# background scripts) so the live board can show them. Not for agent reasoning.
#
# Usage: fm-progress.sh <task-id> plan <step>...
#        fm-progress.sh <task-id> start <step> [--about <text>] [--total N]
#        fm-progress.sh <task-id> tick <step> <done>
#        fm-progress.sh <task-id> done <step>
#        fm-progress.sh <task-id> fail <step>
#
# Writes data/<task-id>/progress under FM_DATA_OVERRIDE or $FM_HOME/data, one
# line per step, rewritten in place:
#   <pending|running|done|fail> <step> [<done>/<total>] [<about>]
# <step> is one word. plan adds missing steps as pending; the other commands add
# a step they do not find.
set -eu

die() { echo "fm-progress: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
number() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
step_name() { case "$1" in ''|*[[:space:]]*) die "step name must be one word: '$1'" ;; esac; }

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
[ $# -ge 3 ] || die "usage: fm-progress.sh <task-id> <plan|start|tick|done|fail> <step> ..."
task=$1 cmd=$2
shift 2
case "$task" in */*|.*) die "bad task id: '$task'" ;; esac
data=${FM_DATA_OVERRIDE:-${FM_HOME:+$FM_HOME/data}}
[ -n "$data" ] || die "set FM_HOME or FM_DATA_OVERRIDE"

about='' total='' count=''
case "$cmd" in
  plan) for s in "$@"; do step_name "$s"; done ;;
  start|tick|done|fail)
    step=$1
    shift
    step_name "$step"
    if [ "$cmd" = tick ]; then
      { [ $# -eq 1 ] && number "$1"; } || die "usage: tick <step> <done>"
      count=$((10#$1))
    elif [ "$cmd" = start ]; then
      while [ $# -gt 0 ]; do
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --about) about=$(printf '%s' "$2" | tr '\n\r\t' '   ') ;;
          --total) number "$2" && total=$((10#$2)) && [ "$total" -gt 0 ] || die "--total needs a positive number" ;;
          *) die "unknown option: $1" ;;
        esac
        shift 2
      done
    else
      [ $# -eq 0 ] || die "$cmd takes only a step name"
    fi
    ;;
  *) die "unknown command: $cmd" ;;
esac

file=$data/$task/progress
mkdir -p "$data/$task"

# Parallel background scripts may report at once, so writers take turns.
lock=$file.lock
tries=0
until mkdir "$lock" 2>/dev/null; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || die "locked: remove $lock if no other writer is running"
  sleep 0.1
done
tmp=$file.tmp.$$
trap 'rm -f "$tmp"; rmdir "$lock"' EXIT

# Print one step's line with the requested change applied.
# $1=state $2=name $3=rest ([done/total] [about])
change() {
  local state=$1 name=$2 rest=$3 have='' text done_n=0 of=''
  text=$rest
  case "${rest%% *}" in
    [0-9]*/[0-9]*)
      have=${rest%% *}
      text=${rest#"$have"}
      text=${text# }
      done_n=${have%/*}
      of=${have#*/}
      ;;
  esac
  case "$cmd" in
    start)
      state=running
      [ -z "$about" ] || text=$about
      [ -z "$total" ] || { of=$total; done_n=0; }
      ;;
    tick)
      [ -n "$of" ] || die "'$name' has no total; start it with --total N"
      state=running
      done_n=$count
      [ "$done_n" -le "$of" ] || done_n=$of
      ;;
    done) state="done"; done_n=$of ;;
    fail) state=fail ;;
  esac
  printf '%s %s%s%s\n' "$state" "$name" "${of:+ $done_n/$of}" "${text:+ $text}"
}

found=0
: > "$tmp"
if [ -f "$file" ]; then
  while read -r state name rest; do
    if [ "$cmd" != plan ] && [ "$name" = "$step" ]; then
      change "$state" "$name" "$rest" >> "$tmp"
      found=1
    else
      printf '%s %s%s\n' "$state" "$name" "${rest:+ $rest}" >> "$tmp"
    fi
  done < "$file"
fi
if [ "$cmd" = plan ]; then
  for s in "$@"; do
    awk -v s="$s" '$2 == s { found = 1 } END { exit !found }' "$tmp" || printf 'pending %s\n' "$s" >> "$tmp"
  done
elif [ "$found" -eq 0 ]; then
  change pending "$step" '' >> "$tmp"
fi
mv "$tmp" "$file"
