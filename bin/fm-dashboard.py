#!/usr/bin/env python3
"""Read-only local web dashboard: workers, captain holds, token usage and artifacts.

Started by bin/fm-dashboard.sh. Serves bin/fm-dashboard.html and /api/state on
127.0.0.1 only. It never writes into a firstmate home, never signals a process
and never calls a model.

The machine readout (CPU, load, memory, swap) comes from /proc on Linux and
from ps, sysctl and vm_stat on macOS, read on the same background refresh.

Schedules are each home's config/schedules/ files and the last-run records of
bin/fm-schedule.sh (docs/configuration.md "Schedules"), read through that script's own
parser, with whether the shared timer is loaded and the captain holds set to wake later.

Artifacts are the .md and .html files under each home's data/artifacts/, plus task
reports and boards (data/<id>/report.md, data/<id>/*.html). A header block at the
top of a file (docs/configuration.md "Artifact header") sets title, date, project,
tags and summary; a file without one gets them inferred. Only indexed files are served.

Homes shown: FM_HOME, the paths in its gitignored config/dashboard-homes, and its
registered local secondmates (from the fleet snapshot). Slow data (fleet
snapshot, usage logs) is refreshed in the background only while a page polls.
"""
import argparse
import collections
import concurrent.futures
import functools
import glob
import http.server
import importlib.util
import json
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.parse
from datetime import datetime

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
BIN = os.path.join(ROOT, "bin")
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("fm_schedule", os.path.join(BIN, "fm-schedule.py"))
schedule = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(schedule)
USER_HOME = os.path.expanduser("~")
SNAPSHOT_TTL, USAGE_TTL, MACHINE_TTL = 60, 5, 5
WEEK = 7 * 86400

# API list prices in $/MTok: input, output, cache read. Cache writes cost 1.25x
# input (5 min) or 2x input (1 h). Exact model ids only: an unknown model is
# "unpriced", never priced as a neighbour.
PRICES = {
    "claude-fable-5-2": (8, 40, 0.20),
    "claude-opus-5-5": (4, 20, 0.20),
    "claude-opus-5": (5, 25, 0.50),
    "claude-sonnet-5-5": (2, 10, 0.10),
    "claude-haiku-5-5": (0.10, 0.50, 0.01),
    "gemini-4-hydrogen-low": (1.50, 7.50, 0.075),
    "gemini-4-hydrogen-medium": (1.50, 7.50, 0.075),
    "gemini-4-hydrogen-high": (1.50, 7.50, 0.075),
    "gemini-4-neon-low": (3.00, 15.00, 0.15),
    "gemini-4-neon-medium": (3.00, 15.00, 0.15),
    "gemini-4-neon-high": (3.00, 15.00, 0.15),
    "gemini-4-carbon-low": (4.00, 20.00, 0.20),
    "gemini-4-carbon-medium": (4.00, 20.00, 0.20),
    "gemini-4-carbon-high": (4.00, 20.00, 0.20),
}
# Models whose prompts above this many tokens cost this many times more.
LONG_PROMPT = {"claude-haiku-5-5": (100000, 5)}


def price(model, inp, out, read, write5, write1):
    """Dollars for one call, or None when the model has no list price."""
    name = re.sub(r"(-\d{8})?(\[1m\])?$", "", model or "")
    rates = PRICES.get(name)
    if not rates:
        return None
    usd = (inp * rates[0] + out * rates[1] + read * rates[2]
           + write5 * rates[0] * 1.25 + write1 * rates[0] * 2) / 1e6
    limit, factor = LONG_PROMPT.get(name, (0, 1))
    return usd * factor if limit and inp + read + write5 + write1 > limit else usd


def read_text(path, tail=None, head=None):
    try:
        with open(path, "rb") as f:
            if tail:
                f.seek(max(0, os.fstat(f.fileno()).st_size - tail))
            return f.read(head).decode("utf-8", "replace")
    except OSError:
        return ""


def config_lines(home, name, config=None):
    path = os.path.join(config or os.path.join(home, "config"), name)
    return [s for s in (line.strip() for line in read_text(path).splitlines())
            if s and not s.startswith("#")]


class Cached:
    """Last result of a slow function, refreshed in the background when asked."""

    def __init__(self, fn, ttl):
        self.fn, self.ttl = fn, ttl
        self.value, self.at, self.running, self.error = None, 0, False, None
        self.lock = threading.Lock()

    def get(self):
        with self.lock:
            if not self.running and time.time() - self.at >= self.ttl:
                self.running = True
                threading.Thread(target=self._run, daemon=True).start()
        return self.value

    def _run(self):
        try:
            self.value, self.error = self.fn(), None
        except Exception as e:  # keep the last value and show the failure
            self.error = "%s: %s" % (type(e).__name__, e)
            print(self.error, file=sys.stderr, flush=True)
        finally:
            self.at, self.running = time.time(), False


# ---------------------------------------------------------------- homes

class Homes:
    def __init__(self, main):
        self.main = os.path.realpath(main)
        self.config = os.environ.get("FM_CONFIG_OVERRIDE")
        self.secondmates = []

    def configured(self):
        out = [self.main]
        for line in config_lines(self.main, "dashboard-homes", self.config):
            out.append(os.path.realpath(os.path.expanduser(line)))
        return out

    def all(self):
        """Existing homes, then the configured paths that are not one."""
        paths = dict.fromkeys(self.configured() + self.secondmates)
        good = [p for p in paths if p == self.main or os.path.isdir(os.path.join(p, "state"))]
        return good, [p for p in paths if p not in good]


def home_labels(homes):
    labels = {}
    for path in homes:
        name = os.path.basename(path)
        label = "main" if name == "firstmate" else re.sub(r"^firstmate-", "", name)
        if label in labels.values():
            label = "%s/%s" % (os.path.basename(os.path.dirname(path)), label)
        labels[path] = label
    return labels


# A forge remote (scheme://host/... or host:path), not a local path or file:.
FORGE_URL = re.compile(r"(?!file:)(?:[a-z+]+://|[^/:]{2,}:)(.+)")


@functools.lru_cache(maxsize=None)
def origin_repo(clone):
    done = subprocess.run(["git", "-C", clone, "remote", "get-url", "origin"], capture_output=True, text=True)
    m = FORGE_URL.match(done.stdout.strip())
    return re.sub(r"\.git$", "", m[1].rstrip("/").rsplit("/", 1)[-1]) if m else None


def repo_name(clone):
    """A project's one identity: its forge repo, else the clone's directory name."""
    # The .git test stops git from answering for an enclosing repository.
    found = origin_repo(clone) if os.path.exists(os.path.join(clone, ".git")) else None
    return found or os.path.basename(clone)


def home_repo(home, name):
    return repo_name(os.path.join(home, "projects", name)) if name else name


# ---------------------------------------------------------------- fleet snapshot (slow)

def find_bash():
    if sys.platform == "win32":
        candidates = [
            os.path.join(USER_HOME, "AppData", "Local", "Programs", "Git", "bin", "bash.exe"),
            r"C:\Program Files\Git\bin\bash.exe",
            r"C:\Program Files (x86)\Git\bin\bash.exe",
        ]
        for candidate in candidates:
            if os.path.isfile(candidate):
                return candidate
    return "bash"


def run_snapshot(home):
    env = {k: v for k, v in os.environ.items() if not re.match(
        r"FM_(ROOT|STATE|DATA|CONFIG|PROJECTS)_OVERRIDE$", k)}
    env["FM_HOME"] = home
    done = subprocess.run([find_bash(), os.path.join(BIN, "fm-fleet-snapshot.sh"), "--json"],
                          env=env, capture_output=True, timeout=150)
    if done.returncode != 0:
        lines = done.stderr.decode("utf-8", "replace").strip().splitlines()
        raise RuntimeError(lines[-1] if lines else "exit %d" % done.returncode)
    return json.loads(done.stdout)


class Snapshots:
    def __init__(self, homes):
        self.homes = homes
        self.data, self.errors, self.states = {}, {}, {}

    def _one(self, home):
        try:
            snap = run_snapshot(home)
        except Exception as e:
            self.errors[home] = str(e)[:200]
            return
        self.errors.pop(home, None)
        for task in snap.get("tasks") or []:
            self.steady(home, task)
        self.data[home] = snap

    def steady(self, home, task):
        """Keep the last known state for one cycle when a read comes back unknown."""
        key = (home, task.get("id"), task.get("spawn_gen"))
        cur = task.get("current_state") or {}
        last = self.states.get(key)
        if cur.get("state") == "unknown" and last and last[0].get("state") != "unknown" and not last[1]:
            kept = dict(last[0], detail="last known state; latest read: %s" % cur.get("detail"))
            task["current_state"] = kept
            self.states[key] = (kept, True)
        else:
            self.states[key] = (cur, False)

    def collect(self):
        self._one(self.homes.main)
        records = (self.data.get(self.homes.main, {}).get("secondmate_current") or {}).get("records") or []
        self.homes.secondmates = [os.path.realpath(r["home"]) for r in records
                                  if r.get("home") and not r.get("remote")]
        others = [h for h in self.homes.all()[0] if h != self.homes.main]
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(self._one, others))
        return time.time()


# ---------------------------------------------------------------- fleet files (fast)

def pipeline_dbs():
    roots = [os.environ.get("NM_HOME"), os.path.join(USER_HOME, ".no-mistakes"),
             os.path.join(USER_HOME, ".firstmate-lean", "no-mistakes")]
    paths = [os.path.join(os.path.realpath(r), "state.sqlite") for r in roots if r]
    return [p for p in dict.fromkeys(paths) if os.path.exists(p)]


def db_rows(path, sql, args=()):
    try:
        db = sqlite3.connect("file:%s?mode=ro" % path, uri=True, timeout=1)
        try:
            return db.execute(sql, args).fetchall()
        finally:
            db.close()
    except sqlite3.Error:
        return []


def pipeline(project, branch, since):
    """Review steps of the newest run for this task's branch, if it has one."""
    best = None
    for db in pipeline_dbs():
        rows = db_rows(db, "select runs.created_at, runs.id, runs.status from runs join repos on repos.id = repo_id "
                           "where branch = ? and working_path = ? and runs.created_at >= ? "
                           "order by runs.created_at desc limit 1", (branch, project, since - 60))
        if rows and (not best or rows[0][0] > best[0][0]):
            best = (rows[0], db)
    if not best:
        return [], None
    (_, run_id, status), db = best
    steps = db_rows(db, "select step_name, status from step_results where run_id = ? order by step_order", (run_id,))
    return [{"n": n, "s": s} for n, s in steps], status


def progress_steps(path):
    steps = []
    for line in read_text(path).splitlines():
        parts = line.split(None, 2)
        if len(parts) < 2 or parts[0] not in ("pending", "running", "done", "fail"):
            continue
        rest = parts[2] if len(parts) > 2 else ""
        count = re.match(r"(\d+)/(\d+)\s*", rest)
        steps.append({"s": parts[0], "n": parts[1], "d": int(count[1]) if count else 0,
                      "t": int(count[2]) if count else 0, "about": rest[count.end():] if count else rest})
    return steps


STATUS_LINE = re.compile(r"^([a-z][a-z-]*)((?:\s*\[[^\]]*\])*)\s*:\s*(.*)$")
PR_URL = re.compile(r"(?:\bPRs?\s+)?https://[^\s]+?/(?:pull|merge_requests)/(\d+)")


def last_status(path):
    for line in reversed(read_text(path, tail=8192).splitlines()):
        m = STATUS_LINE.match(line.strip())
        if m:
            at = re.search(r"\[at=(\d+)\]", m[2])
            return m[1], PR_URL.sub(r"PR #\1", m[3]), int(at[1]) if at else None
    return "", "", None


def read_meta(path):
    meta = {}
    for line in read_text(path).splitlines():
        key, sep, value = line.partition("=")
        if sep:
            meta[key] = value
    return meta


def workers(home, label, snap):
    tasks = {t.get("id"): t for t in (snap or {}).get("tasks") or []}
    out = []
    for path in sorted(glob.glob(os.path.join(glob.escape(home), "state", "*.meta"))):
        task = os.path.basename(path)[:-5]
        meta = read_meta(path)
        known = tasks.get(task) or {}
        # A snapshot taken before a relaunch describes the earlier worker.
        if (known.get("spawn_gen") or None) != (meta.get("spawn_gen") or None):
            known = {}
        cur = known.get("current_state") or {}
        spawned = re.match(r"s(\d+)\.", meta.get("spawn_gen", ""))
        spawned = int(spawned[1]) if spawned else None
        project = meta.get("project", "").rstrip("/")
        steps_review, run_status = [], None
        if project and meta.get("branch"):
            steps_review, run_status = pipeline(project, meta["branch"], spawned or 0)
        verb, note, note_at = last_status(os.path.join(home, "state", task + ".status"))
        out.append({
            "home": label, "task": task, "project": repo_name(project) if project else meta.get("kind") or "unknown",
            "title": (known.get("backlog") or {}).get("title"), "kind": meta.get("kind"),
            "model": meta.get("model"), "spawned_at": spawned,
            "state": cur.get("state"), "source": cur.get("source"), "detail": cur.get("detail"),
            "verb": verb, "note": note, "note_at": note_at,
            "steps": progress_steps(os.path.join(home, "data", task, "progress")),
            "pipe": steps_review, "run_status": run_status,
            "pr": meta.get("pr") or (known.get("pr") or {}).get("url"),
        })
    return out


def holds(home, label, snap):
    if not snap:
        return []
    prs = {t.get("id"): (t.get("pr") or {}).get("url") for t in snap.get("tasks") or []}
    out = []
    for r in (snap.get("backlog") or {}).get("records") or []:
        if not r.get("hold_bucket"):
            continue
        out.append({"home": label, "id": r.get("id"), "title": r.get("title") or r.get("id"),
                    "project": home_repo(home, r.get("repo")) or "unknown", "reason": r.get("hold_reason") or "",
                    "bucket": r["hold_bucket"], "days": r.get("hold_age_days"),
                    "pr": r.get("pr_url") or prs.get(r.get("id")),
                    "blocked_by": ", ".join(r.get("unresolved_blocker_ids") or []), "until": r.get("hold_until")})
    return out


# ---------------------------------------------------------------- usage

def encode_dir(path):
    """How Claude Code names a project directory after its working directory."""
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def stamp(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


class Usage:
    """Token counts per model call, read incrementally from local session logs."""

    def __init__(self, homes):
        self.homes = homes
        self.known = None

    def reset(self, known):
        self.known = known
        self.offsets, self.sources, self.calls = {}, {}, {}
        alternatives = "|".join(re.escape(h) for h in sorted(known, key=len, reverse=True))
        self.task_path = re.compile(r"(%s)/state/([a-z0-9][a-z0-9-]*)\.(?:inbox|status|meta)" % alternatives)

    def claude_roots(self):
        roots = [os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(USER_HOME, ".claude"),
                 os.path.join(USER_HOME, ".claude")]
        for home in self.known:
            for name in ("claude-account", "claude-accounts"):
                roots += [r for r in config_lines(home, name) if os.path.isabs(r)]
        return dict.fromkeys(os.path.realpath(r) for r in roots)

    def review_source(self, run_id):
        for db in pipeline_dbs():
            for branch, path in db_rows(db, "select branch, working_path from runs join repos "
                                            "on repos.id = repo_id where runs.id = ?", (run_id,)):
                for home in self.known:
                    if os.path.realpath(path).startswith(home + os.sep):
                        return {"home": home, "role": "review pipeline", "task": branch.split("/", 1)[-1],
                                "project": os.path.basename(path)}
        return None

    def claude_source(self, root, path):
        """Who wrote this log: {home, role, task, project}, or None for someone else."""
        if path in self.sources:
            return self.sources[path]
        parts = os.path.relpath(path, os.path.join(root, "projects")).split(os.sep)
        folder, source = parts[0], None
        mains = {encode_dir(h): h for h in self.known}
        if "subagents" in parts:
            parent = os.path.join(root, "projects", folder, parts[1] + ".jsonl")
            source = self.claude_source(root, parent)
            if source and source["home"] is None and parent not in self.offsets:
                self.read_log(parent, source, time.time())  # only to learn its task
        elif folder in mains:
            source = {"home": mains[folder], "role": "first mate", "task": None, "project": None}
        elif "-no-mistakes-worktrees-" in folder:
            source = self.review_source(folder.rsplit("-", 1)[-1])
        elif "-treehouse-" in folder:
            source = {"home": None, "role": "worker", "task": None, "project": None}
        if source:
            self.sources[path] = source
        return source

    def pi_source(self, path):
        if path not in self.sources:
            try:
                with open(path, errors="replace") as f:
                    cwd = json.loads(f.readline()).get("cwd") or ""
            except (OSError, ValueError):
                return None
            real = os.path.realpath(cwd) if cwd else ""
            source = None
            if real in self.known:
                source = {"home": real, "role": "first mate", "task": None, "project": None}
            elif "/no-mistakes/worktrees/" in cwd or "/.no-mistakes/worktrees/" in cwd:
                source = self.review_source(os.path.basename(cwd))
            elif "/.treehouse/" in cwd:
                source = {"home": None, "role": "worker", "task": None, "project": os.path.basename(cwd)}
            if not source:
                return None
            self.sources[path] = source
        return self.sources[path]

    def read_log(self, path, source, since, pi=False):
        """Parse the complete lines appended since the last read."""
        try:
            with open(path, "rb") as f:
                offset = self.offsets.get(path, 0)
                if os.fstat(f.fileno()).st_size < offset:
                    offset = 0
                f.seek(offset)
                chunk = f.read()
        except OSError:
            return
        end = chunk.rfind(b"\n") + 1
        self.offsets[path] = offset + end
        marker = '"role":"assistant"' if pi else '"type":"assistant"'
        for line in chunk[:end].decode("utf-8", "replace").split("\n"):
            if source["role"] == "worker" and source["task"] is None:
                m = self.task_path.search(line)
                if m:
                    source["home"], source["task"] = m[1], m[2]
            if marker not in line:
                continue
            try:
                record = json.loads(line)
                self.add_call(path, record, source, since, pi)
            except (ValueError, KeyError, TypeError, AttributeError):
                continue  # a record shape this reader does not know

    def add_call(self, path, record, source, since, pi):
        message = record.get("message") or {}
        usage = message.get("usage")
        if not usage or message.get("model") == "<synthetic>":
            return
        if source["project"] is None and source["role"] == "worker" and record.get("cwd"):
            source["project"] = os.path.basename(record["cwd"])
        ts = stamp(record["timestamp"])
        if ts < since:
            return
        if pi:
            key = (path, record.get("id"))
            write1 = usage.get("cacheWrite1h") or 0
            counts = (usage.get("input") or 0, usage.get("output") or 0, usage.get("cacheRead") or 0,
                      (usage.get("cacheWrite") or 0) - write1, write1)
            logged = (usage.get("cost") or {}).get("total")
        else:
            key = (message.get("id"), record.get("requestId"))
            split = usage.get("cache_creation") or {}
            counts = (usage.get("input_tokens") or 0, usage.get("output_tokens") or 0,
                      usage.get("cache_read_input_tokens") or 0,
                      split.get("ephemeral_5m_input_tokens", 0) if split
                      else usage.get("cache_creation_input_tokens") or 0,
                      split.get("ephemeral_1h_input_tokens", 0) if split else 0)
            logged = record.get("costUSD")
        if not any(counts):
            return
        usd = price(message.get("model"), *counts)
        if usd is None and logged:
            usd = logged
        self.calls[key] = (ts, source, message.get("model") or "unknown", counts, usd)

    def agy_source(self, path):
        if path in self.sources:
            return self.sources[path]
        head = read_text(path, head=65536).replace("\\", "/")
        if not head:
            return None
        source = None
        for home in sorted(self.known, key=len, reverse=True):
            h_fwd = home.replace("\\", "/")
            h_msys = re.sub(r"^([A-Za-z]):/", lambda m: "/" + m.group(1).lower() + "/", h_fwd)
            pats = (h_fwd, h_msys) if h_msys != h_fwd else (h_fwd,)
            m = re.search(
                r"(?:" + "|".join(re.escape(p) for p in pats) + r")/state/([a-z0-9][a-z0-9-]*)\.(?:inbox|status|meta)",
                head, re.IGNORECASE,
            )
            if m:
                pm = re.search(r"/projects/([A-Za-z0-9._-]+)", head)
                source = {"home": home, "role": "worker", "task": m.group(1),
                          "project": pm.group(1) if pm else None}
                break
            if any(p.lower() in head.lower() for p in pats):
                source = {"home": home, "role": "first mate", "task": None, "project": None}
                break
        if source:
            self.sources[path] = source
        return source

    def read_agy_log(self, path, source, since):
        try:
            with open(path, "rb") as f:
                offset = self.offsets.get(path, 0)
                if os.fstat(f.fileno()).st_size < offset:
                    offset = 0
                f.seek(offset)
                chunk = f.read()
        except OSError:
            return
        end = chunk.rfind(b"\n") + 1
        self.offsets[path] = offset + end
        for line in chunk[:end].decode("utf-8", "replace").split("\n"):
            if '"PLANNER_RESPONSE"' not in line:
                continue
            try:
                record = json.loads(line)
                if record.get("type") != "PLANNER_RESPONSE":
                    continue
                ts = stamp(record["created_at"])
                if ts < since:
                    continue
                counts = (record.get("input_tokens") or 0, record.get("output_tokens") or 0,
                          record.get("cache_read_tokens") or 0, 0, 0)
                if not any(counts):
                    continue
                model = record.get("model") or "unknown"
                key = (path, record.get("step_index") if record.get("step_index") is not None else ts)
                self.calls[key] = (ts, source, model, counts, price(model, *counts))
            except (ValueError, KeyError, TypeError, AttributeError):
                continue

    def scan(self, since):
        for root in self.claude_roots():
            base = os.path.join(glob.escape(root), "projects", "*")
            files = glob.glob(os.path.join(base, "*.jsonl"))
            files += glob.glob(os.path.join(base, "*", "subagents", "**", "*.jsonl"), recursive=True)
            for path in files:
                if not self.fresh(path, since):
                    continue
                source = self.claude_source(root, path)
                if source:
                    self.read_log(path, source, since)
        agent = os.environ.get("PI_CODING_AGENT_DIR") or os.path.join(USER_HOME, ".pi", "agent")
        for path in glob.glob(os.path.join(glob.escape(agent), "sessions", "*", "*.jsonl")):
            if self.fresh(path, since):
                source = self.pi_source(path)
                if source:
                    self.read_log(path, source, since, pi=True)
        agy_brain = os.environ.get("AGY_BRAIN_DIR") or os.path.join(USER_HOME, ".gemini", "antigravity-cli", "brain")
        for path in glob.glob(os.path.join(glob.escape(agy_brain), "*", ".system_generated", "logs", "transcript.jsonl")):
            if self.fresh(path, since):
                source = self.agy_source(path)
                if source:
                    self.read_agy_log(path, source, since)

    def fresh(self, path, since):
        try:
            st = os.stat(path)
        except OSError:
            return False
        return st.st_mtime >= since and st.st_size != self.offsets.get(path)

    def collect(self):
        homes = self.homes.all()[0]
        if homes != self.known:
            self.reset(homes)
        now = time.time()
        try:
            session = os.stat(os.path.join(self.homes.main, "state", ".lock")).st_mtime
        except OSError:
            session = None
        since = {"session": session, "today": datetime.now().replace(hour=0, minute=0, second=0, microsecond=0).timestamp(),
                 "5h": now - 5 * 3600, "7d": now - WEEK}
        floor = min(t for t in since.values() if t is not None)
        self.scan(floor)
        self.calls = {k: v for k, v in self.calls.items() if v[0] >= floor}
        labels = home_labels(homes)
        return {name: aggregate(self.calls.values(), start, labels) for name, start in since.items()}


def aggregate(calls, since, labels):
    rows, unpriced = {}, collections.Counter()
    for ts, source, model, counts, usd in calls:
        if since is None or ts < since or source["home"] is None:
            continue
        key = (labels[source["home"]], source["role"], source["task"], model,
               home_repo(source["home"], source["project"]))
        row = rows.get(key)
        if row is None:
            row = rows[key] = dict(zip(("home", "role", "task", "model", "project"), key),
                                   calls=0, inp=0, out=0, read=0, write=0, usd=0.0, unpriced=0)
        row["calls"] += 1
        row["inp"] += counts[0]
        row["out"] += counts[1]
        row["read"] += counts[2]
        row["write"] += counts[3] + counts[4]
        if usd is None:
            row["unpriced"] += 1
            unpriced[model] += 1
        else:
            row["usd"] += usd
    return {"since": since, "rows": list(rows.values()), "unpriced": dict(unpriced)}


# ---------------------------------------------------------------- machine

# The machine is strained at CPU or memory use at or above these percents, a
# 1-minute load above the core count, swap at or above this share of memory,
# or macOS's own memory-pressure warning.
CPU_STRAINED, MEM_STRAINED, SWAP_STRAINED = 90, 90, 0.25
PROC = os.environ.get("FM_DASHBOARD_PROC", "/proc")  # tests point this at a fixture
GB = 1 << 30


def command(*args):
    return subprocess.run(args, capture_output=True, text=True, timeout=10).stdout


class Machine:
    def __init__(self):
        self.last_cpu = None

    def cpu(self):  # percent busy across all cores
        stat = os.path.join(PROC, "stat")
        if os.path.exists(stat):
            ticks = [int(x) for x in read_text(stat).split("\n", 1)[0].split()[1:9]]
            now = (ticks[3] + ticks[4], sum(ticks))  # idle + iowait, total
            last, self.last_cpu = self.last_cpu, now
            idle, total = (now[0] - last[0], now[1] - last[1]) if last and now[1] > last[1] else now
            return 100.0 * (total - idle) / total if total else 0.0
        if sys.platform == "win32":
            import ctypes
            class FILETIME(ctypes.Structure):
                _fields_ = [("dwLowDateTime", ctypes.c_uint32), ("dwHighDateTime", ctypes.c_uint32)]
            idle_t, kern_t, user_t = FILETIME(), FILETIME(), FILETIME()
            if ctypes.windll.kernel32.GetSystemTimes(ctypes.byref(idle_t), ctypes.byref(kern_t), ctypes.byref(user_t)):
                to_int = lambda ft: (ft.dwHighDateTime << 32) | ft.dwLowDateTime
                idle_v = to_int(idle_t)
                total_v = to_int(kern_t) + to_int(user_t)
                now = (idle_v, total_v)
                last, self.last_cpu = self.last_cpu, now
                idle, total = (now[0] - last[0], now[1] - last[1]) if last and now[1] > last[1] else now
                return max(0.0, min(100.0, 100.0 * (total - idle) / total)) if total else 0.0
            return 0.0
        busy = sum(float(x) for x in command("ps", "-A", "-o", "%cpu=").split())
        return min(100.0, busy / (os.cpu_count() or 1))

    def memory(self):  # used, total, swap used, swap total, kernel pressure warning
        meminfo = os.path.join(PROC, "meminfo")
        if os.path.exists(meminfo):
            m = {k: int(v.split()[0]) * 1024 for k, v in (line.split(":", 1) for line in read_text(meminfo).splitlines() if ":" in line)}
            return m["MemTotal"] - m["MemAvailable"], m["MemTotal"], m["SwapTotal"] - m["SwapFree"], m["SwapTotal"], False
        if sys.platform == "win32":
            import ctypes
            class MEMORYSTATUSEX(ctypes.Structure):
                _fields_ = [
                    ("dwLength", ctypes.c_uint32),
                    ("dwMemoryLoad", ctypes.c_uint32),
                    ("ullTotalPhys", ctypes.c_uint64),
                    ("ullAvailPhys", ctypes.c_uint64),
                    ("ullTotalPageFile", ctypes.c_uint64),
                    ("ullAvailPageFile", ctypes.c_uint64),
                    ("ullTotalVirtual", ctypes.c_uint64),
                    ("ullAvailVirtual", ctypes.c_uint64),
                    ("ullAvailExtendedVirtual", ctypes.c_uint64),
                ]
            ms = MEMORYSTATUSEX(dwLength=ctypes.sizeof(MEMORYSTATUSEX))
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(ms)):
                used = ms.ullTotalPhys - ms.ullAvailPhys
                swap_total = max(0, ms.ullTotalPageFile - ms.ullTotalPhys)
                swap_used = max(0, (ms.ullTotalPageFile - ms.ullAvailPageFile) - used)
                return used, ms.ullTotalPhys, swap_used, swap_total, False
            return 0, 1, 0, 0, False
        vm = command("vm_stat")
        page = int(re.search(r"page size of (\d+)", vm).group(1))
        n = {k: int(v) for k, v in re.findall(r"^\"?([^:\n\"]+)\"?:\s+(\d+)\.$", vm, re.M)}
        used = (n["Anonymous pages"] - n["Pages purgeable"] + n["Pages wired down"] + n["Pages occupied by compressor"]) * page
        swap = {k: float(v) * (GB if u == "G" else 1 << 20) for k, v, u in
                re.findall(r"(total|used) = ([\d.]+)([MG])", command("sysctl", "-n", "vm.swapusage"))}
        level = command("sysctl", "-n", "kern.memorystatus_vm_pressure_level").strip()  # 1 normal, 2 warn, 4 critical
        return used, int(command("sysctl", "-n", "hw.memsize")), swap.get("used", 0), swap.get("total", 0), level not in ("", "1")

    def collect(self):
        cpu, cores = self.cpu(), os.cpu_count() or 1
        used, total, swap, swap_total, pressure = self.memory()
        loadavg = os.path.join(PROC, "loadavg")
        if os.path.exists(loadavg):
            load = [float(x) for x in read_text(loadavg).split()[:3]]
        elif hasattr(os, "getloadavg"):
            load = list(os.getloadavg())
        else:
            load = [0.0, 0.0, 0.0]
        strained = [why for hit, why in (
            (cpu >= CPU_STRAINED, "CPU %d%% busy" % cpu),
            (load[0] > cores, "load %.1f on %d cores" % (load[0], cores)),
            (used >= total * MEM_STRAINED / 100, "memory %d%% used" % (100 * used / total)),
            (pressure, "macOS reports memory pressure"),
            (swap >= total * SWAP_STRAINED, "%.1f GB in swap" % (swap / GB))) if hit]
        return {"cpu": round(cpu, 1), "load": load, "cores": cores, "mem_used": used, "mem_total": total,
                "swap_used": swap, "swap_total": swap_total, "strained": strained}


# ---------------------------------------------------------------- artifacts

HEADER_KEYS = ("title", "date", "project", "tags", "summary")
MD_HEADER = re.compile(r"\A---[ \t]*\n(.*?\n)---[ \t]*(?:\n|\Z)", re.S)
HTML_HEADER = re.compile(r"\A\s*<!--[ \t]*artifact[ \t]*\n(.*?)-->[ \t]*\n?", re.S)
BACKLOG_REPO = re.compile(r"^- \[.\] (\S+) - .*\(repo: ([^)]+)\)", re.M)


def parse_header(text, html):
    """(fields, body) of an artifact: the header block's known keys and the text after it."""
    m = (HTML_HEADER if html else MD_HEADER).match(text)
    if not m:
        return {}, text
    fields = {}
    for line in m[1].splitlines():
        key, sep, value = line.partition(":")
        if sep and key.strip().lower() in HEADER_KEYS:
            fields[key.strip().lower()] = value.strip().strip("\"'")
    if "tags" in fields:
        words = re.split(r"[,\s]+", fields["tags"].strip("[]"))
        fields["tags"] = list(dict.fromkeys(w.lstrip("#").lower() for w in words if w.lstrip("#")))
    return fields, text[m.end():]


def artifact_paths(home):
    """(path, task id or None) for every candidate file in a home's data directory."""
    data = os.path.join(glob.escape(home), "data")
    for path in glob.glob(os.path.join(data, "artifacts", "**", "*"), recursive=True):
        if path.endswith((".md", ".html")):
            yield path, None
    for path in glob.glob(os.path.join(data, "*", "report.md")) + glob.glob(os.path.join(data, "*", "*.html")):
        task = os.path.basename(os.path.dirname(path))
        if task != "artifacts":
            yield path, task


def artifact_repos(home):
    return {m[1]: m[2].strip() for name in ("backlog.md", "done-archive.md")
            for m in BACKLOG_REPO.finditer(read_text(os.path.join(home, "data", name)))}


def artifacts(homes, labels):
    """One record per indexed artifact, newest first. The id is what the server accepts back."""
    out = []
    for home in homes:
        data = os.path.realpath(os.path.join(home, "data"))
        repos = artifact_repos(home)
        for path, task in artifact_paths(home):
            real = os.path.realpath(path)
            if not os.path.isfile(real) or not real.startswith(data + os.sep):
                continue
            html = real.endswith(".html")
            fields, body = parse_header(read_text(real, head=16384), html)
            title = re.search(r"<title>([^<]+)</title>" if html else r"^#[ \t]+(.+)$", body, re.M | re.I)
            mtime = os.path.getmtime(real)
            date = fields.get("date", "")
            if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date):
                date = time.strftime("%Y-%m-%d", time.localtime(mtime))
            project = fields.get("project") or (home_repo(home, repos.get(task)) if task else None) or "general"
            tags = fields.get("tags") or ([("board" if html else "scout")] if task else [])
            out.append({"id": "%s/%s" % (labels[home], os.path.relpath(path, os.path.join(home, "data")).replace("\\", "/")),
                        "home": labels[home], "kind": "html" if html else "md", "date": date, "mtime": mtime,
                        "title": fields.get("title") or (title[1].strip() if title else os.path.splitext(os.path.basename(path))[0]),
                        "project": project, "tags": tags, "summary": fields.get("summary", ""), "path": real})
    return sorted(out, key=lambda a: (a["date"], a["mtime"]), reverse=True)


# ---------------------------------------------------------------- schedules

def schedules(homes, labels, snapshots):
    """Schedule records, each home's timer status (only for a home that has schedules) and dated holds."""
    rows, timers, wakes = [], [], []
    for home in homes:
        found = schedule.load(home)
        for r in found:
            scope = r.get("scope") or ""
            rows.append(dict(r, home=labels[home], run=None, project=scope[8:] if scope.startswith("project:") else "firstmate"))
        if found:
            timers.append({"home": labels[home], "status": schedule.timer_status(home)})
        wakes += [h for h in holds(home, labels[home], snapshots.data.get(home)) if h["bucket"] == "dated"]
    return {"schedules": rows, "timers": timers, "wakes": sorted(wakes, key=lambda h: h["until"] or "")}


# ---------------------------------------------------------------- server

class Dashboard:
    def __init__(self, main):
        self.homes = Homes(main)
        self.snapshots = Snapshots(self.homes)
        self.snapshot = Cached(self.snapshots.collect, SNAPSHOT_TTL)
        self.usage = Cached(Usage(self.homes).collect, USAGE_TTL)
        self.machine = Cached(Machine().collect, MACHINE_TTL)

    def state(self):
        snapshot_at = self.snapshot.get()
        homes, missing = self.homes.all()
        labels = home_labels(homes)
        errors = ["%s is not a firstmate home" % p for p in missing]
        cards, held = [], []
        for home in homes:
            snap = self.snapshots.data.get(home)
            cards += workers(home, labels[home], snap)
            held += holds(home, labels[home], snap)
            if home in self.snapshots.errors:
                errors.append("%s home: state read failed (%s)" % (labels[home], self.snapshots.errors[home]))
        usage, machine = self.usage.get(), self.machine.get()
        for cached in (self.snapshot, self.usage, self.machine):
            if cached.error:
                errors.append(cached.error)
        return {"now": time.time(), "snapshot_at": snapshot_at, "homes": [labels[h] for h in homes],
                "unread_homes": [labels[h] for h in homes if h not in self.snapshots.data],
                "workers": cards, "holds": held, "usage": usage, "machine": machine, "errors": errors}

    def artifacts(self):
        homes, _ = self.homes.all()
        return artifacts(homes, home_labels(homes))

    def schedules(self):
        homes, _ = self.homes.all()
        return schedules(homes, home_labels(homes), self.snapshots)

    def artifact(self, ident):
        """The indexed artifact with this id, or None: nothing else is ever read."""
        return next((a for a in self.artifacts() if a["id"] == ident), None)


def make_handler(dashboard, hosts):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            # A foreign Host means another web page reached us through DNS rebinding.
            if self.headers.get("Host") not in hosts:
                return self.reply(403, "text/plain", "forbidden host\n")
            path, _, query = self.path.partition("?")
            ident = urllib.parse.parse_qs(query).get("id", [""])[0]
            if path == "/":
                return self.reply(200, "text/html", read_text(os.path.join(BIN, "fm-dashboard.html")))
            if path == "/api/state":
                return self.reply(200, "application/json", json.dumps(dashboard.state()))
            if path == "/api/artifacts":
                return self.reply(200, "application/json", json.dumps(
                    [{k: v for k, v in a.items() if k != "path"} for a in dashboard.artifacts()]))
            if path == "/api/schedules":
                return self.reply(200, "application/json", json.dumps(dashboard.schedules()))
            if path in ("/api/artifact", "/artifact/raw"):
                found = dashboard.artifact(ident)
                if not found:
                    return self.reply(404, "text/plain", "not found\n")
                text = read_text(found["path"])
                if path == "/artifact/raw":  # sandboxed frame, no dashboard origin; network only for jsDelivr styles and scripts
                    return self.reply(200, "text/html", parse_header(text, True)[1],
                                      "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline' https://cdn.jsdelivr.net; "
                                      "style-src 'unsafe-inline' https://cdn.jsdelivr.net; img-src data:; font-src data:; frame-ancestors 'self'")
                meta = {k: v for k, v in found.items() if k != "path"}
                return self.reply(200, "application/json", json.dumps(dict(meta, body=parse_header(text, found["kind"] == "html")[1])))
            if path == "/api/ping":
                return self.reply(200, "text/plain", "firstmate-dashboard %d %s\n" % (os.getpid(), dashboard.homes.main))
            return self.reply(404, "text/plain", "not found\n")

        def reply(self, code, kind, body, csp=None):
            data = body.encode("utf-8", "replace")
            self.send_response(code)
            self.send_header("Content-Type", kind + "; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", csp or "default-src 'none'; script-src 'unsafe-inline'; "
                             "style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-src 'self'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    return Handler


def main():
    parser = argparse.ArgumentParser(description="Serve the firstmate dashboard on 127.0.0.1.")
    parser.add_argument("--port", type=int, default=8770)
    parser.add_argument("--detach", action="store_true", help="leave the caller's process group")
    args = parser.parse_args()
    if args.detach and hasattr(os, "setsid"):
        try:
            os.setsid()
        except OSError:
            pass
    dashboard = Dashboard(os.environ.get("FM_HOME") or ROOT)
    hosts = {"127.0.0.1:%d" % args.port, "localhost:%d" % args.port}
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(dashboard, hosts))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
