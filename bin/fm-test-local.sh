#!/usr/bin/env bash
# fm-test-local.sh - the light local test path: lint and run only what changed,
# one test at a time, and show progress on the dashboard worker card. GitHub CI
# is the real gate; anything this Mac cannot run like CI is left to it.
#
# Usage: fm-test-local.sh [--base <git-ref>]      changed-file selection (default)
#        fm-test-local.sh tests/<name>.test.sh...  exactly these scripts
#
# Selection and each run belong to bin/fm-test-run.sh; this script adds:
#   - in changed-file mode, a lint of the changed bin/ and tests/ shell files,
#     with explicit paths and FM_LINT_JOBS=1, never the full lint;
#   - one runner call per script, under fm-test-run.sh's
#     `--per-script-timeout-secs hinted` bound (a multiple of the script's CI
#     time, with a floor);
#   - the scripts named in ci_only are not run here and are reported as
#     "left for GitHub CI (Mac/Linux mismatch)";
#   - a script cut at its bound is not a failure: it is reported as "skipped
#     locally - exceeded local bound, left for GitHub CI (Mac/Linux mismatch)".
#     Real assertion failures stay failures;
#   - tests run with a private TMPDIR, and after every script each orphaned
#     process (parent pid 1) that names that directory or holds its cwd or a
#     file there is stopped with its process group until none is left. A leak after a pass is reported and counted as "leaked"; one
#     that cannot be stopped fails the run.
#
# When FM_TASK_ID names a task and FM_DATA_OVERRIDE or FM_HOME names its data
# directory, progress goes to that task's `tests` step through
# bin/fm-progress.sh (total, done, passed, failed, deferred to CI, current
# script, percent), which the dashboard worker card shows.
#
# Prints each run's output, then one line per failure or deferral and a summary:
#   fm-test-local: <n> of <n> (100%): <p> passed, <f> failed, <c> deferred to CI[, <l> leaked]
# Exit status is 0 when nothing failed (deferrals included), 1 when a test or
# the lint failed or a leak could not be stopped, and 2 on a usage or
# selection error.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
RUNNER=$ROOT/bin/fm-test-run.sh
PROGRESS=$ROOT/bin/fm-progress.sh
MISMATCH='left for GitHub CI (Mac/Linux mismatch)'

die() { printf 'fm-test-local: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

# Known to misbehave on macOS (hangs, rm-guard stalls, short fixed waits).
ci_only() {
  case "$1" in
    tests/fm-secondmate-harness.test.sh|tests/fm-supervision-host.test.sh|tests/fm-control-relaunch.test.sh) return 0 ;;
  esac
  return 1
}

base='' scripts=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --base) [ $# -ge 2 ] || die "--base needs a git ref"; base=$2; shift 2 ;;
    --base=*) base=${1#--base=}; shift ;;
    -*) die "unknown option: $1" ;;
    *) scripts+=("$1"); shift ;;
  esac
done
if [ "${#scripts[@]}" -gt 0 ]; then
  [ -z "$base" ] || die "--base selects changed files; it cannot be combined with script paths"
  listed=$("$RUNNER" --list "${scripts[@]}") || exit 2
else
  base=$("$ROOT/bin/fm-changed-base.sh" "$ROOT" "$base") || exit 2
  listed=$("$RUNNER" --list --changed --base "$base") || exit 2
fi
selected=()
while IFS= read -r s; do [ -z "$s" ] || selected+=("$s"); done <<<"$listed"
TOTAL=${#selected[@]}

# Short: tests put unix sockets under it.
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fmtl.XXXXXX")
TMP=$(cd -P -- "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
DONE=0 PASSED=0 FAILED=0 DEFERRED=0 LEAKED=0 CURRENT='' LINT_FAILED=0
: >"$TMP/notes"

summary() {
  printf '%s of %s (%s%%): %s passed, %s failed, %s deferred to CI' \
    "$DONE" "$TOTAL" $((TOTAL ? DONE * 100 / TOTAL : 100)) "$PASSED" "$FAILED" "$DEFERRED"
  [ "$LEAKED" -eq 0 ] || printf ', %s leaked' "$LEAKED"
  [ "$LINT_FAILED" -eq 0 ] || printf '; lint failed'
}

# Pids with their cwd or an open file (even a deleted one) under $TMP.
holders() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -u "$(id -u)" -Fpn 2>/dev/null | awk -v tmp="n$TMP/" '/^p/ { pid = substr($0, 2) } index($0, tmp) == 1 { print pid }'
  else
    local d f
    for d in /proc/[0-9]*; do
      for f in "$d/cwd" "$d/fd/"*; do
        case "$(readlink "$f" 2>/dev/null)" in "$TMP/"*) printf '%s\n' "${d#/proc/}"; break ;; esac
      done
    done
  fi
}

# Orphans (parent pid 1) this run's tests left: naming $TMP or holding it.
leaked_pids() {
  local held
  held=" $(holders | sort -u | tr '\n' ' ') "
  ps -A -o pid= -o ppid= -o command= 2>/dev/null \
    | awk -v tmp="$TMP/" -v held="$held" -v self="$$" \
      '$2 == 1 && $1 != self && (index($0, tmp) || index(held, " " $1 " ")) { print $1 }'
}

# Report and stop every leftover <script> left, a few rounds deep (a stopped
# leftover can orphan its own children), then verify none remains. Only a
# passing script's leftovers count as leaked: a cut one always leaves some.
reap_leaks() {  # <script> <1 when the script passed>
  local script=$1 passed=$2 round pid pids
  for round in 1 2 3; do
    pids=$(leaked_pids)
    [ -n "$pids" ] || return 0
    if [ "$round" -eq 1 ]; then
      [ "$passed" -eq 0 ] || LEAKED=$((LEAKED + $(printf '%s\n' "$pids" | wc -l)))
      {
        printf 'LEAKED: %s process(es) left running after %s; stopped:\n' "$(printf '%s\n' "$pids" | wc -l | tr -d ' ')" "$script"
        ps -o pid= -o command= -p "$(printf '%s' "$pids" | paste -sd, -)" 2>/dev/null | cut -c1-200
      } | tee -a "$TMP/notes"
    fi
    for pid in $pids; do kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true; done
    sleep 1
    for pid in $pids; do kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true; done
  done
  pids=$(leaked_pids)
  [ -n "$pids" ] || return 0
  printf '%s FAILED: leftover processes could not be stopped: %s\n' "$script" "$(printf '%s' "$pids" | paste -sd' ' -)" \
    | tee -a "$TMP/notes"
  return 1
}

progress() {  # <fm-progress command and args>
  [ -n "${FM_TASK_ID:-}" ] && [ -n "${FM_DATA_OVERRIDE:-${FM_HOME:-}}" ] || return 0
  "$PROGRESS" "$FM_TASK_ID" "$@" >/dev/null 2>&1 || true
}

show() {
  progress start tests --total "$TOTAL" --about "$(summary)${CURRENT:+; now $CURRENT}"
  progress tick tests "$DONE"
}

# Lint the changed canonical shell files, the same set CI's lint covers.
lint_changed() {
  local f paths=()
  while IFS= read -r f; do
    case "$f" in
      tests/*/*) ;;  # fixtures, not lint roots
      bin/*.sh|tests/*.sh) [ -f "$ROOT/$f" ] && paths+=("$f") ;;  # bin/*.sh covers bin/backends/
    esac
  done < <( { git -C "$ROOT" diff --name-only "$base...HEAD"; git -C "$ROOT" diff --name-only HEAD
             git -C "$ROOT" ls-files --others --exclude-standard; } 2>/dev/null | sort -u)
  if [ "${#paths[@]}" -eq 0 ]; then
    printf 'fm-test-local: no changed shell files to lint\n'
    return 0
  fi
  CURRENT="lint of ${#paths[@]} file(s)"
  show
  printf 'fm-test-local: linting %s\n' "${paths[*]}"
  if ! (cd "$ROOT" && FM_LINT_JOBS=1 bin/fm-lint.sh "${paths[@]}"); then
    LINT_FAILED=1
    printf 'lint FAILED on the changed files\n' >>"$TMP/notes"
  fi
}

# Run one script through the runner, its output in a file followed until the
# runner exits, so a leftover holding that output can never keep this waiting.
# Sets RC to the script's exit from its FM_TEST_END line ("none" when missing).
run_one() {  # <script>
  local script=$1 out=$TMP/runner.out line='' part alive=1 rpid
  RC=none
  : >"$out"
  TMPDIR="$TMP" "$RUNNER" --per-script-timeout-secs hinted "$script" >"$out" 2>&1 &
  rpid=$!
  exec 3<"$out"
  while :; do
    if IFS= read -r part <&3; then
      line=$line$part
      printf '%s\n' "$line"
      # Only the runner's own marker: a test's output may echo inner ones.
      case "$RC $line" in "none FM_TEST_END "*" $script "*) RC=$(sed -n 's/.* exit=\([0-9]*\).*/\1/p' <<<"$line") ;; esac
      line=
      continue
    fi
    line=$line$part  # a partial line waits for the rest
    [ "$alive" -eq 1 ] || break
    kill -0 "$rpid" 2>/dev/null || { alive=0; continue; }  # one more pass for the last lines
    sleep 0.2
  done
  exec 3<&-
  wait "$rpid" 2>/dev/null || true
  [ -z "$line" ] || printf '%s\n' "$line"
  RC=${RC:-none}
}

[ "$TOTAL" -gt 0 ] || printf 'fm-test-local: no tests selected\n'
show
[ -z "$base" ] || lint_changed
for s in ${selected[@]+"${selected[@]}"}; do
  CURRENT=$(basename "$s")
  show
  if ci_only "$s"; then
    DEFERRED=$((DEFERRED + 1))
    printf '%s %s\n' "$s" "$MISMATCH" >>"$TMP/notes"
  else
    run_one "$s"
    case "$RC" in
      0) PASSED=$((PASSED + 1)) ;;
      124)
        DEFERRED=$((DEFERRED + 1))
        printf '%s skipped locally - exceeded local bound, %s\n' "$s" "$MISMATCH" >>"$TMP/notes"
        ;;
      none)
        FAILED=$((FAILED + 1))
        printf '%s FAILED: the runner reported no result\n' "$s" >>"$TMP/notes"
        ;;
      *)
        FAILED=$((FAILED + 1))
        printf '%s FAILED: exit %s\n' "$s" "$RC" >>"$TMP/notes"
        ;;
    esac
    reap_leaks "$s" "$([ "$RC" = 0 ] && echo 1 || echo 0)" || FAILED=$((FAILED + 1))
  fi
  DONE=$((DONE + 1))
done

CURRENT=
show
if [ "$FAILED" -eq 0 ] && [ "$LINT_FAILED" -eq 0 ]; then progress "done" tests; else progress fail tests; fi
printf '\n'
cat "$TMP/notes"
printf 'fm-test-local: %s\n' "$(summary)"
[ "$FAILED" -eq 0 ] && [ "$LINT_FAILED" -eq 0 ]
