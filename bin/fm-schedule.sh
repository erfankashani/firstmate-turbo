#!/usr/bin/env bash
# fm-schedule.sh - the shared scheduler: one hourly timer per home runs every due job.
#
# Usage:
#   fm-schedule.sh tick [--dry-run]
#   fm-schedule.sh list
#   fm-schedule.sh install-launchd | uninstall-launchd
#
# One file per job in config/schedules/<name> is both what the dashboard's
# Schedules tab shows and what this runs, so the list cannot drift from what runs.
# bin/fm-schedule.py owns the behavior; docs/configuration.md ("Schedules") owns
# the file format and the job contract.
#
# tick     Run hourly by launchd. Runs each enabled job that is due, records its
#          last attempt in state/schedules/<name>.last, and prints one line per
#          job. A failing job never stops the others. --dry-run runs nothing.
# list     Print the timer's status and one line per job.
# install-launchd    Render docs/examples/schedule-launchd.plist for this FM_HOME
#          into ~/Library/LaunchAgents (FM_LAUNCHD_DIR overrides) and load it with
#          launchctl: an hourly tick. macOS only. uninstall-launchd unloads and
#          removes it. Nothing else installs it.
set -eu

case "${1:-}" in
  -h|--help) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
esac
exec python3 "$(dirname "${BASH_SOURCE[0]}")/fm-schedule.py" "$@"
