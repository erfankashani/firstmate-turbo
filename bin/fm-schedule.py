#!/usr/bin/env python3
"""The scheduled-jobs core: schedule files, the due rule, the shared tick and the timer.

Called by bin/fm-schedule.sh and imported (read-only functions only) by
bin/fm-dashboard.py, so the tab and the runner share one parser and one due rule.
docs/configuration.md ("Schedules") owns the file format and the job contract.
"""
import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta

sys.dont_write_bytecode = True
BIN = os.path.dirname(os.path.realpath(__file__))
ROOT = os.path.dirname(BIN)
DAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
HOURLY_GAP = 3000   # seconds: two ticks closer than this never run an hourly job twice
JOB_TIMEOUT = 900   # seconds a job may run before the tick records an error and moves on
KEYS = ("summary", "scope", "cadence", "enabled", "run")
NAME = re.compile(r"[a-z0-9][a-z0-9._-]*")


def now():
    return int(os.environ.get("FM_SCHEDULE_NOW") or time.time())


OVERRIDES = False  # the CLI honors FM_CONFIG_OVERRIDE and FM_STATE_OVERRIDE; the dashboard, reading many homes, never does


def dirs(home):
    env = os.environ if OVERRIDES else {}
    return (env.get("FM_CONFIG_OVERRIDE") or os.path.join(home, "config")) + "/schedules", \
           (env.get("FM_STATE_OVERRIDE") or os.path.join(home, "state")) + "/schedules"


def projects(home):
    try:
        with open(os.path.join(home, "data", "projects.md"), encoding="utf-8", errors="replace") as f:
            return {m[1] for m in re.finditer(r"^- (\S+)", f.read(), re.M)}
    except OSError:
        return set()


def parse(path, known):
    """(settings, error): every key=value line of one schedule file, validated."""
    s = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                m = re.match(r"\s*([A-Za-z_][\w-]*)\s*=\s*(.*?)\s*$", line)
                if m:
                    s[m[1]] = m[2]
    except (OSError, UnicodeDecodeError) as e:
        return {}, "unreadable: %s" % e
    for k in ("cadence", "run"):
        if not s.get(k):
            return s, "missing %s=" % k
    if not (s["cadence"] in ("hourly", "daily") or s["cadence"] in ["weekly:" + d for d in DAYS]):
        return s, "cadence must be hourly, daily or weekly:<Mon..Sun>, not %r" % s["cadence"]
    s.setdefault("scope", "firstmate")
    if s["scope"] != "firstmate" and not (s["scope"].startswith("project:") and s["scope"][8:] in known):
        return s, "scope must be firstmate or project:<registered project>, not %r" % s["scope"]
    if s.setdefault("enabled", "yes") not in ("yes", "no"):
        return s, "enabled must be yes or no, not %r" % s["enabled"]
    return s, None


def last_run(state, name):
    """{'at': epoch, 'decision': ..., 'reason': ...} of the last attempt, or None."""
    try:
        with open(os.path.join(state, name + ".last"), encoding="utf-8") as f:
            at, decision, reason = (f.read().strip().split(" ", 2) + ["", ""])[:3]
        return {"at": int(at), "decision": decision, "reason": reason}
    except (OSError, ValueError):
        return None


def period_start(cadence, t):
    """Epoch from which a run counts for this cadence's current period."""
    if cadence == "hourly":
        return t - HOURLY_GAP
    d = datetime.fromtimestamp(t).replace(hour=0, minute=0, second=0, microsecond=0)
    if cadence != "daily":
        d -= timedelta(days=(d.weekday() - DAYS.index(cadence[7:])) % 7)
    return int(d.timestamp())


def due(cadence, last, t):
    """Due when nothing counted yet this period: any attempt for hourly, a completed run otherwise."""
    counts = last and (cadence == "hourly" or last["decision"] == "run")
    return not (counts and last["at"] >= period_start(cadence, t))


def next_run(cadence, last, t):
    """Approximate epoch of the next attempt: the next tick when due now, else the next period."""
    if due(cadence, last, t):
        return t
    if cadence == "hourly":
        return last["at"] + HOURLY_GAP
    d = datetime.fromtimestamp(period_start(cadence, t)) + timedelta(days=1 if cadence == "daily" else 7)
    return int(d.timestamp())


def load(home):
    """One record per file in config/schedules, a malformed file as an error record."""
    conf, state = dirs(home)
    known, out = projects(home), []
    for name in sorted(os.listdir(conf)) if os.path.isdir(conf) else []:
        path = os.path.join(conf, name)
        if name.startswith(".") or not os.path.isfile(path):
            continue
        if not NAME.fullmatch(name):
            out.append({"name": name, "error": "file name must be lowercase letters, digits, dot, dash or underscore"})
            continue
        s, error = parse(path, known)
        rec = {"name": name, "summary": s.get("summary", ""), "scope": s.get("scope", ""), "cadence": s.get("cadence", ""),
               "enabled": s.get("enabled") == "yes", "run": s.get("run", ""), "last": last_run(state, name), "error": error}
        if not error:
            t = now()
            rec["due"] = rec["enabled"] and due(rec["cadence"], rec["last"], t)
            rec["next"] = next_run(rec["cadence"], rec["last"], t) if rec["enabled"] else None
        out.append(rec)
    return out


# ---------------------------------------------------------------- the shared timer

def label(home):
    if sys.platform == "win32":
        return "Firstmate-Schedule-" + hashlib.sha1(home.encode()).hexdigest()[:10]
    return "com.firstmate.schedule." + hashlib.sha1(home.encode()).hexdigest()[:10]


def find_bash():
    if sys.platform != "win32":
        return "bash"
    candidates = [
        os.path.join(os.environ.get("USERPROFILE", ""), "AppData", "Local", "Programs", "Git", "bin", "bash.exe"),
        r"C:\Program Files\Git\bin\bash.exe",
        r"C:\Program Files (x86)\Git\bin\bash.exe",
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    found = shutil.which("bash")
    if found and not found.lower().endswith(r"\system32\bash.exe"):
        return found
    return "bash"


def plist_path(home):
    return os.path.join(os.environ.get("FM_LAUNCHD_DIR") or os.path.expanduser("~/Library/LaunchAgents"), label(home) + ".plist")


def timer_status(home):
    """Read-only: 'running', 'not loaded' (plist/task disabled), 'not installed' or 'unsupported'."""
    if sys.platform == "win32":
        try:
            done = subprocess.run(["schtasks", "/Query", "/TN", label(home), "/FO", "LIST"],
                                  capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            return "unsupported"
        if done.returncode != 0:
            return "not installed"
        if re.search(r"(?im)^Status:\s*Disabled\b", done.stdout):
            return "not loaded"
        return "running"
    if sys.platform != "darwin":
        return "unsupported"
    if not os.path.isfile(plist_path(home)):
        return "not installed"
    try:
        done = subprocess.run(["launchctl", "print", "gui/%d/%s" % (os.getuid(), label(home))], capture_output=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return "not loaded"
    return "running" if done.returncode == 0 else "not loaded"


def render_plist(home):
    with open(os.path.join(ROOT, "docs", "examples", "schedule-launchd.plist"), encoding="utf-8") as f:
        text = f.read()
    for key, value in (("@LABEL@", label(home)), ("@CODE_ROOT@", ROOT), ("@FM_HOME@", home), ("@PATH@", os.environ.get("PATH", ""))):
        text = text.replace(key, value)
    return text


def launchctl(*args):
    return subprocess.run(["launchctl", *args], capture_output=True, text=True)


def install(home):
    if sys.platform != "darwin":
        sys.exit("fm-schedule: launchd is macOS only")
    path = plist_path(home)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(render_plist(home))
    launchctl("bootout", "gui/%d/%s" % (os.getuid(), label(home)))
    done = launchctl("bootstrap", "gui/%d" % os.getuid(), path)
    if done.returncode:
        sys.exit("fm-schedule: launchctl could not load %s: %s" % (path, done.stderr.strip()))
    print("installed: " + path)


def uninstall(home):
    launchctl("bootout", "gui/%d/%s" % (os.getuid(), label(home)))
    path = plist_path(home)
    if os.path.exists(path):
        os.remove(path)
    print("uninstalled: " + path)


def win_runner_path(home):
    return os.path.normpath(os.path.join(dirs(home)[1], "run-tick.ps1"))


def install_windows(home):
    if sys.platform != "win32":
        sys.exit("fm-schedule: Windows Task Scheduler is Windows only")
    bash_bin = find_bash()
    sched_sh = os.path.join(BIN, "fm-schedule.sh").replace("\\", "/")
    home_posix = home.replace("\\", "/")
    runner = win_runner_path(home)
    os.makedirs(os.path.dirname(runner), exist_ok=True)
    with open(runner, "w", encoding="utf-8") as f:
        f.write("$env:FM_HOME = '%s'\n" % home_posix.replace("'", "''"))
        f.write("& '%s' '%s' tick\n" % (bash_bin.replace("'", "''"), sched_sh.replace("'", "''")))
    task_name = label(home)
    ps_reg = (
        "$a = New-ScheduledTaskAction -Execute 'powershell.exe' "
        "-Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%s\"'; "
        "$t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) "
        "-RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days 3650); "
        "$s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable; "
        "Register-ScheduledTask -TaskName '%s' -Action $a -Trigger $t -Settings $s -Force | Out-Null"
    ) % (runner.replace("'", "''"), task_name.replace("'", "''"))
    done = subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps_reg],
        capture_output=True, text=True,
    )
    if done.returncode:
        sys.exit("fm-schedule: Register-ScheduledTask failed for %s: %s" % (task_name, (done.stderr or done.stdout).strip()))
    print("installed: " + task_name)


def uninstall_windows(home):
    if sys.platform != "win32":
        sys.exit("fm-schedule: Windows Task Scheduler is Windows only")
    task_name = label(home)
    subprocess.run(["schtasks", "/Delete", "/TN", task_name, "/F"], capture_output=True, text=True)
    runner = win_runner_path(home)
    if os.path.exists(runner):
        os.remove(runner)
    print("uninstalled: " + task_name)


def install_timer(home):
    if sys.platform == "darwin":
        install(home)
    elif sys.platform == "win32":
        install_windows(home)
    else:
        sys.exit("fm-schedule: no OS timer installer for %s" % sys.platform)


def uninstall_timer(home):
    if sys.platform == "darwin":
        uninstall(home)
    elif sys.platform == "win32":
        uninstall_windows(home)
    else:
        sys.exit("fm-schedule: no OS timer installer for %s" % sys.platform)


# ---------------------------------------------------------------- the tick

def attempt(home, rec):
    """Run one job. A line `decision: skip - <reason>` on its output records a skip, any other exit 0 a run."""
    env = dict(os.environ, FM_HOME=home, PATH=BIN + os.pathsep + os.environ.get("PATH", ""))
    try:
        done = subprocess.run([find_bash(), "-c", rec["run"]], cwd=home, env=env, capture_output=True, text=True, timeout=JOB_TIMEOUT)
    except subprocess.TimeoutExpired:
        return "error", "timed out after %ds" % JOB_TIMEOUT
    except OSError as e:
        return "error", str(e)
    lines = [ln.strip() for ln in (done.stdout + done.stderr).splitlines() if ln.strip()]
    if done.returncode:
        return "error", ("exit %d: %s" % (done.returncode, lines[-1] if lines else "no output"))[:200]
    decision = [ln[10:] for ln in done.stdout.splitlines() if ln.startswith("decision: ")]
    m = re.match(r"(\w+) - (.*)", decision[-1]) if decision else None
    return ("skip" if m and m[1] == "skip" else "run"), (m[2] if m else decision[-1] if decision else "ok")[:200]


def record(state, name, decision, reason):
    os.makedirs(state, exist_ok=True)
    tmp = os.path.join(state, name + ".last.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("%d %s %s\n" % (now(), decision, " ".join(reason.split())))
    os.replace(tmp, os.path.join(state, name + ".last"))


def tick(home, dry):
    state = dirs(home)[1]
    for rec in load(home):
        name = rec["name"]
        if rec["error"]:
            print("%s: error - %s" % (name, rec["error"]))
        elif not rec["enabled"]:
            print("%s: disabled" % name)
        elif not rec["due"]:
            print("%s: not due" % name)
        elif dry:
            print("%s: due - would run: %s" % (name, rec["run"]))
        else:
            decision, reason = attempt(home, rec)
            record(state, name, decision, reason)
            print("%s: %s - %s" % (name, decision, reason))


def when(epoch):
    return datetime.fromtimestamp(epoch).strftime("%Y-%m-%d %H:%M") if epoch else "-"


def show(home):
    print("timer: %s (%s)" % (timer_status(home), label(home)))
    for r in load(home):
        if r["error"]:
            print("%-14s ERROR %s" % (r["name"], r["error"]))
            continue
        last = "%s %s: %s" % (when(r["last"]["at"]), r["last"]["decision"], r["last"]["reason"]) if r["last"] else "never run"
        print("%-14s %-3s %-9s %-24s %s | last %s | %s" % (r["name"], "on" if r["enabled"] else "off", r["cadence"], r["scope"],
              "due now" if r["due"] else "next " + when(r["next"]), last, r["summary"]))


def main():
    p = argparse.ArgumentParser(description="Shared scheduler: run due jobs from config/schedules/ (docs/configuration.md \"Schedules\").")
    p.add_argument("command", choices=[
        "tick", "list", "install-timer", "uninstall-timer",
        "install-launchd", "uninstall-launchd", "install-windows", "uninstall-windows",
    ])
    p.add_argument("--dry-run", action="store_true", help="tick: say what is due without running or recording anything")
    args = p.parse_args()
    home = os.environ.get("FM_HOME")
    if not home:
        sys.exit("fm-schedule: set FM_HOME")
    home = os.path.realpath(home)
    global OVERRIDES
    OVERRIDES = True
    {
        "tick": lambda: tick(home, args.dry_run),
        "list": lambda: show(home),
        "install-timer": lambda: install_timer(home),
        "uninstall-timer": lambda: uninstall_timer(home),
        "install-launchd": lambda: install(home),
        "uninstall-launchd": lambda: uninstall(home),
        "install-windows": lambda: install_windows(home),
        "uninstall-windows": lambda: uninstall_windows(home),
    }[args.command]()


if __name__ == "__main__":
    main()
