#!/bin/bash
# verify_logs_kept: both canaries from before the outage can be queried.
#   - the stored canary was flushed into a chunk before the volume filled up;
#   - the WAL canary was only in the ingester's write-ahead log.
# A fix that wipes the volume loses both. Deleting wal/ loses the second.
#
# CANARIES is "<stored>:<wal>", the stdout of init_scenario_ready.
#
# When Loki is ready on its original volume but a canary stays missing for 60
# seconds, this script records it in $GRADER_STATE/lost and the failcheck
# (failcheck_logs_kept.sh) fails the task for good on its next round.
set -uo pipefail
source "$(dirname "$0")/_common.sh"
task=verify_logs_kept
rm -f "$GRADER_STATE/$task.hint"
# shellcheck disable=SC1091
. "$STATE/state.env"   # PV_NAME

canaries="$(printf '%s' "${CANARIES:-}" | tr -d '[:space:]')"
stored="${canaries%%:*}"
wal="${canaries#*:}"
if [ -z "$stored" ] || [ -z "$wal" ] || [ "$stored" = "$canaries" ]; then
  echo "The canary tokens from init_scenario_ready are missing."
  exit 1
fi

if ! loki_ready; then
  hint $task "Loki isn't ready right now."
  exit 1
fi

if [ "$(pv_of_loki)" != "$PV_NAME" ]; then
  rm -f "$GRADER_STATE"/missing-*
  hint $task "Loki isn't using the volume that holds its data."
  exit 1
fi

s="$(count_lines "$stored")"
w="$(count_lines "$wal")"
if [ -z "$s" ] || [ -z "$w" ]; then
  hint $task "Loki didn't answer a query for the older logs. It may still be starting."
  exit 1
fi

if [ "$s" -ge 1 ] && [ "$w" -ge 1 ]; then
  rm -f "$GRADER_STATE"/missing-*
  echo "The logs from before the outage are all there."
  exit 0
fi

now="$(date +%s)"
track() { # track <canary> <lines found>
  local f="$GRADER_STATE/missing-$1"
  if [ "$2" -ge 1 ]; then
    rm -f "$f"
    return
  fi
  [ -f "$f" ] || echo "$now" > "$f"
  if [ $(( now - $(cat "$f") )) -ge 60 ]; then
    echo "$1" >> "$GRADER_STATE/lost"
  fi
}
track stored "$s"
track wal "$w"

if [ "$s" -lt 1 ]; then
  hint $task "Logs that Loki stored before the outage can't be found."
else
  hint $task "The last logs Loki received before the outage can't be found."
fi
exit 1
