#!/bin/bash
# verify_wont_happen_again: Loki's live config deletes old logs, and the
# retention period fits the volume:
#
#   compactor.retention_enabled = true
#   limits_config.retention_period >= 24h
#   retention days x DAILY_BYTES <= 80% of the claim's capacity
#
# DAILY_BYTES is how much a day of the shop's logs takes on the volume,
# measured when the history was baked into the image. The check reads Loki's
# /config, so it doesn't matter how the setting got there.
set -uo pipefail
source "$(dirname "$0")/_common.sh"
task=verify_wont_happen_again
rm -f "$GRADER_STATE/$task.hint"
# shellcheck disable=SC1091
. "$STATE/state.env"   # PV_NAME

daily_mib="$(mib "$DAILY_BYTES")"

cfg=""
if url="$(loki_url)"; then
  cfg="$(curl -fs --max-time 5 "$url/config" 2>/dev/null)"
fi
if [ -z "$cfg" ]; then
  hint $task "This task reads the configuration of the running Loki, so it can only pass while Loki is up."
  exit 1
fi
enabled="$(printf '%s' "$cfg" | yq '.compactor.retention_enabled' 2>/dev/null)"
period_raw="$(printf '%s' "$cfg" | yq '.limits_config.retention_period' 2>/dev/null)"
period_s="$(duration_seconds "$period_raw")"
if [ -z "$enabled" ] || [ -z "$period_s" ]; then
  hint $task "Loki's configuration couldn't be read. Try again in a moment."
  exit 1
fi

cap_raw="$(kubectl -n monitoring get pvc storage-loki-0 -o jsonpath='{.status.capacity.storage}' 2>/dev/null)"
cap="$(quantity_bytes "$cap_raw")"
if [ -z "$cap" ]; then
  hint $task "The size of storage-loki-0 couldn't be read. Try again in a moment."
  exit 1
fi

if [ "$enabled" != "true" ]; then
  if [ "$period_s" -gt 0 ]; then
    hint $task "A retention period is set, but the compactor isn't applying it."
    exit 1
  fi
  mnt="$(lv_mount "$PV_NAME")"
  avail="$( [ -n "$mnt" ] && df --output=avail -B1 "$mnt" | tail -n 1 | tr -d ' ')"
  if [ -n "$avail" ]; then
    days="$(awk -v a="$avail" -v d="$DAILY_BYTES" 'BEGIN { printf "%d\n", a / d }')"
    hint $task "At about ${daily_mib} MiB a day, this volume is full again in about ${days} days."
  else
    hint $task "At about ${daily_mib} MiB a day, this volume fills up again."
  fi
  exit 1
fi

if [ "$period_s" -eq 0 ]; then
  hint $task "Retention is on, but the retention period is 0, which keeps logs forever."
  exit 1
fi
if [ "$period_s" -lt 86400 ]; then
  hint $task "Loki's shortest retention period is 24h."
  exit 1
fi

days="$(awk -v s="$period_s" 'BEGIN { printf "%g\n", s / 86400 }')"
need="$(awk -v s="$period_s" -v d="$DAILY_BYTES" 'BEGIN { printf "%.0f\n", s / 86400 * d }')"
if awk -v n="$need" -v c="$cap" 'BEGIN { exit !(n > 0.8 * c) }'; then
  hint $task "Keeping ${days} days at about ${daily_mib} MiB a day needs about $(mib "$need") MiB, more than 80% of the volume's $(mib "$cap") MiB."
  exit 1
fi

echo "A retention period of ${period_raw} keeps about $(mib "$need") MiB of logs, which fits the volume."
exit 0
