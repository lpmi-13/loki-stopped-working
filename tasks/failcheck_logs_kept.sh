#!/bin/bash
# failcheck for verify_logs_kept: fail the attempt for good only when Loki's
# data is provably gone. Exits 0 in every other case, including when a check
# can't be made right now (an API or LVM error counts as "unknown").
set -uo pipefail
source "$(dirname "$0")/_common.sh"
# shellcheck disable=SC1091
. "$STATE/state.env"   # PV_NAME, LV_UUID

again="Restart the challenge to try again."

# The logical volume that held the data no longer exists.
if uuids="$(lvs --noheadings -o lv_uuid lokivg 2>/dev/null)"; then
  if ! printf '%s\n' "$uuids" | tr -d ' ' | grep -x "$LV_UUID" >/dev/null; then
    echo "The volume that held Loki's logs was deleted, so the logs from before the outage are gone. $again"
    exit 1
  fi
fi

# The volume no longer belongs to the claim storage-loki-0.
if pvs="$(kubectl get pv --field-selector "metadata.name=$PV_NAME" -o json 2>/dev/null)"; then
  owner="$(printf '%s' "$pvs" | jq -r '.items[0].spec.claimRef | if . then "\(.namespace)/\(.name)" else "" end' 2>/dev/null)"
  if [ "$(printf '%s' "$pvs" | jq -r '.items | length' 2>/dev/null)" = "0" ] \
      || { [ -n "$owner" ] && [ "$owner" != "monitoring/storage-loki-0" ]; }; then
    echo "The claim storage-loki-0 no longer uses the volume that held Loki's logs, so those logs are gone. $again"
    exit 1
  fi
fi

# Loki served from its original volume for a minute without a canary
# (recorded by verify_logs_kept.sh).
if [ -s "$GRADER_STATE/lost" ]; then
  if grep -qx stored "$GRADER_STATE/lost"; then
    echo "Loki runs on its volume again, but the logs it stored before the outage are gone. $again"
  else
    echo "Loki runs on its volume again, but the last logs it received before the outage are gone. They were only in Loki's write-ahead log. $again"
  fi
  exit 1
fi
exit 0
