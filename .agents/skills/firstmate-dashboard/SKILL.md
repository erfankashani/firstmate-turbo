---
name: firstmate-dashboard
description: >-
  Open the local web dashboard of workers, captain-held items, token usage, machine health, artifacts (reports, retros, boards), and scheduled jobs.
  Use when the captain invokes /firstmate-dashboard, or asks to open, check, or stop the dashboard.
user-invocable: true
metadata:
  internal: true
---

# firstmate-dashboard

Run `bin/fm-dashboard.sh` with this home's `FM_HOME`, then give the captain the URL it prints.
It starts the read-only server if needed and opens the browser.
Run `bin/fm-dashboard.sh stop` or `bin/fm-dashboard.sh status` only when the captain asks.
The page refreshes itself, so do not poll it, read it back, or summarize it unless asked.
If the script refuses, report its message.
The Schedules tab only shows `config/schedules/` jobs; when the captain asks to pause, enable, disable or change one, edit that file (docs/configuration.md "Schedules").

On a Pi primary the command is `/skill:firstmate-dashboard`.
