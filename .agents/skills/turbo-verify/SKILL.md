---
name: turbo-verify
description: How to verify a firstmate-turbo change before calling it done - which light local checks the change needs, what GitHub CI already covers, and which Mac failures to leave alone. Use before reporting any firstmate-turbo change as done, when reviewing one, and when asked how to test it.
user-invocable: false
metadata:
  internal: true
---

# Verify a firstmate-turbo change

Local checks are light and catch your own mistakes.
GitHub CI on the pull request into `turbo` is the real gate.
Do not repeat its work on this Mac.

## 1. Pick the level by blast radius

Find your paths with `git diff --name-only origin/turbo...HEAD`, take the highest level any file reaches, and report that level's evidence.

| Level | The change touches | Run locally | Attach |
|---|---|---|---|
| 0 Docs only | `docs/**`, `**/*.md`, skill text | `bin/fm-doc-audience-check.sh` | its result; links and commands match the code |
| 1 One script | one `bin/` script and its test | `bin/fm-test-local.sh --base origin/turbo` | the summary line, plus the before and after of the behaviour you changed |
| 2 Shared | a sourced `bin/*-lib.sh`, spawn, watcher or supervision, `tests/lib.sh`, `.github/workflows/**` | the same command, once | the summary line with every "left for GitHub CI" line, one end-to-end proof of the changed behaviour, and green CI on the pull request |

`bin/fm-test-local.sh` lints the changed shell files and runs the related tests one at a time.
To run chosen tests only, pass their paths: `bin/fm-test-local.sh tests/<name>.test.sh`.
Preview the selection first with `bin/fm-test-run.sh --list --changed --base origin/turbo`.
A small change can select dozens of scripts; if it lists more than about ten, pass the paths of the tests that cover your behaviour and report the rest as left for CI.
It does not run the doc check, so run that too when a level 1 or 2 change edits docs.
A new doc or skill file also needs its row in `docs/documentation-audiences.json`.

Lint needs the pinned ShellCheck, and workflow lint needs actionlint.
If either is missing, install it into a temporary directory with `bin/fm-install-shellcheck.sh <dir>` or `bin/fm-install-actionlint.sh <dir>` and put that directory on `PATH`.

**CI only, never run locally:** `bin/fm-test-run.sh --all`, `--changed` with parallel jobs, `--lane`, and a full `bin/fm-lint.sh` run (no paths with `CI` set).

## 2. Where the rigor comes from

Work on a feature branch from `turbo` and merge it through a pull request into `turbo` on the fork, <https://github.com/erfankashani/firstmate-turbo>.
Your delivery contract still decides who pushes and opens it: if you may not push, report CI as owed.

`.github/workflows/ci.yml` runs on pull requests and pushes to `turbo`:

- full lint, with enforced memory and time bounds;
- the portable parallel and serial behaviour test shards;
- the Herdr lanes and the stock macOS Bash check;
- repo invariants and the test coverage guard.

Read the workflow for the exact jobs and any go-ahead label they need.
Check results with `gh-axi pr checks <url>`; a check that has not reported is not green.

## 3. "Left for CI" is not a failure

These are expected local outcomes. Report them and move on:

- a test listed as a Mac/Linux mismatch, or cut at its local time bound;
- a lint root that exceeds this host's memory cap.

Worked example: `bin/fm-spawn.sh` is too large to lint within 2 GiB, the per-job cap on a 16 GiB Mac at two jobs.

```console
$ bin/fm-lint.sh bin/fm-spawn.sh
...
fm-lint: SKIPPED bin/fm-spawn.sh: left for GitHub CI, exceeds this host's lint memory cap
$ echo $?
0
```

Do not raise the cap, split the file, or rerun until it passes: CI lints it in full and fails on a memory trip.

A real assertion failure or lint finding is a failure.
Fix it.

## 4. Known Mac false failures

These cases fail on macOS only for an OS reason.
Each one starts with `fm_skip_on_macos "<reason>" && return 0` from `tests/lib.sh`, which prints a `skip - <reason>` line and no `ok -` line, so a skip is visible and never counts as a pass.
CI runs them in full on Linux.
Do not chase them, and do not skip a case that fails for a real bug.

- GNU `timeout` is missing: `tests/fm-bootstrap.test.sh` (three record-hygiene watcher cases), `tests/fm-record-export-remote-home.test.sh` (both cases), `tests/fm-supervision-host.test.sh` (the handled-then-TERM case).
- The stock shell is Bash 3.2 and the coverage guard of `bin/fm-test-run.sh --check-coverage` reports shared serial shards: five cases in `tests/fm-test-run.test.sh` (shard union, parallel balance, serial partition, serial hint coverage, packing budget).
- macOS kills a copy of `/bin/bash` (SIGKILL, exit 137), so the case that runs the Codex hook under a copied `codex`-named shell cannot start: `test_codex_sessionstart_hook_chain_selects_the_codex_protocol` in `tests/fm-session-start.test.sh`.
- The 40-way session lock race in `fm-session-start` outlasts its own hold limit and reports extra winners: `test_session_lock_concurrent_single_winner` in `tests/fm-session-start.test.sh`.

Still not skipped, because no single case owns them: the Claude `rm` guard wrapper slows delete-heavy tests, which `bin/fm-test-local.sh` reports as cut at its local bound.
A `set -u` crash in a `bin/` script under Bash 3.2 is still a real bug.
No test fails on the Linux runners for being macOS-only, so there is no skip-unless-macOS case.

## 5. Setup and cleanup are code

- `bin/fm-test-local.sh` owns the private `TMPDIR`, the per-script bound and orphaned-process cleanup.
- `bin/fm-test-run.sh` owns test selection and bounds.

Never start watchers, Herdr sessions or test daemons by hand.
Never kill by name (`pkill -f`, `killall`).
Never touch the live firstmate home.
Tests stay offline from live services, and each job has one owned entry point.
After a run, nothing the test started is left running.

If a setup or cleanup step is not owned by a script, change the script.
Do not add a manual step here.

## 6. Speed

- One real test or lint at a time: this Mac often has 11-13 GB of its 16 GB in use.
- `bin/fm-test-local.sh` records test progress for the dashboard worker card through `bin/fm-progress.sh`; for any other script step, call that helper as the brief's "Script progress" section says.
- Run the related tests once. Rerun only after a change that could alter the result.

## 7. Report

State the level, the commands run with their summary lines, what was left for CI and why, the CI result or that it is owed, and anything you could not check.

## In the no-mistakes test step

`.no-mistakes.yaml` points the test agent here.
Its own instructions there still govern live Herdr and primary-harness scenarios.
