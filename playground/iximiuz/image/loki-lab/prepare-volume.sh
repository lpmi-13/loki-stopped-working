#!/bin/bash
# Prepare Loki's volume on the node, while the cluster starts up. setup.sh
# starts this in the background once the API server answers, and registers the
# result as the PV of storage-loki-0.
#
#   prepare-volume.sh <lv name>
#
# The logical volume lokivg/<lv name> ends up as Loki's pod will find it:
#   - the baked 30 days of history;
#   - the stored canary, pushed and flushed into a chunk;
#   - the WAL canary, pushed but left in the write-ahead log;
#   - a burst of payments logs that fills the volume to 100%.
#
# A Loki process on the node writes all of it, with the config the chart
# renders, except that:
#   - loki-node-config.yaml has no cluster to find: no memberlist peers, the
#     rings in memory, and the scheduler and the compactor in the same process.
#     Loki is then ready in under a second instead of after 16 seconds.
#   - -ingester.wal-disk-full-threshold=0: Loki 3.7 rejects pushes while its
#     volume is 90% full or more, and checks that every 10 seconds, so only a
#     burst that fills the rest between two checks gets the volume to 100%.
# The canaries and the burst carry the names of the shop's live pods, so this
# script waits for those pods to exist before it pushes anything.
#
# Loki is then killed with SIGKILL. It writes each push to its WAL before it
# answers, so nothing it accepted is lost. A graceful stop would retry its
# shutdown flush on the full volume until it was killed anyway. Last, the
# script checks that Loki can't start on the full volume, which is how the pod
# will fail.
set -euo pipefail

LV="${1:?usage: prepare-volume.sh <lv name>}"
LAB=/opt/loki-lab
STATE=/var/lib/loki-lab
DEV="/dev/lokivg/$LV"
SIZE_BYTES=536870912   # 512Mi, the size of storage-loki-0 (cluster/storage-loki-0.yaml)
LOKI_IMAGE=docker.io/grafana/loki:3.7.11
install -d -m 0700 "$STATE"

log() { echo "[loki-lab volume $(date +%T.%3N)] $*"; }
die() { echo "[loki-lab volume] ERROR: $*" >&2; exit 1; }

# until_ok <seconds> <command...>: run the command every 0.1 s until it
# succeeds, for at most <seconds>.
until_ok() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

URL=http://127.0.0.1:3100
# Loki on the node runs as uid 10001 (the pod's user), so its binary and
# runtime config live outside the root-only $STATE. The binary runs from the
# Loki image, mounted at LOKI_IMAGE_MNT.
NODE_DIR=/var/lib/loki-lab-node
LOKI_IMAGE_MNT=/run/loki-lab-loki-image
NODE_LOKI_BIN="$LOKI_IMAGE_MNT/usr/bin/loki"
NODE_LOKI_FLAGS=(
  -config.file="$LAB/loki-node-config.yaml"
  -runtime-config.file="$NODE_DIR/runtime-config.yaml"
  -target=all
  -ingester.min-ready-duration=0s
  -ingester.wal-disk-full-threshold=0
  -distributor.ingestion-rate-limit-mb=1024
  -distributor.ingestion-burst-size-mb=2048
  -ingester.per-stream-rate-limit=512MB
  -ingester.per-stream-rate-limit-burst=1024MB
)
loki_pid=""
burst_pids=()
mount_pid=""

ready() { [ "$(curl -fs --max-time 1 "$URL/ready" 2>/dev/null)" = "ready" ]; }
# metric <name>: the sum of all series of a metric, whatever their labels.
metric() {
  curl -fs --max-time 5 "$URL/metrics" \
    | awk -v m="$1" '{ n = $1; sub(/\{.*/, "", n) } n == m { s += $2 } END { print s + 0 }'
}
avail_bytes() { df --output=avail -B1 /var/loki | tail -n 1 | tr -d ' '; }
full_or_burst_done() { [ "$(avail_bytes)" -eq 0 ] || ! kill -0 "${burst_pids[@]}" 2>/dev/null; }

loki_start() { # loki_start <log file>
  (cd / && exec setpriv --reuid=10001 --regid=10001 --clear-groups "$NODE_LOKI_BIN" "${NODE_LOKI_FLAGS[@]}") >"$1" 2>&1 &
  loki_pid=$!
}

loki_kill() {
  [ -n "$loki_pid" ] || return 0
  kill -KILL "$loki_pid" 2>/dev/null || true
  wait "$loki_pid" 2>/dev/null || true
  loki_pid=""
}

cleanup() {
  [ "${#burst_pids[@]}" -eq 0 ] || kill "${burst_pids[@]}" 2>/dev/null || true
  [ -z "$mount_pid" ] || { kill "$mount_pid" 2>/dev/null; wait "$mount_pid" 2>/dev/null; } || true
  loki_kill
  if mountpoint -q "$LOKI_IMAGE_MNT"; then
    k3s ctr -n k8s.io images unmount --rm "$LOKI_IMAGE_MNT" >/dev/null 2>&1 || umount "$LOKI_IMAGE_MNT" || true
  fi
  if mountpoint -q /var/loki; then
    umount /var/loki || true
  fi
  rm -rf "$NODE_DIR"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

# Mount the Loki image that k3s imported at boot (read-only), once k3s has
# imported it. ctr unpacks the image to mount it, which Loki's pod then
# doesn't have to do. cleanup unmounts it.
mount_loki_image() {
  install -d -m 0755 "$NODE_DIR" "$LOKI_IMAGE_MNT"
  # The chart mounts an empty runtime config at a path that only exists in the pod.
  echo '{}' > "$NODE_DIR/runtime-config.yaml"
  until_ok 120 k3s ctr -n k8s.io images mount --snapshotter overlayfs "$LOKI_IMAGE" "$LOKI_IMAGE_MNT" >/dev/null 2>&1 \
    || die "can't mount $LOKI_IMAGE"
  [ -x "$NODE_LOKI_BIN" ] || die "$LOKI_IMAGE has no $NODE_LOKI_BIN"
  log "the Loki image is mounted"
}

# shop_pod <app>: the name of the shop's pod for <app>, once the cluster has
# it. The loop uses curl with k3s's admin certificate, which costs a quarter of
# the CPU time of kubectl, while the cluster still starts up.
K3S_TLS=/var/lib/rancher/k3s/server/tls
shop_pod() {
  local name="" deadline=$((SECONDS + 300))
  until [ -n "$name" ]; do
    [ "$SECONDS" -lt "$deadline" ] || die "the shop has no $1 pod"
    name="$(curl -fsS --max-time 3 --cacert "$K3S_TLS/server-ca.crt" \
      --cert "$K3S_TLS/client-admin.crt" --key "$K3S_TLS/client-admin.key" \
      "https://127.0.0.1:6443/api/v1/namespaces/shop/pods?labelSelector=app.kubernetes.io%2Fname%3D$1" 2>/dev/null \
      | jq -r '.items[0].metadata.name // empty')" || true
    [ -n "$name" ] || sleep 0.2
  done
  echo "$name"
}

push_canary() { # push_canary <name> <pod>: push a checkout line that carries a fresh token
  local token
  token="ckpt-$(date +%s)-$(openssl rand -hex 6)"
  "$LAB/bin/history-gen" canary -url "$URL" -pod "$2" -service checkout -token "$token" >/dev/null
  echo "$token" > "$STATE/$1.token"
}

canary_found() { # canary_found <token>: the line can be queried
  local token="$1" ts
  ts="$(echo "$token" | cut -d- -f2)"
  curl -fs --max-time 10 -G "$URL/loki/api/v1/query_range" \
    --data-urlencode "query={namespace=\"shop\", app=\"checkout\"} |= \"$token\"" \
    --data-urlencode "start=$(( (ts - 300) * 1000000000 ))" \
    --data-urlencode "end=$(( (ts + 300) * 1000000000 ))" \
    --data-urlencode limit=5 \
    | jq -e '[.data.result[].values[]] | length > 0' >/dev/null 2>&1
}

flushed_since() { # flushed_since <chunks flushed before>
  [ "$(metric loki_ingester_flush_queue_length)" = "0" ] \
    && awk -v a="$(metric loki_ingester_chunks_flushed_total)" -v b="$1" 'BEGIN { exit !(a > b) }'
}

# Push payments logs, as a retry storm would, until the volume has no space
# left. Two pushers, because each one waits for Loki's answer before it makes
# its next batch: together they keep both CPUs busy, and fill the volume 20%
# sooner.
fill_volume() { # fill_volume <payments pod>
  local _
  for _ in 1 2; do
    "$LAB/bin/history-gen" burst -url "$URL" -pod "$1" -service payments -max 3m \
      >>"$STATE/burst.log" 2>&1 &
    burst_pids+=("$!")
  done
  until_ok 180 full_or_burst_done || true
  # A few more pushes, so the last writes hit the full volume too.
  sleep 0.5
  kill "${burst_pids[@]}" 2>/dev/null || true
  wait "${burst_pids[@]}" 2>/dev/null || true
  burst_pids=()
  log "the volume after the burst: $(df -h --output=used,avail,pcent /var/loki | tail -n 1)"
}

# fails_full <log file>: Loki exits because the volume is full (0), or it
# becomes ready (1, and Loki keeps running). Anything else stops the setup.
fails_full() {
  loki_start "$1"
  for _ in $(seq 1 600); do
    if ! kill -0 "$loki_pid" 2>/dev/null; then
      wait "$loki_pid" 2>/dev/null || true
      loki_pid=""
      grep -q 'no space left on device' "$1" && return 0
      tail -n 20 "$1" >&2
      die "Loki on the node exited for another reason"
    fi
    ready && return 1
    sleep 0.1
  done
  die "Loki on the node neither failed nor became ready"
}

# --- the volume ----------------------------------------------------------------

if mountpoint -q /var/loki; then
  umount /var/loki
fi
# The binary in the background: unpacking the image takes CPU, the restore below disk.
mount_loki_image &
mount_pid=$!
if ! lvs "lokivg/$LV" >/dev/null 2>&1; then
  # The arguments lvm-localpv uses (buildLVMCreateArgs in lvm-localpv 1.10.1).
  lvcreate -q -L "${SIZE_BYTES}b" -n "$LV" lokivg -y
fi
until_ok 30 test -b "$DEV" || die "$DEV did not appear"
# lvm-localpv formats a new volume with these options, and it leaves a volume
# that already has ext4 on it alone.
mkfs.ext4 -q -F -m0 "$DEV"
install -d /var/loki
mount "$DEV" /var/loki
tar -C /var/loki -xf "$LAB/history/history.tar"
chown 10001:10001 /var/loki
log "the volume with the history: $(df -h --output=used,avail,pcent /var/loki | tail -n 1)"

wait "$mount_pid" || die "can't mount $LOKI_IMAGE"
mount_pid=""
loki_start "$STATE/node-loki.log"
until_ok 120 ready || { tail -n 20 "$STATE/node-loki.log" >&2; die "Loki on the node did not become ready"; }
log "Loki on the node is ready"

checkout_pod="$(shop_pod checkout)"
payments_pod="$(shop_pod payments)"
log "the shop's pods: $checkout_pod, $payments_pod"

before="$(metric loki_ingester_chunks_flushed_total)"
push_canary stored "$checkout_pod"
curl -fsS -X POST "$URL/flush"
until_ok 60 flushed_since "$before" || die "the stored canary was not flushed"
until_ok 10 canary_found "$(cat "$STATE/stored.token")" || die "the stored canary can't be queried"

push_canary wal "$checkout_pod"
until_ok 10 canary_found "$(cat "$STATE/wal.token")" || die "the WAL canary can't be queried"
log "both canaries are stored"

for attempt in 1 2 3; do
  fill_volume "$payments_pod"
  loki_kill
  if fails_full "$STATE/node-loki-check-$attempt.log"; then
    umount /var/loki
    touch "$STATE/volume.done"
    log "the volume is full, and Loki can't start on it"
    exit 0
  fi
  log "Loki still starts on the volume (attempt $attempt), so it isn't full yet"
done
die "the volume could not be filled"
