#!/bin/sh
# Family Frame AirPlay receiver (G). Runs inside labwc as user "frame", started by kiosk-launch.sh.
# Managed by Ansible (kiosk.yml). shairport-sync plays through the session's PipeWire (the display's
# speaker); restarted if it stops.
LOCK="${XDG_RUNTIME_DIR:-/tmp}/ff-airplay.lock"
exec 8>"$LOCK"
flock -n 8 || exit 0
while true; do
  shairport-sync -c /etc/family-frame/shairport-sync.conf
  sleep 5
done
