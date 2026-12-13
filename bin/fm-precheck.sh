#!/usr/bin/env bash
# Fast project checks a no-mistakes worker runs before handing work to the
# pipeline (config/scripted-checks, docs/configuration.md "Scripted checks").
#
# Usage: fm-precheck.sh [--base <branch>]
#
# Run inside the project worktree. Requires a clean tree that contains the
# current base (origin's copy when there is an origin; default: its default
# branch), then runs the project's .fm-precheck commands, stopping at the first
# failure. A pass is recorded by git tree hash in the worktree's git dir, so the
# same tree is not checked twice.
# Exit: 0 passed or skipped, 1 failed, 2 usage.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() { sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
fail() { printf 'precheck: FAIL - %s\n' "$*"; exit 1; }

BASE=
case "$#:${1:-}" in
  0:) ;;
  1:-h|1:--help) usage; exit 0 ;;
  2:--base) BASE=$2 ;;
  *) usage >&2; exit 2 ;;
esac

# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || fail "not inside a git worktree"
[ -z "$(git -C "$ROOT" status --porcelain)" ] || fail "uncommitted changes; commit them first"

[ -n "$BASE" ] || BASE=$(default_branch "$ROOT") || fail "cannot tell the default branch; pass --base <branch>"
BASE_REF=$BASE
if git -C "$ROOT" remote get-url origin >/dev/null 2>&1; then
  git -C "$ROOT" fetch -q origin "$BASE" >/dev/null 2>&1 || fail "cannot fetch $BASE from origin"
  BASE_REF=FETCH_HEAD
fi
git -C "$ROOT" merge-base --is-ancestor "$BASE_REF" HEAD 2>/dev/null \
  || fail "branch does not contain the current $BASE; rebase onto it first"

CONF="$ROOT/.fm-precheck"
if ! grep -qv '^[[:space:]]*\(#\|$\)' "$CONF" 2>/dev/null; then
  echo "precheck: SKIP - no checks declared in .fm-precheck (branch contains $BASE)"
  exit 0
fi

TREE=$(git -C "$ROOT" rev-parse 'HEAD^{tree}') || fail "cannot read the HEAD tree"
OUT="$(git -C "$ROOT" rev-parse --absolute-git-dir)/fm-precheck"
LOG="$OUT/$TREE.log"
if [ -e "$OUT/$TREE.pass" ]; then
  echo "precheck: PASS - skipped, this tree already passed; log: $LOG"
  exit 0
fi
{ mkdir -p "$OUT" && : > "$LOG"; } || fail "cannot write $LOG"

count=0
while IFS= read -r cmd || [ -n "$cmd" ]; do
  case "${cmd#"${cmd%%[![:space:]]*}"}" in ''|'#'*) continue ;; esac
  printf '$ %s\n' "$cmd" >> "$LOG"
  ( cd "$ROOT" && bash -c "$cmd" ) </dev/null >> "$LOG" 2>&1 || {
    rc=$?
    fail "exit $rc from: $cmd (log: $LOG)"
  }
  count=$((count + 1))
done < "$CONF"

# A pass belongs to HEAD's tree only if the checks left that tree alone.
[ -z "$(git -C "$ROOT" status --porcelain)" ] \
  || fail "the checks changed the worktree; commit or ignore what they wrote (log: $LOG)"
: > "$OUT/$TREE.pass"
echo "precheck: PASS - $count command(s); log: $LOG"
