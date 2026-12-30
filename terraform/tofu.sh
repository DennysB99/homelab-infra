#!/usr/bin/env bash
# Runs OpenTofu with the state passphrase from secrets.yaml (needs SOPS_AGE_KEY).
# Use it in place of `terraform`: ./tofu.sh plan, ./tofu.sh apply
set -euo pipefail
cd "$(dirname "$0")"
TF_VAR_state_passphrase="$(sops decrypt --extract '["terraform"]["state_passphrase"]' ../secrets.yaml)"
export TF_VAR_state_passphrase
exec tofu "$@"
