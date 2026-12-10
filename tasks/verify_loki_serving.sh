#!/bin/bash
# verify_loki_serving: Loki is ready and a line pushed now can be read back.
#
# The hints show while the task fails, which is from the very start, so they
# only describe what the learner can see for themselves and never the cause.
set -uo pipefail
source "$(dirname "$0")/_common.sh"
task=verify_loki_serving
rm -f "$GRADER_STATE/$task.hint"

replicas="$(kubectl -n monitoring get sts loki -o jsonpath='{.spec.replicas}' 2>/dev/null)"
if [ -z "$replicas" ]; then
  hint $task "The loki StatefulSet in the monitoring namespace is missing."
  exit 1
fi
if [ "$replicas" = "0" ]; then
  hint $task "The loki StatefulSet is scaled to zero replicas."
  exit 1
fi
ready_replicas="$(kubectl -n monitoring get sts loki -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
if [ "${ready_replicas:-0}" != "1" ]; then
  hint $task "loki-0 isn't ready."
  exit 1
fi
if ! loki_ready; then
  hint $task "loki-0 is running, but Loki doesn't report itself ready."
  exit 1
fi

url="$(loki_url)"
token="probe-$(date +%s)-$(openssl rand -hex 6)"
now_ns="$(date +%s%N)"
body="$(jq -cn --arg ts "$now_ns" --arg line "synthetic probe $token" \
  '{streams: [{stream: {job: "synthetic-probe", probe: "loki-write-read"}, values: [[$ts, $line]]}]}')"
if ! curl -fs --max-time 10 -H 'Content-Type: application/json' -X POST \
    "$url/loki/api/v1/push" --data "$body" >/dev/null 2>&1; then
  hint $task "Loki rejected a test push."
  exit 1
fi

for _ in $(seq 1 10); do
  n="$(curl -fs --max-time 5 -G "$url/loki/api/v1/query_range" \
    --data-urlencode "query={job=\"synthetic-probe\"} |= \"$token\"" \
    --data-urlencode "start=$(( now_ns - 60000000000 ))" \
    --data-urlencode "end=$(( now_ns + 60000000000 ))" \
    --data-urlencode limit=5 2>/dev/null \
    | jq -er 'select(.status == "success") | [.data.result[].values[]] | length' 2>/dev/null)"
  if [ "${n:-0}" -ge 1 ] 2>/dev/null; then
    echo "Loki accepts and serves logs again."
    exit 0
  fi
  sleep 1
done
hint $task "Loki accepted a test line, but it couldn't be read back."
exit 1
