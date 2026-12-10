#!/bin/bash
# Shared helpers for the graders. They run on cplane-01 as root, with the
# cluster-admin kubeconfig, never as the learner's oncall user.
#
# Every helper fails closed: an empty, garbled or missing answer counts as
# "not done", never as a pass.

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
STATE=/var/lib/loki-lab
GRADER_STATE="$STATE/grader"
install -d -m 0700 "$GRADER_STATE"
# shellcheck disable=SC1091
. /opt/loki-lab/expected.env   # DAILY_BYTES, HISTORY_*

# hint <task> <message>: print the message and keep it for the task's hintcheck.
hint() {
  echo "$2"
  echo "$2" > "$GRADER_STATE/$1.hint"
}

# show_hint <task>: print and clear the kept hint (for hintcheck; always exits 0).
show_hint() {
  if [ -f "$GRADER_STATE/$1.hint" ]; then
    cat "$GRADER_STATE/$1.hint"
    rm -f "$GRADER_STATE/$1.hint"
  fi
  return 0
}

loki_url() {
  local ip
  ip="$(kubectl -n monitoring get svc loki -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  [ -n "$ip" ] && [ "$ip" != "None" ] || return 1
  echo "http://$ip:3100"
}

loki_ready() {
  local url
  url="$(loki_url)" || return 1
  [ "$(curl -fs --max-time 3 "$url/ready" 2>/dev/null)" = "ready" ]
}

# pv_of_loki: the PersistentVolume behind loki-0's "storage" volume, if any.
pv_of_loki() {
  local claim
  claim="$(kubectl -n monitoring get pod loki-0 -o json 2>/dev/null \
    | jq -r '[.spec.volumes[]? | select(.persistentVolumeClaim) | .persistentVolumeClaim.claimName][0] // empty')"
  [ -n "$claim" ] || return 1
  kubectl -n monitoring get pvc "$claim" -o jsonpath='{.spec.volumeName}' 2>/dev/null
}

# lv_mount <pv>: where the PV's logical volume is mounted on this node.
lv_mount() {
  findmnt -rn -o TARGET -S "/dev/mapper/lokivg-${1//-/--}" 2>/dev/null | head -n 1
}

# count_lines <token>: print how many lines carry the canary token. The token
# holds its push time (ckpt-<unix seconds>-<hex>), so the query only reads the
# chunks of a ten-minute window. Fails (prints nothing) if Loki doesn't answer.
count_lines() {
  local token="$1" ts url
  ts="$(echo "$token" | cut -d- -f2)"
  [[ "$ts" =~ ^[0-9]+$ ]] || return 1
  url="$(loki_url)" || return 1
  curl -fs --max-time 15 -G "$url/loki/api/v1/query_range" \
    --data-urlencode "query={namespace=\"shop\", app=\"checkout\"} |= \"$token\"" \
    --data-urlencode "start=$(( (ts - 300) * 1000000000 ))" \
    --data-urlencode "end=$(( (ts + 300) * 1000000000 ))" \
    --data-urlencode limit=10 2>/dev/null \
    | jq -er 'select(.status == "success") | [.data.result[].values[]] | length' 2>/dev/null
}

# duration_seconds <d>: seconds in a Prometheus-style duration as Loki prints
# it in /config ("1w", "4w2d", "36h", "0s").
duration_seconds() {
  echo "$1" | awk '
    {
      s = $0; total = 0
      if (s == "") exit 1
      while (length(s) > 0) {
        if (!match(s, /^[0-9]+(\.[0-9]+)?/)) exit 1
        n = substr(s, 1, RLENGTH) + 0; s = substr(s, RLENGTH + 1)
        if (!match(s, /^(ms|y|w|d|h|m|s)/)) exit 1
        u = substr(s, 1, RLENGTH); s = substr(s, RLENGTH + 1)
        if (u == "y") f = 31536000; else if (u == "w") f = 604800; else if (u == "d") f = 86400
        else if (u == "h") f = 3600; else if (u == "m") f = 60; else if (u == "s") f = 1; else f = 0.001
        total += n * f
      }
      printf "%d\n", total
    }'
}

# quantity_bytes <q>: bytes in a Kubernetes quantity ("1Gi", "512Mi", "2G").
quantity_bytes() {
  echo "$1" | awk '
    {
      if (!match($0, /^[0-9]+(\.[0-9]+)?/)) exit 1
      n = substr($0, 1, RLENGTH); u = substr($0, RLENGTH + 1)
      m["Ki"] = 1024; m["Mi"] = 1048576; m["Gi"] = 1073741824; m["Ti"] = 1099511627776
      m["k"] = 1000; m["M"] = 1000000; m["G"] = 1000000000; m["T"] = 1000000000000; m[""] = 1
      if (!(u in m)) exit 1
      printf "%.0f\n", n * m[u]
    }'
}

# mib <bytes>: the size in whole MiB, for messages.
mib() { awk -v b="$1" 'BEGIN { printf "%d\n", b / 1048576 + 0.5 }'; }
