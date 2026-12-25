#!/usr/bin/env bash
# Single owner of the ref every changed-files tool diffs against (fm-lint
# --changed, fm-test-run --changed, fm-test-local, fm-test-linux).
#
# Usage: fm-changed-base.sh <repo-dir> [<explicit-ref>]
#
# Prints the ref. Precedence:
#   1. <explicit-ref> (a caller's --base), unchanged.
#   2. In GitHub Actions, the pull request's own target: origin/$GITHUB_BASE_REF.
#      A missing ref is an error, never a silent fall back to a mainline.
#   3. The repository's default branch: the origin/HEAD record.
#   4. Last resort: origin/main, then main.
# Exits 2 with a message on stderr when no ref can be resolved.
set -u

die() { printf 'fm-changed-base.sh: %s\n' "$*" >&2; exit 2; }

[ $# -ge 1 ] || die "usage: fm-changed-base.sh <repo-dir> [<explicit-ref>]"
explicit=${2:-}
cd "$1" 2>/dev/null || die "not a directory: $1"

resolves() { git rev-parse --verify -q "$1" >/dev/null 2>&1; }

if [ -n "$explicit" ]; then
  printf '%s\n' "$explicit"
  exit 0
fi

if [ "${GITHUB_ACTIONS:-}" = true ] && [ -n "${GITHUB_BASE_REF:-}" ]; then
  resolves "origin/$GITHUB_BASE_REF" \
    || die "the pull request target origin/$GITHUB_BASE_REF is not fetched; refusing to guess another base"
  printf 'origin/%s\n' "$GITHUB_BASE_REF"
  exit 0
fi

ref=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)
if [ -n "$ref" ] && resolves "$ref"; then
  printf '%s\n' "$ref"
  exit 0
fi

for ref in origin/main main; do
  if resolves "$ref"; then
    printf '%s\n' "$ref"
    exit 0
  fi
done
die "no base found (no origin/HEAD, origin/main, or main); pass --base <git-ref>"
