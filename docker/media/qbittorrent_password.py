#!/usr/bin/env python3
"""Gives qBittorrent and the apps that sign in to it the password from secrets.yaml.

Runs as root on the Docker host during the media deploy (terraform/main.tf):
  before: qBittorrent and Seanime. They only read it at startup, so they restart if it changed.
  after:  Sonarr and Radarr, through their own API, once the stack is up. No restart.
The password comes from the compose file on the host. It's never printed.
"""
import base64
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request

DATA = os.environ.get("DOCKER_DATA", "/var/lib/docker-data")
COMPOSE = f"{DATA}/media/docker-compose.yml"
QBITTORRENT_CONF = f"{DATA}/qbittorrent/config/qBittorrent/qBittorrent.conf"
SEANIME_DB = f"{DATA}/seanime/seanime.db"
ARR_APPS = {"sonarr": 8989, "radarr": 7878}


def docker(*args):
    result = subprocess.run(["docker", *args], capture_output=True, text=True)
    if result.returncode:
        sys.exit(f"docker {args[0]} failed: {result.stderr.strip()}")
    return result.stdout


def exists(name):
    return name in docker("ps", "-a", "--format", "{{.Names}}").split()


def wanted_password():
    config = json.loads(docker("compose", "-f", COMPOSE, "config", "--format", "json"))
    return config["services"]["qbportweaver"]["environment"]["QBITTORRENT_PASS"]


def pbkdf2(password, salt):
    return hashlib.pbkdf2_hmac("sha512", password.encode(), salt, 100_000, 64)


def qbittorrent_has(password):
    with open(QBITTORRENT_CONF, encoding="utf-8") as f:
        saved = re.search(r'Password_PBKDF2="?@ByteArray\(([^:]+):([^)]+)\)', f.read())
    if not saved:
        return False
    salt, digest = (base64.b64decode(part) for part in saved.groups())
    return pbkdf2(password, salt) == digest


def write_qbittorrent(password):
    salt = os.urandom(16)
    value = ":".join(base64.b64encode(part).decode() for part in (salt, pbkdf2(password, salt)))
    entry = f'Password_PBKDF2="@ByteArray({value})"'
    with open(QBITTORRENT_CONF, encoding="utf-8") as f:
        text = f.read()
    text, replaced = re.subn(r"Password_PBKDF2=.*", lambda _: entry, text)
    if not replaced:
        # A new install has no password yet. Older layouts keep it under [Preferences].
        section, prefix = ("[WebUI]", "") if "[WebUI]" in text else ("[Preferences]", "WebUI\\")
        if section not in text:
            text += f"\n{section}\n"
        text = text.replace(section, f"{section}\n{prefix}{entry}", 1)
    owner = os.stat(QBITTORRENT_CONF)
    temporary = QBITTORRENT_CONF + ".new"
    with open(temporary, "w", encoding="utf-8") as f:
        f.write(text)
    os.chown(temporary, owner.st_uid, owner.st_gid)
    os.chmod(temporary, owner.st_mode & 0o777)
    os.replace(temporary, QBITTORRENT_CONF)


def set_qbittorrent(password):
    if qbittorrent_has(password):
        return False
    # Stopped first: qBittorrent writes its own copy of this file when it exits.
    if exists("qbittorrent"):
        docker("stop", "-t", "60", "qbittorrent")
    try:
        write_qbittorrent(password)
    finally:
        if exists("qbittorrent"):
            docker("start", "qbittorrent")
    print("qBittorrent: new password set")
    return True


def set_seanime(password):
    if not os.path.exists(SEANIME_DB):
        return
    with sqlite3.connect(f"file:{SEANIME_DB}?mode=ro", uri=True) as db:
        rows = db.execute("select qbittorrent_password from settings").fetchall()
    if all(row[0] == password for row in rows):
        return
    if exists("seanime"):
        docker("stop", "-t", "30", "seanime")
    try:
        db = sqlite3.connect(SEANIME_DB)
        with db:
            db.execute("update settings set qbittorrent_password = ?", (password,))
        db.close()
    finally:
        if exists("seanime"):
            docker("start", "seanime")
    print("Seanime: new password set")


def request(url, headers=None, data=None):
    call = urllib.request.Request(url, headers=headers or {}, method="PUT" if data else "GET")
    if data:
        call.data = json.dumps(data).encode()
        call.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(call, timeout=60) as reply:
        return reply.read()


def wait_until(what, ready, seconds=180):
    limit = time.monotonic() + seconds
    while time.monotonic() < limit:
        try:
            if ready():
                return
        except OSError:
            pass
        time.sleep(3)
    sys.exit(f"Gave up waiting for {what}")


def qbittorrent_answers():
    try:
        request("http://127.0.0.1:8080/api/v2/app/version")
    except urllib.error.HTTPError as error:
        return error.code == 403  # up, and asking for a login
    return True


def set_arr(app, port, password):
    config = f"{DATA}/{app}/config.xml"
    if not os.path.exists(config):
        return
    with open(config, encoding="utf-8") as f:
        text = f.read()
    base = re.search(r"<UrlBase>(.*?)</UrlBase>", text)
    url = f"http://127.0.0.1:{port}{base.group(1) if base else ''}/api/v3/downloadclient"
    headers = {"X-Api-Key": re.search(r"<ApiKey>(.*?)</ApiKey>", text).group(1)}
    wait_until(app, lambda: request(url, headers))
    for client in json.loads(request(url, headers)):
        if client["implementation"] != "QBittorrent":
            continue
        for field in client["fields"]:
            if field["name"] == "password":
                field["value"] = password
        try:
            # The app signs in to qBittorrent before it saves, so this also tests the password.
            request(f"{url}/{client['id']}", headers, client)
        except urllib.error.HTTPError as error:
            try:
                reason = "; ".join(str(e.get("errorMessage")) for e in json.loads(error.read()))
            except (ValueError, AttributeError):
                reason = "no details"
            sys.exit(f"{app} couldn't sign in to qBittorrent (HTTP {error.code}): {reason}")
        print(f"{app}: signs in to qBittorrent")


def main():
    password = wanted_password()
    if sys.argv[1:] == ["before"]:
        if os.path.exists(QBITTORRENT_CONF):
            set_qbittorrent(password)
        set_seanime(password)
    elif sys.argv[1:] == ["after"]:
        wait_until("qBittorrent's settings file", lambda: os.path.exists(QBITTORRENT_CONF))
        if set_qbittorrent(password):  # only on a new server
            docker("restart", "qbportweaver")
        wait_until("qBittorrent", qbittorrent_answers)
        for app, port in ARR_APPS.items():
            set_arr(app, port, password)
    else:
        sys.exit("usage: qbittorrent_password.py before|after")


if __name__ == "__main__":
    main()
