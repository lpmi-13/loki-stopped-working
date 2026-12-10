#!/bin/bash
# init_scenario_ready: wait until loki-lab-setup.service has built the broken
# scenario, check the baseline that every verification task starts from, and
# print the two canary tokens as <stored>:<wal> for the verification tasks.
#
# Baseline (each check below fails the init task if it doesn't hold):
#   - loki-0 is crash-looping, and its last container logged
#     "no space left on device";
#   - Loki doesn't serve (so neither canary can be queried);
#   - Loki's volume is at least 99% used;
#   - retention is off in the config the chart rendered.
set -euo pipefail
source "$(dirname "$0")/_common.sh"

for _ in $(seq 1 2200); do
  [ -f "$STATE/scenario-ready" ] && break
  sleep 0.2
done
if [ ! -f "$STATE/scenario-ready" ]; then
  echo "The scenario setup did not finish." >&2
  systemctl status loki-lab-setup.service --no-pager 2>&1 | tail -n 15 >&2
  exit 1
fi
# shellcheck disable=SC1091
. "$STATE/state.env"

# baseline: print why the scenario's starting point doesn't hold, and fail.
baseline() {
  local ready restarts mnt used avail enabled
  ready="$(kubectl -n monitoring get pod loki-0 -o jsonpath='{.status.containerStatuses[0].ready}')"
  restarts="$(kubectl -n monitoring get pod loki-0 -o jsonpath='{.status.containerStatuses[0].restartCount}')"
  if [ "$ready" != "false" ] || [ "${restarts:-0}" -lt 1 ]; then
    echo "loki-0 is not crash-looping (ready=$ready, restarts=$restarts)"
    return 1
  fi
  # The last container that ran is the previous one, or the current one while
  # it waits to restart.
  { kubectl -n monitoring logs loki-0 --previous; kubectl -n monitoring logs loki-0; } 2>/dev/null \
    | grep 'no space left on device' >/dev/null \
    || { echo "loki-0's last logs don't show the full volume"; return 1; }
  ! loki_ready || { echo "Loki serves already"; return 1; }

  mnt="$(lv_mount "$PV_NAME")"
  [ -n "$mnt" ] || { echo "Loki's volume is not mounted"; return 1; }
  read -r used avail < <(df --output=used,avail -B1 "$mnt" | tail -n 1)
  awk -v u="$used" -v a="$avail" 'BEGIN { exit !(u / (u + a) >= 0.99) }' \
    || { echo "Loki's volume is not full (used=$used avail=$avail)"; return 1; }

  enabled="$(kubectl -n monitoring get cm loki -o jsonpath='{.data.config\.yaml}' | yq '.compactor.retention_enabled // false')"
  [ "$enabled" != "true" ] || { echo "retention is already on"; return 1; }
}

# loki-0 restarts while this runs, so give the checks a few tries before
# failing (the examiner would only retry the whole task a second later). Each
# miss is kept in wait-scenario.log.
for _ in $(seq 1 75); do
  why="$(baseline)" && break
  echo "[$(date +%T.%3N)] $why" >> "$STATE/wait-scenario.log"
  sleep 0.2
done
[ -z "$why" ] || { echo "$why" >&2; exit 1; }

echo "${STORED_CANARY}:${WAL_CANARY}"
