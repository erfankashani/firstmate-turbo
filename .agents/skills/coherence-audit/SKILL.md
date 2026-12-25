---
name: coherence-audit
description: Load when an inbox note says the monthly coherence audit is due, before dispatching a coherence-audit scout, and when relaying its findings or the captain's answers on its board.
user-invocable: false
metadata:
  internal: true
---

# Coherence audit

A coherence audit finds where a project's code, rules and decisions have drifted from its own vision and architecture.
It is a read-only scout over one project at its default branch, repeated monthly so drift shows as a trend rather than a surprise.
The local schedule (`config/schedules/coherence-audit`) only posts the inbox note that names this skill; the method lives here.

## Monthly ask (firstmate)

1. List every project in `data/projects.md` with its last audit date (newest `data/audits/<project>/YYYY-MM.md`, or "never") and the PRs merged since that date (`gh-axi`), and recommend the most-changed ones.
2. Put the list to the captain as one plain-chat question and wait for the picks; never audit a project the captain did not pick.
3. Dispatch one read-only scout per pick through the ordinary scout path, task text = the method below, project and month named, report at `data/audits/<project>/YYYY-MM.md`.
4. On completion follow `scout-completion` and `captain-hold-lifecycle`: relay the top findings and pivot signals as outcomes, and put the decisions on a `lavish` board held as one task per audit.
5. Fixes are separate ship work, dispatched only after the captain decides.

## Scout method

Read-only at the default branch HEAD, fresh context, throwaway database and fake model where the project needs them, no paid calls, nothing pushed.
Hold the project to its own promises: its vision, decisions and architecture say what must be true, the audit looks for code that does otherwise.

1. **Re-check the last audit first.** For each finding in the previous report, record closed, still open, or regressed, with the fix's commit; then re-run its metrics.
2. **Read the project's own sources** (vision, decisions, architecture, verify and CI config, lint config) before the code; skip a lens whose source does not exist and say so.
3. **Run the lenses**, each yielding findings or "held up" with evidence:
   - A promises: every non-negotiable, must-have and must-not-have is met, partly met or unmet.
   - B failure: the seven questions below; reproduce where cheap.
   - C seams: closed sets (statuses, sentinels, versions, file lists) and every consumer; duplicated logic.
   - D architecture: module import graph, shared homes, file size and growth, decisions the code no longer follows.
   - E measuring: trace each gated metric from raw rows to the number; code that measures needs the same guarding as code that produces.
   - F decisions: new decisions against the vision's goals, and which goal each trades away.
   - G direction: each merged PR since the last audit classed by vision goal, feature or fix.
   - H rules: each written convention and its enforcer (test, lint, review, nothing); run the ratchets.
4. **Trace each open finding** to the commit that introduced it (`git log -S`, `git log -L`) and name the cause class (new value never reached older code, shared fact with no home, rule only in prose, failure path never exercised, measuring code unguarded, nothing looking across slices).

### Seven failure questions

1. What happens when one step fails?
2. Does a failure look like a normal result?
3. What can hostile or odd input do?
4. Does it work on a machine unlike the author's?
5. Is one rule written in several places?
6. Do two ways of doing one thing agree?
7. Does the safety net cover what it claims?

### Evidence rules

- Every finding cites `file:line` at a named commit.
- Mark it **reproduced** (run, with the command) or **from code** (read, not run); never present a reading as a reproduction.
- Rank by impact; give fix size (S up to ~20 lines, M up to ~100, L more) in its own column so a cheap fix does not look more important.
- Counts come from a tool or a stated method; say what was not measured.
- Finding numbers persist across audits; closed ones move to a "Closed since" table.
- Every finding names the step that should catch the next one (brief, verify skill, lint, CI, review, decision text) and proposes that change with its fix.

### Net-drift metrics

Record per audit and compare with the last: new vs closed findings, vision coverage (promises met / total), rules enforced by a check / total, largest file, files over the project's size limit, duplicate clusters, closed-set literals outside their registry, cross-module private imports, share of findings reproduced, fix share of merged PRs.
Net drift positive two audits running is a pivot signal: the next phase opens with a coherence slice.

## Report

`data/audits/<project>/YYYY-MM.md`, standing alone: scope and commit, how to read it, last audit's re-check, summary table (finding, impact, size, evidence), closed table, findings with evidence, why it matters and fix, trend table, pivot signals (course corrections or "none found" with why), and the decisions for the captain with a recommended pick each.
The board is the same decisions laid out for review through `lavish`.
