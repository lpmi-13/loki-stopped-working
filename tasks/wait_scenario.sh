#!/bin/bash
# init_scenario_ready: wait until loki-lab-setup.service has built the broken
# scenario, check the baseline that every verification task starts from, and
# print the two canary tokens as <stored>:<wal> for the verification tasks.
#
# Baseline (each check below fails the init task if it doesn't hold):
#   - loki-0 is crash-looping, and its previous container logged
#     "no space left on device";
#   - Loki doesn't serve (so neither canary can be queried);
#   - Loki's volume is at least 99% used;
#   - retention is off in the config the chart rendered.
set -euo pipefail
source "$(dirname "$0")/_common.sh"

for _ in $(seq 1 220); do
  [ -f "$STATE/scenario-ready" ] && break
  sleep 2
done
if [ ! -f "$STATE/scenario-ready" ]; then
  echo "The scenario setup did not finish." >&2
  systemctl status loki-lab-setup.service --no-pager 2>&1 | tail -n 15 >&2
  exit 1
fi
# shellcheck disable=SC1091
. "$STATE/state.env"

ready="$(kubectl -n monitoring get pod loki-0 -o jsonpath='{.status.containerStatuses[0].ready}')"
restarts="$(kubectl -n monitoring get pod loki-0 -o jsonpath='{.status.containerStatuses[0].restartCount}')"
if [ "$ready" != "false" ] || [ "${restarts:-0}" -lt 1 ]; then
  echo "loki-0 is not crash-looping (ready=$ready, restarts=$restarts)" >&2
  exit 1
fi
kubectl -n monitoring logs loki-0 --previous 2>/dev/null | grep 'no space left on device' >/dev/null \
  || { echo "loki-0's previous logs don't show the full volume" >&2; exit 1; }
! loki_ready || { echo "Loki serves already" >&2; exit 1; }

mnt="$(lv_mount "$PV_NAME")"
[ -n "$mnt" ] || { echo "Loki's volume is not mounted" >&2; exit 1; }
read -r used avail < <(df --output=used,avail -B1 "$mnt" | tail -n 1)
awk -v u="$used" -v a="$avail" 'BEGIN { exit !(u / (u + a) >= 0.99) }' \
  || { echo "Loki's volume is not full (used=$used avail=$avail)" >&2; exit 1; }

enabled="$(kubectl -n monitoring get cm loki -o jsonpath='{.data.config\.yaml}' | yq '.compactor.retention_enabled // false')"
[ "$enabled" != "true" ] || { echo "retention is already on" >&2; exit 1; }

echo "${STORED_CANARY}:${WAL_CANARY}"
