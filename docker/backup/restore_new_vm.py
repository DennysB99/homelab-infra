#!/usr/bin/env python3
"""On a new Docker host, brings back the newest Kopia backup of the app data.

Runs as root on the Docker host during the media deploy (terraform/main.tf), before any app
starts. The Kopia compose file comes in as COMPOSE and holds the repository password.
  - Connects Kopia to the backups on the NAS if it isn't connected yet. Without this, a new VM
    would never make backups again.
  - If the app data folder is missing or empty, restores the newest backup and checks its
    databases. The folder only gets its real name once everything passed.
  - If there's any app data, leaves it alone.
Any problem stops the apply, so apps never start empty or with old settings by accident.
"""
import json
import os
import shutil
import sqlite3
import subprocess
import sys

DATA = os.environ.get("DOCKER_DATA", "/var/lib/docker-data")
KOPIA = os.environ.get("KOPIA_DIR", "/var/lib/kopia")
COMPOSE = os.environ["COMPOSE"]
PARTIAL = f"{DATA}.restoring"
# The name the existing backups, their schedule and their rules are saved under.
# The host is an old container's ID, not a secret.
SOURCE_USER = "root"
SOURCE_HOST = "35999eb04567"  # pragma: allowlist secret
SOURCE_PATH = "/app/data"
# Plex's databases need Plex's own SQLite, so Python can't check them.
NEEDS_OWN_SQLITE = ("no such collation sequence", "no such module", "unknown tokenizer")


def compose(*args, capture=False):
    return subprocess.run(
        ["docker", "compose", "-p", "kopia-setup", "-f", COMPOSE, *args],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE if capture else None,
        text=True,
    )


def kopia(*args, mounts=(), capture=False):
    volumes = [part for mount in mounts for part in ("-v", mount)]
    result = compose(
        "run", "--rm", "-T", "--no-deps", *volumes, "kopia", "--no-auto-maintenance", *args,
        capture=capture,
    )
    if result.returncode:
        sys.exit(f"❌ kopia {args[0]} {args[1]} failed. No app was started.")
    return result.stdout


def connect():
    if os.path.exists(f"{KOPIA}/config/repository.config"):
        return
    print("🔌 Connecting Kopia to the backups on the NAS...", flush=True)
    kopia(
        "repository", "connect", "filesystem", "--path=/app/backup-target",
        f"--override-username={SOURCE_USER}", f"--override-hostname={SOURCE_HOST}",
    )


def newest_snapshot():
    snapshots = [
        s for s in json.loads(kopia("snapshot", "list", "--all", "--json", capture=True))
        if s["source"] == {"host": SOURCE_HOST, "userName": SOURCE_USER, "path": SOURCE_PATH}
        and not s.get("incomplete")
    ]
    if not snapshots:
        sys.exit("❌ Kopia has no backup of the app data. No app was started.")
    return max(snapshots, key=lambda s: s["startTime"])


def is_database(path):
    with open(path, "rb") as f:
        return f.read(16) == b"SQLite format 3\0"


def check_databases(folder):
    checked, skipped, broken = 0, [], []
    # Listed first: opening a database tidies away the -wal and -shm files next to it.
    files = [os.path.join(parent, name) for parent, _, names in os.walk(folder) for name in names]
    for path in [f for f in files if is_database(f)]:
        label = os.path.relpath(path, folder)
        db = sqlite3.connect(path)
        try:
            result = db.execute("PRAGMA integrity_check").fetchone()[0]
        except sqlite3.DatabaseError as error:
            result = str(error)
        finally:
            db.close()
        if result == "ok":
            checked += 1
        elif result.startswith(NEEDS_OWN_SQLITE):
            skipped.append(label)
        else:
            broken.append(f"{label}: {result.splitlines()[0]}")
    if broken:
        sys.exit(
            "❌ These restored databases are damaged. No app was started:\n  "
            + "\n  ".join(broken)
            + f"\nThe files are in {PARTIAL}. Restore an older backup into {DATA} by hand, then apply again."
        )
    print(f"🔎 {checked} databases are healthy, {len(skipped)} from Plex can't be checked here.")


def restore():
    if os.path.isdir(DATA) and os.listdir(DATA):
        print("📁 App data is already here, nothing to restore.")
        return
    snapshot = newest_snapshot()
    print(f"📥 New server: restoring the backup from {snapshot['startTime'][:16]} UTC...", flush=True)
    shutil.rmtree(PARTIAL, ignore_errors=True)  # left by a restore that didn't finish
    os.mkdir(PARTIAL)
    kopia("snapshot", "restore", snapshot["id"], "/restore", mounts=[f"{PARTIAL}:/restore"])
    if not os.listdir(PARTIAL):
        sys.exit("❌ The restored backup is empty. No app was started.")
    check_databases(PARTIAL)
    if os.path.isdir(DATA):
        os.rmdir(DATA)
    os.rename(PARTIAL, DATA)
    print("✅ App data restored.")


try:
    connect()
    restore()
finally:
    compose("down", capture=True)
