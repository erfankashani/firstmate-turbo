---
name: retro
description: Load when an inbox note says a daily or weekly retro is due, before dispatching the retro scout, when relaying a retro's findings, and when the captain answers adopt or reject on a retro recommendation.
user-invocable: false
metadata:
  internal: true
---

# Retro

The retro is the captain's blind-spot finder: a scout that reviews what the fleet did since the last retro and reports patterns in the ways of working, never one-off trivia.
`bin/fm-retro.sh tick` (run by the shared scheduler, gated on chat quiet and quota, opt-in through `config/schedules/retro`) posts the inbox note that names this skill.
Everything stays local: a retro publishes nothing and changes no project.

## Dispatch (firstmate)

1. The note names the kind: `daily`, or `daily` plus `weekly` on the configured weekly day, and the period (`YYYY-MM-DD`, `YYYY-Www`).
2. Dispatch one scout per kind through the ordinary scout path, as a scout of this firstmate repository's registered project.
   Pick harness and model from `config/crew-dispatch.json` like any other scout; a daily is routine reading and does not need the strongest class, the weekly reasons over patterns and may.
3. The brief's task is this skill's "Scout method", its inputs and its outputs.
   It authorizes the scout to write exactly the artifact paths below under this home's `data/artifacts/retro/` and to run `bin/fm-retro.sh digest`.
   Do not paste the digest into the brief: the scout runs it.
4. When the scout reports done, read the artifact and relay the daily's top findings to the captain in one short message, in outcomes rather than internal terms, with the recommendation ids to adopt or reject.
   A "nothing notable" daily needs no message.
5. Run `bin/fm-retro.sh complete <kind> [<period>]` once the artifact exists.
   Only a completed daily moves the watermark.
6. When the captain answers a recommendation, edit its row in the ledger (below): `adopted` or `rejected` with the date and the captain's reason in a few words.
   An adopted recommendation is implemented through the ordinary delivery path; the weekly later marks it `verified` or not.

## Scout method

Inputs, in this order:

1. `FM_HOME=<home> bin/fm-retro.sh digest` (`--weekly` for a weekly).
   It reads only firstmate's own records and prints a compact digest plus flagged anomalies; its thresholds are the constants at the top of `bin/fm-retro-digest.py`.
2. `data/artifacts/retro/patterns.md`, the ledger, and the latest daily artifact for context.
3. A worker's session log only for a flagged anomaly, only the slice that explains it (search it for the time, error, or tool call that matters; never read a whole log).

The digest counts a task that settled in the window from its start, however many days it was open.
A daily reviews every task that finished in the window, including ones open for days, and asks why each long-running one took long (waits, rework, holds, relaunches), reading only the slice of its log that answers it.

Never read `data/token-usage-study`: it is a one-off study, not a firstmate record.

The five lenses, applied to the flagged tasks and the window as a whole:

- Time: tasks and phases that ran far longer than their peers, waits that idled a worker.
- Iterations: review-fix rounds, failed steps, relaunches, restarts, rework after the implementation looked done.
- Tokens: tasks, roles, or phases whose cost is out of line, including first-mate supervision and re-read context.
- Architecture drift: work that left the owner or direction the project vision, the one-owner rule, or the brief set; read the task's brief and its diff, not its log.
- Ways of working, including the captain's side: holds that waited long, mid-task requirement changes, decisions asked late, steering that repeated.

Signal rules:

- A finding needs evidence: the pattern in at least two tasks, or one clearly high-cost case.
- Every finding links its tasks and states the measured cost (minutes, rounds, dollars or tokens).
- At most 3 findings in a daily.
  A day with nothing meeting the bar is one line: `Nothing notable.` That is a valid retro.
- Every finding carries a stable pattern id, `<lens>/<name>` in lowercase kebab-case (for example `rework/spec-drift`); reuse an existing id from the ledger rather than coining a near-duplicate.
- A recommendation is a concrete workflow change with an expected saving, never "be more careful".
- A recommendation the captain rejected is not raised again unless the new evidence is materially stronger; say what is stronger.
- A pattern that appears once and not again is not noise to report: leave it unrecorded until it recurs.

## Outputs

Every output starts with the artifact header (`docs/configuration.md` "Artifact header") and the tags below; the project is `general`.

| File | Tags | Content |
|---|---|---|
| `data/artifacts/retro/daily/YYYY-MM-DD.md` | `retro`, `daily` | Window, findings (pattern id, tasks, cost, recommendation id), or `Nothing notable.` |
| `data/artifacts/retro/weekly/YYYY-Www.md` | `retro`, `weekly` | Reasoned over patterns and the ledger, not over days: recurring or worsening patterns, adopted fixes and whether they worked, dropped noise |
| `data/artifacts/retro/patterns.md` | `retro`, `ledger` | The durable ledger |

The scout also leaves `data/<its-task-id>/report.md` as a one-line pointer to the artifact it wrote.

### Ledger

`patterns.md` holds two tables, updated in place by each retro (the daily adds and updates rows; the weekly reconciles them):

- Patterns: `Pattern id | Status | First seen | Last seen | Trend or note`, with status `new`, `recurring` (trend `worsening`, `steady`, or `improving`), `resolved` (after an adopted fix, with the evidence), or `dropped` (judged noise, with the reason).
- Recommendations: `Id | Pattern id | Recommendation | Expected saving | Status | Proposed | Decided | Evidence`, with status `proposed`, `adopted`, `rejected`, or `verified`.

Only the weekly sets `resolved`, `dropped`, or `verified`, and it escalates only recurring or worsening patterns.
A daily never changes a status the captain set.
