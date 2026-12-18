#!/usr/bin/env bash
# Append one validated status event line to a Firstmate task status file.
#
# Usage:
#   fm-status-append.sh <status-file> <state> [--key <slug>] [--wait <kind>] [--at <epoch>] [--] <message...>
#
# Designed so workers on shells with non-POSIX quoting rules (including Windows
# PowerShell 5.1 under agy, where passing inner double quotes to `bash -c` strips
# quotes and silently drops `>>` redirections with exit code 0) can publish
# status lines safely as plain positional arguments and get fail-closed disk
# verification plus fleet-ledger notification in one call.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/fm-win-env.sh" ]; then
  # shellcheck source=bin/fm-win-env.sh
  . "$SCRIPT_DIR/fm-win-env.sh"
fi

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

if [ "$#" -lt 3 ]; then
  echo "error: usage: fm-status-append.sh <status-file> <state> [--key <slug>] [--wait <kind>] [--at <epoch>] [--] <message...>" >&2
  exit 1
fi

STATUS_FILE=$1
STATE_VERB=$2
shift 2

[ -n "$STATUS_FILE" ] || {
  echo "error: status-file path must not be empty" >&2
  exit 1
}

# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}

case "$STATE_VERB" in
  working|needs-decision|blocked|"$PAUSED_VERB"|done|failed|resolved) ;;
  *)
    echo "error: invalid state '$STATE_VERB' (expected working, needs-decision, blocked, $PAUSED_VERB, done, failed, or resolved)" >&2
    exit 1
    ;;
esac

KEY_SLUG=
WAIT_KIND=
EPOCH=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --key)
      [ "$#" -ge 2 ] || { echo "error: --key requires a value" >&2; exit 1; }
      KEY_SLUG=$2
      shift 2
      ;;
    --key=*)
      KEY_SLUG=${1#--key=}
      shift
      ;;
    --wait)
      [ "$#" -ge 2 ] || { echo "error: --wait requires a value" >&2; exit 1; }
      WAIT_KIND=$2
      shift 2
      ;;
    --wait=*)
      WAIT_KIND=${1#--wait=}
      shift
      ;;
    --at)
      [ "$#" -ge 2 ] || { echo "error: --at requires an epoch value" >&2; exit 1; }
      EPOCH=$2
      shift 2
      ;;
    --at=*)
      EPOCH=${1#--at=}
      shift
      ;;
    --)
      shift
      break
      ;;
    --*)
      echo "error: unknown option '$1'" >&2
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

validate_tag_token() {  # <flag> <value>
  case "$2" in
    ''|*[[:space:]\[\]:]*)
      echo "error: $1 must be a non-empty token without spaces, brackets, or colons (got '$2')" >&2
      exit 1
      ;;
  esac
}

[ -z "$KEY_SLUG" ] || validate_tag_token "--key" "$KEY_SLUG"
[ -z "$WAIT_KIND" ] || validate_tag_token "--wait" "$WAIT_KIND"

if [ -z "$EPOCH" ]; then
  EPOCH=$(date +%s)
fi
case "$EPOCH" in
  ''|*[!0-9]*)
    echo "error: --at epoch must be numeric Unix seconds (got '$EPOCH')" >&2
    exit 1
    ;;
esac

MSG="$*"
MSG=${MSG//$'\r'/ }
MSG=${MSG//$'\n'/ }
MSG="${MSG#"${MSG%%[![:space:]]*}"}"
MSG="${MSG%"${MSG##*[![:space:]]}"}"
[ -n "$MSG" ] || {
  echo "error: status message must not be empty" >&2
  exit 1
}

TAGS=
[ -z "$WAIT_KIND" ] || TAGS="$TAGS [wait=$WAIT_KIND]"
[ -z "$KEY_SLUG" ] || TAGS="$TAGS [key=$KEY_SLUG]"
TAGS="$TAGS [at=$EPOCH]"

LINE="${STATE_VERB}${TAGS}: ${MSG}"
STATUS_DIR=$(dirname -- "$STATUS_FILE")
mkdir -p "$STATUS_DIR"

printf '%s\n' "$LINE" >> "$STATUS_FILE"
if [ ! -s "$STATUS_FILE" ] || [ "$(tail -n 1 "$STATUS_FILE" 2>/dev/null | tr -d '\r')" != "$LINE" ]; then
  echo "error: failed to verify status line in $STATUS_FILE" >&2
  exit 1
fi

HOME_GUESS=$(cd "$STATUS_DIR/.." 2>/dev/null && pwd || true)
CONFIG_DIR=${FM_CONFIG_OVERRIDE:-${FM_HOME:-$HOME_GUESS}/config}
if [ -n "$CONFIG_DIR" ] && [ -e "$CONFIG_DIR/fleet-ledger" ] && [ -x "$SCRIPT_DIR/fm-fleet-ledger.sh" ]; then
  "$BASH" "$SCRIPT_DIR/fm-fleet-ledger.sh" appended "$CONFIG_DIR" "$STATUS_FILE" >/dev/null 2>&1 || true
fi

printf 'status appended: %s\n' "$LINE"
