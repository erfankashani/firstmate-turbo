#!/usr/bin/env python3
"""Deterministic retro digest: what firstmate did in a window, and what stood out.

Called by `bin/fm-retro.sh digest`; .agents/skills/retro/SKILL.md owns how the
output is used. It reads only this home's own records (backlog and done
archive, state/*.status and *.meta, data/<id>/status.log, state/branch-outcomes.jsonl,
data/learnings.md, scout reports, the no-mistakes run history) and the session
logs through the dashboard's transcript reader, imported rather than re-written.
It never writes, never calls a model, and prints plain text.
"""
import argparse
import collections
import glob
import importlib.util
import json
import os
import re
import statistics
import sys
import time
from datetime import datetime

sys.dont_write_bytecode = True
BIN = os.path.dirname(os.path.realpath(__file__))
spec = importlib.util.spec_from_file_location("fm_dashboard", os.path.join(BIN, "fm-dashboard.py"))
dash = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dash)

# A task is flagged at or above these; this block is the one owner of the thresholds.
LIFETIME_H, LIFETIME_X = 3, 2          # hours, and times the window median
COST_USD, COST_X = 5, 3                # dollars, and times the window median
REVIEW_RUNS, REVIEW_ROUNDS, FAILED_STEPS = 3, 8, 3
WORKER_SESSIONS, STALE_WAKES, DECISIONS, HOLD_DAYS = 3, 15, 2, 2
MAX_FLAGGED = 12
SUPERVISION_SHARE, SUPERVISION_USD = 0.4, 5

ITEM = re.compile(r"^- \[(.)\] (\S+) - (.*)$")
FIELD = re.compile(r"\(([a-z-]+)(?::| )\s*([^)]*)\)")
SETTLE = ("done", "failed", "ready", "cancelled")  # status verbs that end a task's work until it resumes
STATUS = re.compile(r"^([a-z][a-z-]*)((?:\s*\[[^\]]*\])*)\s*:")


def day(epoch):
    return datetime.fromtimestamp(epoch).strftime("%Y-%m-%d")


def clock(epoch):
    return datetime.fromtimestamp(epoch).strftime("%Y-%m-%d %H:%M")


def span(seconds):
    return "%dh%02dm" % (seconds // 3600, seconds // 60 % 60) if seconds >= 3600 else "%dm" % (seconds // 60)


def active(stamps):
    """Seconds of work: the gaps between records, ignoring any gap over 30 minutes (idle or paused)."""
    stamps = sorted(stamps)
    return sum(b - a for a, b in zip(stamps, stamps[1:]) if b - a <= 1800)


def backlog(data):
    """One record per backlog or done-archive item: id, title, state, repo, kind and the dates."""
    out, section = {}, ""
    for name in ("backlog.md", "done-archive.md"):
        for line in dash.read_text(os.path.join(data, name)).splitlines():
            if line.startswith("## "):
                section = line[3:].strip().lower()
            m = ITEM.match(line)
            if m:
                fields = dict(FIELD.findall(m[3]))
                title = re.split(r" \((?:repo|kind|since|done|reported|hold)\b", m[3])[0]
                out[m[2]] = dict(id=m[2], title=title, open=m[1] == " ", section="archived" if section.startswith("archived") else section, **fields)
    return out


def status_events(*paths):
    """(verb, epoch or None) for each status line of the first path that exists."""
    for path in paths:
        text = dash.read_text(path)
        if text:
            events = []
            for line in text.splitlines():
                m = STATUS.match(line.strip())
                if m:
                    at = re.search(r"\[at=(\d+)\]", m[2])
                    events.append((m[1], int(at[1]) if at else None))
            return events
    return []


def settled_at(events, item, until):
    """Epoch the task's work settled, or None while it is still being worked on.

    The newest status line decides: a settle verb settles it, anything else (a task that
    resumed after settling included) leaves it in flight. Without status epochs the backlog
    decides: in flight is open, a done or reported date is that day's end (capped at the window end,
    so a day-only record can repeat in the next window but is never lost).
    """
    stamped = [(at, v) for v, at in events if at]
    if stamped:
        at, verb = max(stamped)
        return at if verb in SETTLE else None
    if item.get("section") == "in flight":
        return None
    for k in ("done", "reported"):
        if item.get(k):
            return min(until, int(datetime.strptime(item[k], "%Y-%m-%d").timestamp()) + 86399)
    return None


def pipeline_runs(branch, since, until):
    """Per run on this branch in the window: status and each step's status, seconds and fix rounds (rounds after the first)."""
    runs = []
    for db in dash.pipeline_dbs():
        for run_id, status, created in dash.db_rows(
                db, "select id, status, created_at from runs where branch = ? and created_at between ? and ?",
                (branch, since, until)):
            steps = dash.db_rows(db, "select step_name, status, coalesce(duration_ms, 0) / 1000, "
                                     "max(0, (select count(*) from step_rounds where step_result_id = step_results.id) - 1) "
                                     "from step_results where run_id = ? order by step_order", (run_id,))
            runs.append({"status": status, "at": created, "steps": steps})
    return runs


def gather(home, since, until):
    data = os.environ.get("FM_DATA_OVERRIDE") or os.path.join(home, "data")
    state = os.environ.get("FM_STATE_OVERRIDE") or os.path.join(home, "state")
    items = backlog(data)

    begin = {}  # task settled in the window -> where its counting starts (its first record), so earlier spend still counts
    for task in {os.path.basename(f)[:-7] for f in glob.glob(os.path.join(state, "*.status"))} | set(items):
        events = status_events(os.path.join(state, task + ".status"), os.path.join(data, task, "status.log"))
        item = items.get(task, {})
        done_at = settled_at(events, item, until)
        if done_at is None or not since < done_at <= until:
            continue
        first = [at for _, at in events if at]
        if item.get("since"):
            first.append(int(datetime.strptime(item["since"], "%Y-%m-%d").timestamp()))
        begin[task] = min(first + [since])

    wakes = collections.defaultdict(collections.Counter)
    verdicts, silent = collections.Counter(), 0
    for line in dash.read_text(os.path.join(state, "branch-outcomes.jsonl")).splitlines():
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if rec.get("task") and begin.get(rec["task"], since) <= (rec.get("epoch") or 0) <= until:
            kind = str(rec.get("wake", "")).split(":")[0] or "other"
            wakes[rec["task"]][kind] += 1
            verdicts[rec.get("verdict") or "?"] += 1
            silent += bool(rec.get("silent"))

    homes = dash.Homes(home)
    usage = dash.Usage(homes)
    usage.reset([os.path.realpath(home)])
    usage.scan(min(begin.values(), default=since))
    calls, models = collections.defaultdict(list), collections.defaultdict(collections.Counter)
    cost = collections.defaultdict(lambda: collections.defaultdict(lambda: [0.0, 0, 0]))  # task -> role -> usd, tokens, unpriced
    supervision = [0.0, 0]
    for ts, source, model, counts, usd in usage.calls.values():
        if source["home"] is None or not begin.get(source["task"], since) <= ts <= until:
            continue
        tokens = counts[0] + counts[1] + counts[3] + counts[4]
        if source["task"]:
            calls[source["task"]].append(ts)
            models[source["task"]][model] += 1
            row = cost[source["task"]][source["role"]]
            row[0] += usd or 0
            row[1] += tokens
            row[2] += usd is None
        elif source["role"] == "first mate":
            supervision[0] += usd or 0
            supervision[1] += tokens
    logs = collections.defaultdict(list)
    for path, source in usage.sources.items():
        if source["task"] and source["role"] == "worker" and "/subagents/" not in path:
            logs[source["task"]].append(path)

    stamped = {os.path.basename(f)[:-7] for f in glob.glob(os.path.join(state, "*.status"))
               if any(at and at >= since for _, at in status_events(f))}
    ids = set(wakes) | set(calls) | stamped | {i for i, it in items.items()
                                     if it["section"] == "in flight" or any(day(since) <= it.get(k, "") <= day(until) for k in ("since", "done", "reported"))}
    tasks, deferred = {}, []
    for task in sorted(ids):
        it = items.get(task, {"id": task, "title": task, "open": None, "section": "unlisted"})
        meta = dash.read_meta(os.path.join(state, task + ".meta"))
        events = status_events(os.path.join(state, task + ".status"), os.path.join(data, task, "status.log"))
        done_at = settled_at(events, it, until)
        if done_at is None or not since < done_at <= until:
            deferred.append(task)
            continue
        events = [(v, at) for v, at in events if at is None or begin[task] <= at <= until]
        stamps = calls.get(task, []) + [at for _, at in events if at]
        runs = pipeline_runs(meta.get("branch") or "fm/" + task, begin[task], until)
        spent = cost.get(task, {})
        tasks[task] = dict(
            it, kind=it.get("kind") or meta.get("kind") or "?",
            model=meta.get("model") or (models[task].most_common(1)[0][0] if models.get(task) else "?"),
            repo=it.get("repo") or "?", life=active(stamps),
            wakes=wakes.get(task, collections.Counter()), events=collections.Counter(v for v, _ in events),
            runs=runs, rounds=sum(s[3] for r in runs for s in r["steps"]),
            failed=sum(s[1] in ("failed", "fail") for r in runs for s in r["steps"]),
            sessions=len(logs.get(task, [])), usd=sum(r[0] for r in spent.values()),
            tokens=sum(r[1] for r in spent.values()), unpriced=sum(r[2] for r in spent.values()),
            roles={role: r[0] for role, r in spent.items()},
            logs=sorted(logs.get(task, []), key=lambda p: -os.path.getsize(p))[:2])
    return dict(tasks=tasks, deferred=deferred, items=items, verdicts=verdicts, silent=silent, supervision=supervision,
                task_usd=sum(r[0] for roles in cost.values() for r in roles.values()), data=data, home=home)


def holds(items, until):
    """(id, days waited, still open) for each captain-held item with a recorded start."""
    out = []
    for it in items.values():
        if it.get("hold-kind") == "captain" and it.get("since"):
            end = it.get("done") or it.get("reported")
            stop = datetime.strptime(end, "%Y-%m-%d") if end else datetime.fromtimestamp(until)
            out.append((it["id"], (stop - datetime.strptime(it["since"], "%Y-%m-%d")).days, not end))
    return sorted(out, key=lambda h: -h[1])


def flags(g, until):
    tasks, out = g["tasks"], []
    lives = [t["life"] for t in tasks.values() if t["life"]]
    costs = [t["usd"] for t in tasks.values() if t["usd"]]
    life_med = statistics.median(lives) if len(lives) >= 3 else None
    cost_med = statistics.median(costs) if len(costs) >= 3 else None

    def add(task, lens, text):
        out.append((task, lens, text, tasks[task]["logs"] if task in tasks else []))

    for id_, t in tasks.items():
        if life_med and t["life"] >= LIFETIME_H * 3600 and t["life"] >= LIFETIME_X * life_med:
            add(id_, "time", "%s of activity, window median %s" % (span(t["life"]), span(life_med)))
        if cost_med and t["usd"] >= COST_USD and t["usd"] >= COST_X * cost_med:
            roles = ", ".join("%s $%.2f" % (r, u) for r, u in sorted(t["roles"].items(), key=lambda x: -x[1]))
            add(id_, "tokens", "$%.2f vs window median $%.2f (%s)" % (t["usd"], cost_med, roles))
        if len(t["runs"]) >= REVIEW_RUNS or t["rounds"] >= REVIEW_ROUNDS or t["failed"] >= FAILED_STEPS:
            add(id_, "iterations", "%d review runs, %d fix rounds, %d failed steps" % (len(t["runs"]), t["rounds"], t["failed"]))
        if t["sessions"] >= WORKER_SESSIONS:
            add(id_, "iterations", "%d worker sessions (relaunches or restarts)" % t["sessions"])
        decisions = t["events"]["needs-decision"] + t["events"]["blocked"]
        if t["wakes"]["stale"] >= STALE_WAKES or decisions >= DECISIONS:
            add(id_, "ways of working", "%d stale wakes, %d needs-decision or blocked events" % (t["wakes"]["stale"], decisions))
    for id_, days, open_ in holds(g["items"], until):
        if days >= HOLD_DAYS:
            add(id_, "ways of working", "captain hold %s for %d days" % ("open" if open_ else "waited", days))
    spent = g["task_usd"] + g["supervision"][0]
    if spent >= SUPERVISION_USD and g["supervision"][0] >= SUPERVISION_SHARE * spent:
        mains = glob.glob(os.path.join(os.path.expanduser("~"), ".claude", "projects", dash.encode_dir(os.path.realpath(g["home"])), "*.jsonl"))
        out.append(("(supervision)", "tokens", "first mate $%.2f of $%.2f (%d%%)" % (g["supervision"][0], spent, 100 * g["supervision"][0] / spent),
                    sorted(mains, key=os.path.getmtime)[-1:]))
    return out


def render(g, since, until):
    tasks = g["tasks"]
    lines = ["# Retro digest", "window: %s to %s" % (clock(since), clock(until)), "home: %s" % g["home"], ""]
    lines += ["## Summary",
              "settled tasks: %d  worker and review cost of all tasks, settled or not: $%.2f  first mate cost: $%.2f" % (len(tasks), g["task_usd"], g["supervision"][0]),
              "wakes handled: %d (%d silent)  by verdict: %s" % (sum(g["verdicts"].values()), g["silent"],
                                                                 ", ".join("%s %d" % kv for kv in g["verdicts"].most_common()) or "none"),
              "", "## Tasks (id kind repo state active runs/rounds sessions wakes events cost model)"]
    quiet = [i for i, t in tasks.items() if not (t["life"] or t["usd"] or t["wakes"] or t["events"] or t["runs"])]
    for id_, t in ((i, t) for i, t in tasks.items() if i not in quiet):
        lines.append("%s %s %s %s active=%s runs=%d/rounds=%d sessions=%d wakes=%s events=%s cost=$%.2f%s %s" % (
            id_, t["kind"], t["repo"], t["section"], span(t["life"]), len(t["runs"]), t["rounds"], t["sessions"],
            dict(t["wakes"]) or 0, dict(t["events"]) or 0, t["usd"], "+unpriced" if t["unpriced"] else "", t["model"]))
    if g["deferred"]:
        lines.append("(%d tasks not settled in the window, left for the first retro after they settle: %s)" % (len(g["deferred"]), ", ".join(g["deferred"])))
    lines.append("(%d more tasks with no recorded activity in the window: %s)" % (len(quiet), ", ".join(quiet)) if quiet else "(every task had activity)")
    held = holds(g["items"], until)
    lines += ["", "## Captain holds (id, days, open)"] + ["%s %d %s" % (i, d, "open" if o else "closed") for i, d, o in held[:10]]
    reports = [os.path.join(g["data"], i, "report.md") for i in g["items"]]
    reports = [p for p in reports if os.path.exists(p) and since <= os.path.getmtime(p) <= until]
    lines += ["", "## Scout reports in the window"] + [os.path.relpath(p, g["data"]) for p in sorted(reports)]
    learn = os.path.join(g["data"], "learnings.md")
    if os.path.exists(learn) and since <= os.path.getmtime(learn) <= until:
        lines += ["", "## learnings.md changed in the window (tail)"] + dash.read_text(learn, tail=1500).splitlines()[1:]
    by_task = collections.OrderedDict()
    for task, lens, text, paths in flags(g, until):
        by_task.setdefault(task, ([], paths))[0].append("[%s] %s" % (lens, text))
    ranked = sorted(by_task.items(), key=lambda kv: (-len(kv[1][0]), -tasks.get(kv[0], {"usd": 0})["usd"]))
    lines += ["", "## Flagged anomalies (%d tasks, most flags first)" % len(ranked)]
    for task, (texts, paths) in ranked[:MAX_FLAGGED]:
        lines.append("- %s: %s" % (task, "; ".join(texts)))
        lines += ["    session log: %s" % p for p in paths]
    if len(ranked) > MAX_FLAGGED:
        lines.append("(%d more flagged tasks omitted: %s)" % (len(ranked) - MAX_FLAGGED, ", ".join(t for t, _ in ranked[MAX_FLAGGED:])))
    if not ranked:
        lines.append("none")
    return "\n".join(lines) + "\n"


def when(text):
    """An epoch, an age such as 36h or 7d (before now), or a YYYY-MM-DD day (local midnight)."""
    m = re.fullmatch(r"(\d+)([hd])", text)
    if m:
        return int(time.time()) - int(m[1]) * (3600 if m[2] == "h" else 86400)
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
        return int(datetime.strptime(text, "%Y-%m-%d").timestamp())
    if text.isdigit():
        return int(text)
    raise argparse.ArgumentTypeError("not an epoch, Nh, Nd or YYYY-MM-DD: " + text)


def main():
    parser = argparse.ArgumentParser(description="Print the retro digest for a window.")
    parser.add_argument("--since", type=when, required=True, help="window start: epoch, Nh, Nd or YYYY-MM-DD")
    parser.add_argument("--until", type=when, default=time.time(), help="window end, same forms")
    args = parser.parse_args()
    home = os.environ.get("FM_HOME") or dash.ROOT
    sys.stdout.write(render(gather(home, args.since, args.until), args.since, args.until))


if __name__ == "__main__":
    main()
