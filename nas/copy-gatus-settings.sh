#!/usr/bin/env bash
# Copy a command to the clipboard that puts gatus-watch.yaml, with the private ntfy topic, on the NAS.
# Paste it in TrueNAS > System > Shell, then restart the Gatus app.
set -euo pipefail
cd "$(dirname "$0")"
topic=$(sops decrypt --extract '["ntfy"]["topic"]' ../secrets.yaml)
[[ "$topic" =~ ^[a-z0-9-]+$ ]] || { echo "unexpected topic name, nothing copied" >&2; exit 1; }
settings=$(grep -v '^ *#' gatus-watch.yaml)
settings=${settings//'${NTFY_TOPIC}'/$topic}
if [[ "$settings" == *"'"* || "$settings" == *'$'* ]]; then echo "settings need escaping, nothing copied" >&2; exit 1; fi
"${COPY:-pbcopy}" <<EOF
sudo sh -c '
set -- /mnt/.ix-apps/app_mounts/*gatus*/*/config.d
[ \$# = 1 ] && [ -d "\$1" ] || { echo "Settings folder not found, nothing changed: \$*"; exit 1; }
cat > "\$1/watch.yaml" <<END
$settings
END
chown 568:568 "\$1/watch.yaml"; chmod 600 "\$1/watch.yaml"
echo "Saved to \$1/watch.yaml"
'
EOF
echo "Copied. Paste it in TrueNAS > System > Shell, then restart Gatus."
