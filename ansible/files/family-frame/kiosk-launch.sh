#!/bin/sh
# Family Frame kiosk launcher (runs inside labwc as user "frame"). Managed by Ansible (kiosk.yml).
# Settings in /etc/family-frame/kiosk.env (root-owned):
#   FF_URL=...              page to show (default: local placeholder)
#   FF_CHROMIUM_EXTRA=...   extra Chromium flags (e.g. remote debugging, only while measuring)

# One launcher per user: a second copy (e.g. a leftover session) exits instead of
# fighting over the Chromium profile, which would open a new tab every loop.
LOCK="${XDG_RUNTIME_DIR:-/tmp}/ff-kiosk.lock"
exec 9>"$LOCK"
flock -n 9 || { echo "kiosk-launch: already running" >&2; exit 0; }

# The panel's power at night (ff-display.sh: wlopm off while the wall sleeps). Its own lock keeps one copy.
[ -x /opt/family-frame/ff-display.sh ] && /opt/family-frame/ff-display.sh 9>&- &  # 9>&-: never holds the launcher's lock

# AirPlay to the frame (ff-airplay.sh: shairport-sync through this session's PipeWire). Its own lock too.
[ -x /opt/family-frame/ff-airplay.sh ] && /opt/family-frame/ff-airplay.sh 9>&- &

PLACEHOLDER="file:///opt/family-frame/placeholder/index.html"
PROFILE="$HOME/.local/share/ff-chromium"

# After a boot the server may still be starting: wait for it (up to 60 s) so Chromium
# doesn't open on an error page. If it never answers, show the placeholder this round.
page() {
  case "${FF_URL:-}" in
    http://127.0.0.1:*|http://localhost:*)
      i=0
      while [ $i -lt 60 ]; do
        curl -sf -o /dev/null --max-time 2 "${FF_URL%/}/api/health" && { echo "$FF_URL"; return; }
        i=$((i + 1)); sleep 1
      done
      echo "$PLACEHOLDER" ;;
    "") echo "$PLACEHOLDER" ;;
    *) echo "$FF_URL" ;;
  esac
}

while true; do
  # Re-read the settings every round, so a settings change only needs Chromium restarted.
  FF_URL=""; FF_CHROMIUM_EXTRA=""
  [ -r /etc/family-frame/kiosk.env ] && . /etc/family-frame/kiosk.env
  URL=$(page)
  started=$(date +%s)
  # The wall plays sound without a touch first: a kitchen timer restored after a reload must still ring.
  chromium --kiosk --ozone-platform=wayland --user-data-dir="$PROFILE" \
    --noerrdialogs --disable-infobars --disable-session-crashed-bubble --no-first-run \
    --overscroll-history-navigation=0 --disable-pinch --password-store=basic \
    --autoplay-policy=no-user-gesture-required $FF_CHROMIUM_EXTRA "$URL"
  # Chromium returning almost at once means something else holds the profile: back off.
  if [ $(( $(date +%s) - started )) -lt 5 ]; then sleep 30; else sleep 2; fi
done
