#!/bin/bash
# Build the broken scenario on cplane-01, once, after k3s starts
# (loki-lab-setup.service). Each stage leaves a marker in /var/lib/loki-lab,
# so a rerun after a failure skips the stages that are already done.
#
#   1 storage     lvm-localpv and the openebs-lvm StorageClass
#   2 workloads   namespaces, Alloy, the shop
#   3 volume      claim storage-loki-0 and fill it on the node (see below)
#   4 loki        helm install loki with the team's values, wait for the crash loop
#   5 guardrails  admission policy, RBAC, and the oncall kubeconfig for dev-machine
#   6 record      remember the volume and the canaries, mark the scenario ready
#
# Stage 3 mounts the claim's logical volume at /var/loki and runs Loki on the
# node with the config the chart renders (loki-config.yaml):
#   - restore the baked 30 days of history;
#   - push the stored canary and flush it into a chunk;
#   - push the WAL canary (no flush, so it stays in the write-ahead log);
#   - push a burst of payments logs until the volume has no space left;
#   - stop Loki and check that it can't start on the full volume.
# Loki 3.7 rejects pushes while its volume is 90% full or more, and checks
# that every 10 seconds, so only a burst that fills the rest between two
# checks gets the volume to 100%. The node run turns the check off
# (-ingester.wal-disk-full-threshold=0) so the setup doesn't depend on that
# race. The pod then starts with the team's config on the full volume, and
# nothing of the node run is left in the cluster.
set -euo pipefail

LAB=/opt/loki-lab
STATE=/var/lib/loki-lab
LOKI_IMAGE_TAR=/var/lib/rancher/k3s/agent/images/loki.tar
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
export HOME=/root
install -d -m 0700 "$STATE"

log() { echo "[loki-lab $(date +%T)] $*"; }
die() { echo "[loki-lab] ERROR: $*" >&2; exit 1; }

# retry <attempts> <delay> <command...>
retry() {
  local n="$1" d="$2"
  shift 2
  for _ in $(seq 1 "$n"); do
    "$@" && return 0
    sleep "$d"
  done
  return 1
}

stage() {
  local name="$1"
  shift
  [ -f "$STATE/stage-$name.done" ] && return 0
  log "stage $name"
  "$@"
  touch "$STATE/stage-$name.done"
}

ready_at() { [ "$(curl -fs --max-time 3 "$1/ready" 2>/dev/null)" = "ready" ]; }
# metric <url> <name>: the sum of all series of a metric, whatever their labels.
metric() {
  curl -fs --max-time 5 "$1/metrics" \
    | awk -v m="$2" '{ n = $1; sub(/\{.*/, "", n) } n == m { s += $2 } END { print s + 0 }'
}
pv_name() { kubectl -n monitoring get pvc storage-loki-0 -o jsonpath='{.spec.volumeName}'; }
pod_of() { kubectl -n shop get pod -l "app.kubernetes.io/name=$1" -o jsonpath='{.items[0].metadata.name}'; }
api_ready() { kubectl get --raw /readyz >/dev/null 2>&1; }
node_ready() { kubectl wait node/cplane-01 --for=condition=Ready --timeout=2s >/dev/null 2>&1; }

# --- Loki on the node -------------------------------------------------------

NODE_LOKI=http://127.0.0.1:3100
# Loki on the node runs as uid 10001 (the pod's user), so its binary and
# runtime config live outside the root-only $STATE.
NODE_DIR=/var/lib/loki-lab-node
NODE_LOKI_BIN="$NODE_DIR/loki"
NODE_LOKI_FLAGS=(
  -config.file="$LAB/loki-config.yaml"
  -runtime-config.file="$NODE_DIR/runtime-config.yaml"
  -target=all
  -common.compactor-grpc-address=127.0.0.1:9095
  -ingester.wal-disk-full-threshold=0
  -distributor.ingestion-rate-limit-mb=1024
  -distributor.ingestion-burst-size-mb=2048
  -ingester.per-stream-rate-limit=512MB
  -ingester.per-stream-rate-limit-burst=1024MB
)
node_loki_pid=""

# The node has the Loki image only as the tarball k3s imports at boot, so take
# the binary out of its layers (the last layer that has it wins).
extract_loki_bin() {
  local tmp layer
  install -d -m 0755 "$NODE_DIR"
  # The chart mounts an empty runtime config at a path that only exists in the pod.
  echo '{}' > "$NODE_DIR/runtime-config.yaml"
  tmp="$(mktemp -d)"
  for layer in $(tar -xOf "$LOKI_IMAGE_TAR" manifest.json | jq -r '.[0].Layers[]'); do
    tar -xOf "$LOKI_IMAGE_TAR" "$layer" | tar -xzf - -C "$tmp" usr/bin/loki 2>/dev/null || true
  done
  [ -x "$tmp/usr/bin/loki" ] || die "no usr/bin/loki in $LOKI_IMAGE_TAR"
  mv "$tmp/usr/bin/loki" "$NODE_LOKI_BIN"
  rm -rf "$tmp"
}

node_loki_start() { # node_loki_start <log file>
  (cd / && exec setpriv --reuid=10001 --regid=10001 --clear-groups "$NODE_LOKI_BIN" "${NODE_LOKI_FLAGS[@]}") >"$1" 2>&1 &
  node_loki_pid=$!
}

# On a full volume Loki's shutdown flush retries until it is killed, so it
# gets 15 seconds. The WAL is complete either way.
node_loki_stop() {
  [ -n "$node_loki_pid" ] || return 0
  kill -TERM "$node_loki_pid" 2>/dev/null || true
  for _ in $(seq 1 15); do
    kill -0 "$node_loki_pid" 2>/dev/null || break
    sleep 1
  done
  kill -KILL "$node_loki_pid" 2>/dev/null || true
  wait "$node_loki_pid" 2>/dev/null || true
  node_loki_pid=""
}

# start_fails_full <log file>: Loki exits because the volume is full (0), or
# it becomes ready (1). Anything else stops the setup.
start_fails_full() {
  node_loki_start "$1"
  for _ in $(seq 1 120); do
    if ! kill -0 "$node_loki_pid" 2>/dev/null; then
      wait "$node_loki_pid" 2>/dev/null || true
      node_loki_pid=""
      grep -q 'no space left on device' "$1" && return 0
      tail -n 20 "$1" >&2
      die "Loki on the node exited for another reason"
    fi
    ready_at "$NODE_LOKI" && return 1
    sleep 1
  done
  die "Loki on the node neither failed nor became ready"
}

cleanup() {
  node_loki_stop
  if mountpoint -q /var/loki; then
    umount /var/loki || true
  fi
  rm -rf "$NODE_DIR"
}
trap cleanup EXIT

push_canary() { # push_canary <name>: push a checkout line that carries a fresh token
  local token
  token="ckpt-$(date +%s)-$(openssl rand -hex 6)"
  "$LAB/bin/history-gen" canary -url "$NODE_LOKI" -pod "$(pod_of checkout)" -service checkout -token "$token" >/dev/null
  echo "$token" > "$STATE/$1.token"
}

canary_found() { # canary_found <token>: the line can be queried
  local token="$1" ts
  ts="$(echo "$token" | cut -d- -f2)"
  curl -fs --max-time 10 -G "$NODE_LOKI/loki/api/v1/query_range" \
    --data-urlencode "query={namespace=\"shop\", app=\"checkout\"} |= \"$token\"" \
    --data-urlencode "start=$(( (ts - 300) * 1000000000 ))" \
    --data-urlencode "end=$(( (ts + 300) * 1000000000 ))" \
    --data-urlencode limit=5 \
    | jq -e '[.data.result[].values[]] | length > 0' >/dev/null 2>&1
}

flushed_since() { # flushed_since <chunks flushed before>
  [ "$(metric "$NODE_LOKI" loki_ingester_flush_queue_length)" = "0" ] \
    && awk -v a="$(metric "$NODE_LOKI" loki_ingester_chunks_flushed_total)" -v b="$1" 'BEGIN { exit !(a > b) }'
}

# Push payments logs, as a retry storm would, until the volume has no space left.
fill_volume() {
  local bpid avail
  "$LAB/bin/history-gen" burst -url "$NODE_LOKI" -pod "$(pod_of payments)" -service payments -max 3m \
    >>"$STATE/burst.log" 2>&1 &
  bpid=$!
  for _ in $(seq 1 900); do
    avail="$(df --output=avail -B1 /var/loki | tail -n 1 | tr -d ' ')"
    [ "$avail" -eq 0 ] && break
    kill -0 "$bpid" 2>/dev/null || break
    sleep 0.2
  done
  sleep 2
  kill "$bpid" 2>/dev/null || true
  wait "$bpid" 2>/dev/null || true
  log "the volume after the burst: $(df -h --output=used,avail,pcent /var/loki | tail -n 1)"
}

# --- Stages -----------------------------------------------------------------

stage_storage() {
  helm upgrade --install lvm-localpv "$LAB/charts/lvm-localpv-1.10.1.tgz" \
    -n openebs --create-namespace -f "$LAB/cluster/lvm-localpv-values.yaml" --wait --timeout 5m
  kubectl apply -f "$LAB/cluster/storageclass.yaml"
}

stage_workloads() {
  kubectl apply -f "$LAB/cluster/namespaces.yaml"
  helm upgrade --install alloy "$LAB/charts/alloy-1.16.1.tgz" \
    -n logging -f "$LAB/platform/alloy/values.yaml" --wait --timeout 3m
  kubectl apply -f "$LAB/cluster/shop.yaml"
  kubectl -n shop wait deploy --all --for=condition=Available --timeout=180s
}

stage_volume() {
  kubectl apply -f "$LAB/cluster/storage-loki-0.yaml"
  kubectl -n monitoring wait pvc/storage-loki-0 --for=jsonpath='{.status.phase}'=Bound --timeout=120s
  local dev attempt before
  dev="/dev/lokivg/$(pv_name)"
  retry 30 1 test -b "$dev" || die "$dev did not appear"
  extract_loki_bin

  # lvm-localpv formats a new volume with these options, and it leaves a
  # volume that already has ext4 on it alone.
  mkfs.ext4 -q -F -m0 "$dev"
  install -d /var/loki
  mount "$dev" /var/loki
  tar -C /var/loki -xf "$LAB/history/history.tar"
  chown 10001:10001 /var/loki
  log "the volume with the history: $(df -h --output=used,avail,pcent /var/loki | tail -n 1)"

  node_loki_start "$STATE/node-loki.log"
  retry 180 1 ready_at "$NODE_LOKI" || die "Loki on the node did not become ready"

  before="$(metric "$NODE_LOKI" loki_ingester_chunks_flushed_total)"
  push_canary stored
  curl -fsS -X POST "$NODE_LOKI/flush"
  retry 60 1 flushed_since "$before" || die "the stored canary was not flushed"
  retry 10 1 canary_found "$(cat "$STATE/stored.token")" || die "the stored canary can't be queried"

  push_canary wal
  retry 10 1 canary_found "$(cat "$STATE/wal.token")" || die "the WAL canary can't be queried"

  for attempt in 1 2 3; do
    fill_volume
    node_loki_stop
    if start_fails_full "$STATE/node-loki-check-$attempt.log"; then
      umount /var/loki
      rm -rf "$NODE_DIR"
      return 0
    fi
    log "Loki still starts on the volume (attempt $attempt), so it isn't full yet"
  done
  die "the volume could not be filled"
}

crash_looping() {
  local reason
  reason="$(kubectl -n monitoring get pod loki-0 -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)"
  [ "$reason" = "CrashLoopBackOff" ] \
    && kubectl -n monitoring logs loki-0 --previous 2>/dev/null | grep 'no space left on device' >/dev/null
}

stage_loki() {
  ! mountpoint -q /var/loki || die "/var/loki is still mounted on the node"
  helm upgrade --install loki "$LAB/charts/loki-7.7.0.tgz" \
    -n monitoring -f "$LAB/platform/loki/values.yaml"
  retry 150 2 crash_looping || die "loki-0 did not end up in CrashLoopBackOff on the full volume"
}

stage_guardrails() {
  kubectl apply -f "$LAB/cluster/guardrails/"
  "$LAB/bin/issue-oncall-kubeconfig.sh" "$STATE/oncall.kubeconfig"
  local ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5)
  retry 60 2 ssh -nT "${ssh_opts[@]}" dev-machine true || die "dev-machine is not reachable over SSH"
  scp -q "${ssh_opts[@]}" "$STATE/oncall.kubeconfig" dev-machine:/tmp/oncall.kubeconfig
  ssh -nT "${ssh_opts[@]}" dev-machine '
    install -D -m 0600 -o laborant -g laborant /tmp/oncall.kubeconfig /home/laborant/.kube/config &&
    install -D -m 0600 /tmp/oncall.kubeconfig /root/.kube/config &&
    rm -f /tmp/oncall.kubeconfig'
}

stage_record() {
  local pv uuid
  pv="$(pv_name)"
  uuid="$(lvs --noheadings -o lv_uuid "lokivg/$pv" | tr -d ' ')"
  [ -n "$uuid" ] || die "can't read the LV UUID of $pv"
  umask 077
  cat > "$STATE/state.env" <<EOF
PV_NAME=$pv
LV_UUID=$uuid
STORED_CANARY=$(cat "$STATE/stored.token")
WAL_CANARY=$(cat "$STATE/wal.token")
EOF
  touch "$STATE/scenario-ready"
}

retry 180 1 api_ready || die "the API server isn't ready"
retry 120 1 node_ready || die "the node isn't ready"

stage 1-storage stage_storage
stage 2-workloads stage_workloads
stage 3-volume stage_volume
stage 4-loki stage_loki
stage 5-guardrails stage_guardrails
stage 6-record stage_record
log "the scenario is ready"
