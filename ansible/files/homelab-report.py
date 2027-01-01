#!/usr/bin/python3
"""Answers one HTTP request with this server's health, as JSON. Each value is "ok" or says what's wrong.

systemd starts it for each connection (homelab-report.socket). It only reads, and Gatus asks for it.
"""
import glob
import json
import os
import sys
import time

HOUR = 3600
DAY = 24 * HOUR
APT = "/var/lib/apt/periodic"
BACKUPS = "/run/homelab-backups/status.json"  # only on the Docker server


def age(path):
    """Seconds since the file changed, or None if it doesn't exist."""
    try:
        return max(0, time.time() - os.stat(path).st_mtime)
    except FileNotFoundError:
        return None


def updates():
    # apt touches these only after a run that worked. Package lists can be up to 2 days apart.
    for stamp, limit, what in (("upgrade-stamp", 30, "security updates"), ("update-stamp", 50, "update list")):
        old = age(f"{APT}/{stamp}")
        if old is None:
            return f"{what}: no finished run yet"
        if old > limit * HOUR:
            return f"{what}: last finished {old / HOUR:.0f} hours ago"
    return "ok"


def disk():
    full = []
    for path in ("/", "/boot"):
        s = os.statvfs(path)
        used = s.f_blocks - s.f_bfree
        percent = 100 * used / (used + s.f_bavail)
        if percent >= 85:
            full.append(f"{path} is {percent:.0f}% full")
    return ", ".join(full) or "ok"


def restart():
    """A newer kernel that has waited more than 7 days for a restart."""
    running = f"/var/lib/dpkg/info/linux-image-{os.uname().release}.list"
    if not os.path.exists(running):
        return "ok"  # not a Debian kernel package, nothing to compare
    since = os.stat(running).st_mtime
    newer = [
        os.stat(f).st_mtime
        for f in glob.glob("/var/lib/dpkg/info/linux-image-[0-9]*-amd64.list")
        if os.stat(f).st_mtime > since + HOUR
    ]
    if newer and time.time() - min(newer) > 7 * DAY:
        return f"new kernel waiting {(time.time() - min(newer)) / DAY:.0f} days"
    return "ok"


def backups():
    old = age(BACKUPS)
    if old is None or old > 3 * HOUR:
        return dict.fromkeys(("authentik_backup", "kopia_backup"), "the backup check itself isn't running")
    with open(BACKUPS, encoding="utf-8") as f:
        return json.load(f)


def report():
    result = {}
    for name, check in (("updates", updates), ("disk", disk), ("restart", restart)):
        try:
            result[name] = check()
        except Exception as error:  # a broken check must show up as a problem
            result[name] = f"check failed: {type(error).__name__}"
    if os.path.isdir(os.path.dirname(BACKUPS)):
        try:
            result.update(backups())
        except Exception as error:
            result["authentik_backup"] = result["kopia_backup"] = f"check failed: {type(error).__name__}"
    return result


if __name__ == "__main__":
    if "--print" in sys.argv:
        print(json.dumps(report()))
        sys.exit()
    # Read the request up to its blank line; what it asks for doesn't matter.
    while sys.stdin.buffer.readline(4096).strip():
        pass
    body = json.dumps(report()).encode()
    head = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n"
    sys.stdout.buffer.write(head.encode() + body)
