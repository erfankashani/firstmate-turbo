#!/usr/bin/env bash
# fm-schedule.sh - the shared scheduler: one hourly timer per home runs every due job.
#
# Usage:
#   fm-schedule.sh tick [--dry-run]
#   fm-schedule.sh list
#   fm-schedule.sh install-timer | uninstall-timer
#   fm-schedule.sh install-launchd | uninstall-launchd
#   fm-schedule.sh install-windows | uninstall-windows
#
# One file per job in config/schedules/<name> is both what the dashboard's
# Schedules tab shows and what this runs, so the list cannot drift from what runs.
# bin/fm-schedule.py owns the behavior; docs/configuration.md ("Schedules") owns
# the file format and the job contract.
#
# tick     Run hourly by launchd (macOS) or Windows Task Scheduler (Windows).
#          Runs each enabled job that is due, records its last attempt in
#          state/schedules/<name>.last, and prints one line per job. A failing
#          job never stops the others. --dry-run runs nothing.
# list     Print the timer's status and one line per job.
# install-timer / uninstall-timer
#          Install or remove the hourly OS timer for this FM_HOME (launchd on
#          macOS, Windows Task Scheduler on Windows).
# install-launchd    Render docs/examples/schedule-launchd.plist for this FM_HOME
#          into ~/Library/LaunchAgents (FM_LAUNCHD_DIR overrides) and load it with
#          launchctl: an hourly tick. macOS only. uninstall-launchd unloads and
#          removes it. Nothing else installs it.
# install-windows / uninstall-windows
#          Register or delete an hourly Windows Task Scheduler task for this
#          FM_HOME using schtasks. Windows only.
set -eu

case "${1:-}" in
  -h|--help) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
esac
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-win-env.sh
[ ! -f "$SCRIPT_DIR/fm-win-env.sh" ] || . "$SCRIPT_DIR/fm-win-env.sh"
PY=python3
if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sys' >/dev/null 2>&1; then
  PY=python
fi
exec "$PY" "$SCRIPT_DIR/fm-schedule.py" "$@"
