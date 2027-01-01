#!/usr/bin/python3
"""Docker server only, hourly: checks how old the newest Authentik and Kopia backups are.

Writes the answer for homelab-report.py. It needs root for "docker exec"; the report itself doesn't.
"""
import datetime
import json
import os
import subprocess
import sys
import time

LIMIT = 26  # hours. Authentik runs daily at 3:30 AM, Kopia twice a day.
AUTHENTIK = "/mnt/HDDs/authentik/backups"
OUT = "/run/homelab-backups/status.json"


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True, timeout=60).stdout


def judge(newest):
    if newest is None:
        return "no backup found"
    hours = (time.time() - newest) / 3600
    return "ok" if hours <= LIMIT else f"last good backup was {hours:.0f} hours ago"


def authentik():
    # A separate process with a time limit, so an unreachable NAS can't hang this check.
    lines = run("find", AUTHENTIK, "-maxdepth", "1", "-name", "authentik-db.*.sql.gz.enc", "-size", "+1M", "-printf", "%T@\n")
    return judge(max(map(float, lines.split()), default=None))


def kopia():
    snapshots = json.loads(run("docker", "exec", "kopia", "kopia", "snapshot", "list", "--all", "--json"))
    good = [
        # Kopia gives nanoseconds, which Python doesn't read: keep whole seconds.
        datetime.datetime.fromisoformat(s["endTime"][:19] + "+00:00").timestamp()
        for s in snapshots
        if not s.get("incomplete") and s["stats"].get("errorCount", 0) == 0
    ]
    return judge(max(good, default=None))


def main():
    status = {}
    for name, check in (("authentik_backup", authentik), ("kopia_backup", kopia)):
        try:
            status[name] = check()
        except subprocess.TimeoutExpired:
            status[name] = "no answer within a minute"
        except Exception as error:
            status[name] = f"check failed: {type(error).__name__}"
    if "--print" in sys.argv:
        print(json.dumps(status))
        return
    with open(OUT + ".new", "w", encoding="utf-8") as f:
        json.dump(status, f)
    os.chmod(OUT + ".new", 0o644)
    os.replace(OUT + ".new", OUT)


if __name__ == "__main__":
    main()
