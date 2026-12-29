#!/bin/sh
# Family Frame panel power (B) and backlight. Runs inside labwc as user "frame", started by kiosk-launch.sh.
# Managed by Ansible (kiosk.yml). Every second it asks the server:
#   GET /api/display             whether the panel should be on (the wall is asleep, nobody close) → wlopm
#   GET /api/display/brightness  the screen's brightness 10–100 (Control Center, auto-brightness) → the
#                                panel's own backlight over DDC (ddcutil, VCP 0x10; user "frame" is in
#                                group i2c). ?applied= reports what was last set, so the wall stops dimming
#                                its picture while this works and starts again if it stops.
#   GET /api/alive (every 10 s)  "frozen" once the page has shown no sign of life for 3 minutes with the screen
#                                on → Chromium is closed, and kiosk-launch.sh opens it again.
# Anything unclear (server down, odd answer) means on: a dark wall must never be stuck.
# The backlight is only written when the level changes (the monitor may save every write).
LOCK="${XDG_RUNTIME_DIR:-/tmp}/ff-display.lock"
exec 8>"$LOCK"
flock -n 8 || exit 0

# The panel's DDC bus, found once (2026-12-21: /dev/i2c-13, Waveshare WSD270). None → no backlight control.
bus=""
if command -v ddcutil >/dev/null 2>&1; then
  bus=$(ddcutil detect --terse 2>/dev/null | sed -n 's|.*/dev/i2c-\([0-9][0-9]*\).*|\1|p' | head -n 1)
fi

last=""
round=0
level=""   # what the backlight was last set to (empty until a write has worked)
while true; do
  want=$(curl -sf --max-time 2 http://127.0.0.1:8787/api/display 2>/dev/null)
  [ "$want" = "off" ] || want="on"
  if [ "$want" != "$last" ]; then
    wlopm --"$want" '*' && last="$want"
  fi
  if [ -n "$bus" ]; then
    b=$(curl -sf --max-time 2 "http://127.0.0.1:8787/api/display/brightness${level:+?applied=$level}" 2>/dev/null)
    case "$b" in
      ''|*[!0-9]*) ;;
      *) if [ "$want" = "on" ] && [ "$b" -ge 10 ] && [ "$b" -le 100 ] && [ "$b" != "$level" ]; then
           ddcutil --bus "$bus" --noverify setvcp 10 "$b" >/dev/null 2>&1 && level="$b"
         fi ;;
    esac
  fi
  round=$((round + 1))
  if [ "$round" -ge 10 ]; then
    round=0
    if [ "$(curl -sf --max-time 2 http://127.0.0.1:8787/api/alive 2>/dev/null)" = "frozen" ]; then
      echo "ff-display: the page is frozen, restarting Chromium" >&2
      pkill -u "$(id -u)" -x chromium
      sleep 5
      pkill -KILL -u "$(id -u)" -x chromium -o --older 20
    fi
  fi
  sleep 1
done
