#!/bin/sh
# Family Frame panel power (B). Runs inside labwc as user "frame", started by kiosk-launch.sh.
# Managed by Ansible (kiosk.yml). Asks the server every second whether the panel should be on
# (GET /api/display: the wall is asleep, nobody close) and switches it with wlopm.
# Anything unclear (server down, odd answer) means on: a dark wall must never be stuck.
LOCK="${XDG_RUNTIME_DIR:-/tmp}/ff-display.lock"
exec 8>"$LOCK"
flock -n 8 || exit 0

last=""
while true; do
  want=$(curl -sf --max-time 2 http://127.0.0.1:8787/api/display 2>/dev/null)
  [ "$want" = "off" ] || want="on"
  if [ "$want" != "$last" ]; then
    wlopm --"$want" '*' && last="$want"
  fi
  sleep 1
done
