#!/bin/bash
# Build the broken scenario on cplane-01, once (loki-lab-setup.service). The
# service starts alongside k3s. As soon as the API server answers, it does two
# things at the same time:
#
#   volume   prepare-volume.sh, in the background: create Loki's logical
#            volume, restore the baked history, and fill the volume with a
#            Loki process on the node (see that script). It only needs the
#            cluster for the names of the shop's pods.
#   cluster  lvm-localpv's node plugin (rendered from its chart at image build
#            time), the namespaces, the StorageClass, the shop, Loki's PV and
#            claim (bound to the volume above), the guard rails, and the
#            oncall kubeconfig for dev-machine.
#
# When both are done, helm installs Loki on the full volume, the setup waits
# for the pod to crash on it, and records the scenario, which completes the
# init task. Only then does it import the images that the scenario doesn't
# need (see Dockerfile.cplane), install Alloy, and start lvm-localpv's
# controller. Nothing waits for a pod to become ready unless the next step
# needs it.
#
# A rerun after a failure repeats every step: they are all idempotent, and the
# volume is prepared again only until Loki has been installed on it. Once the
# scenario is recorded, a rerun only repeats the last part, so it never
# touches Loki while the learner works on it.
set -euo pipefail

LAB=/opt/loki-lab
STATE=/var/lib/loki-lab
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
export HOME=/root
install -d -m 0700 "$STATE"

log() { echo "[loki-lab $(date +%T.%3N)] $*"; }
die() { echo "[loki-lab] ERROR: $*" >&2; exit 1; }

# until_ok <seconds> <command...>: run the command every 0.2 s until it
# succeeds, for at most <seconds>.
until_ok() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.2
  done
}

bg_pids=()
trap 'kill "${bg_pids[@]}" 2>/dev/null || true' EXIT
trap 'exit 143' TERM INT

# api <path>: GET from the API server with k3s's admin certificate. The
# polling loops use curl, which costs a quarter of the CPU time of kubectl,
# while k3s still starts up on the node's two CPUs.
K3S_TLS=/var/lib/rancher/k3s/server/tls
api() {
  curl -fsS --max-time 3 --cacert "$K3S_TLS/server-ca.crt" \
    --cert "$K3S_TLS/client-admin.crt" --key "$K3S_TLS/client-admin.key" \
    "https://127.0.0.1:6443$1" 2>/dev/null
}
api_ready() { [ "$(api /readyz)" = "ok" ]; }
apply() { kubectl apply --server-side --force-conflicts "$@"; }
# render <file>: a template from cluster/ with this boot's names filled in.
render() {
  sed -e "s/__PV_NAME__/$PV_NAME/g" -e "s/__PROVISIONER_ID__/$PROVISIONER_ID/g" "$LAB/cluster/$1"
}
csi_registered() {
  api /apis/storage.k8s.io/v1/csinodes/cplane-01 \
    | jq -e '[.spec.drivers[]?.name] | index("local.csi.openebs.io") != null' >/dev/null
}
# The pod restarted after crashing on the full volume. wait_scenario.sh
# checks the same. The error is in the log of the last container that ran: the
# previous one, or the current one while it waits to restart.
crash_looping() {
  local restarts
  restarts="$(api /api/v1/namespaces/monitoring/pods/loki-0 | jq -r '.status.containerStatuses[0].restartCount // 0')"
  [ "${restarts:-0}" -ge 1 ] \
    && { api "/api/v1/namespaces/monitoring/pods/loki-0/log?previous=true"
         api /api/v1/namespaces/monitoring/pods/loki-0/log; } | grep 'no space left on device' >/dev/null
}

# unpack_images <ref>...: unpack images as soon as k3s has imported them. k3s
# imports without unpacking, so the first container of an image unpacks it,
# which took lvm-localpv's node plugin 2.7 s while Loki's pod waited for it.
# ctr unpacks an image to mount it. Best effort: the kubelet unpacks whatever
# is left.
unpack_images() {
  local ref dir=/run/loki-lab-unpack
  mkdir -p "$dir"
  for ref in "$@"; do
    if until_ok 60 k3s ctr -n k8s.io images mount --snapshotter overlayfs "$ref" "$dir" >/dev/null 2>&1; then
      k3s ctr -n k8s.io images unmount --rm "$dir" >/dev/null 2>&1 || true
    fi
  done
}

# import_later <name>: import /opt/loki-lab/images/<name>.tar with the labels
# that k3s gives the images it imports, and unpack it.
import_later() {
  k3s ctr -n k8s.io images import --snapshotter overlayfs \
    --label io.cattle.k3s.pinned=pinned --label io.cri-containerd.pinned=pinned \
    --label io.cri-containerd.image=managed "$LAB/images/$1.tar" >/dev/null
}

hand_over_kubeconfig() {
  local ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5)
  "$LAB/bin/issue-oncall-kubeconfig.sh" "$STATE/oncall.kubeconfig"
  until_ok 120 ssh -nT "${ssh_opts[@]}" dev-machine true || die "dev-machine is not reachable over SSH"
  scp -q "${ssh_opts[@]}" "$STATE/oncall.kubeconfig" dev-machine:/tmp/oncall.kubeconfig
  ssh -nT "${ssh_opts[@]}" dev-machine '
    install -D -m 0600 -o laborant -g laborant /tmp/oncall.kubeconfig /home/laborant/.kube/config &&
    install -D -m 0600 /tmp/oncall.kubeconfig /root/.kube/config &&
    rm -f /tmp/oncall.kubeconfig'
}

# --- names that stay the same across reruns -------------------------------------

# Loki's PV and its logical volume share this name, as with a provisioned volume.
[ -s "$STATE/pv-name" ] || echo "pvc-$(cat /proc/sys/kernel/random/uuid)" > "$STATE/pv-name"
PV_NAME="$(cat "$STATE/pv-name")"
# The csi-provisioner records its start time (ms) and a random number in the PVs it creates.
[ -s "$STATE/provisioner-id" ] \
  || echo "$(date +%s%3N)-$(( RANDOM % 9000 + 1000 ))-local.csi.openebs.io" > "$STATE/provisioner-id"
PROVISIONER_ID="$(cat "$STATE/provisioner-id")"

# --- the scenario ------------------------------------------------------------------

build_scenario() {
  until_ok 300 api_ready || die "the API server isn't ready"
  # Not fatal: k3s applies the same permissions a few seconds later.
  apply -f "$LAB/cluster/k3s-early-rbac.yaml" >/dev/null || log "the early RBAC for k3s is not applied"
  log "the API server is ready"

  # prepare-volume.sh unpacks the Loki image.
  unpack_images docker.io/openebs/lvm-driver:1.10.1 \
    registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.13.0 &
  bg_pids+=("$!")

  # The volume in the background, while the cluster starts.
  volume_pid=""
  if [ ! -f "$STATE/volume.done" ]; then
    log "preparing the volume $PV_NAME"
    "$LAB/bin/prepare-volume.sh" "$PV_NAME" &
    volume_pid=$!
    bg_pids+=("$volume_pid")
  fi

  hand_over_kubeconfig >"$STATE/kubeconfig.log" 2>&1 &
  kubeconfig_pid=$!
  bg_pids+=("$kubeconfig_pid")

  apply -f "$LAB/cluster/namespaces.yaml" -f "$LAB/lvm-localpv.yaml" -f "$LAB/cluster/storageclass.yaml"
  render storage-loki-0.yaml | apply -f -
  # After the claim: a new ResourceQuota rejects every claim until the quota
  # controller has counted the namespace's usage.
  apply -f "$LAB/cluster/guardrails/"
  kubectl wait --for condition=established --timeout=120s crd/lvmvolumes.local.openebs.io >/dev/null
  render lvmvolume-loki-0.yaml | apply -f -
  log "lvm-localpv's resources, the claim and the guard rails are applied"

  # Then what makes pods. A pod that starts before flannel has written its
  # subnet file gets no sandbox, and the kubelet retries it 10 to 14 s later.
  # Flannel waits for the node's pod CIDR, which the controller manager
  # assigns at the same time as it creates the first pods.
  until_ok 120 test -s /run/flannel/subnet.env || die "flannel has not started"
  apply -f "$LAB/lvm-localpv-node.yaml" -f "$LAB/cluster/shop.yaml"
  log "lvm-localpv's node plugin and the shop are applied"

  # Loki's pod needs the volume, and lvm-localpv's node plugin to mount it.
  if [ -n "$volume_pid" ]; then
    wait "$volume_pid" || die "the volume could not be prepared (see the log above)"
  fi
  [ -f "$STATE/volume.done" ] || die "the volume is not prepared"
  ! mountpoint -q /var/loki || die "/var/loki is still mounted on the node"
  until_ok 180 csi_registered || die "lvm-localpv's node plugin did not register"
  log "the volume is ready, and lvm-localpv can mount it"

  helm upgrade --install loki "$LAB/charts/loki-7.7.0.tgz" \
    -n monitoring -f "$LAB/platform/loki/values.yaml" >"$STATE/loki-install.log" 2>&1 \
    || { cat "$STATE/loki-install.log" >&2; die "helm install loki failed"; }
  until_ok 300 crash_looping || die "loki-0 did not crash on the full volume"
  log "loki-0 crashes on the full volume"

  wait "$kubeconfig_pid" || { cat "$STATE/kubeconfig.log" >&2; die "the oncall kubeconfig could not be handed to dev-machine"; }
  kubectl -n shop wait deploy --all --for=condition=Available --timeout=120s >/dev/null

  # --- record ------------------------------------------------------------------------

  uuid="$(lvs --noheadings -o lv_uuid "lokivg/$PV_NAME" | tr -d ' ')"
  [ -n "$uuid" ] || die "can't read the LV UUID of $PV_NAME"
  (
    umask 077
    cat > "$STATE/state.env" <<EOF
PV_NAME=$PV_NAME
LV_UUID=$uuid
STORED_CANARY=$(cat "$STATE/stored.token")
WAL_CANARY=$(cat "$STATE/wal.token")
EOF
  )
  touch "$STATE/scenario-ready"
  log "the scenario is ready, $(cut -d' ' -f1 /proc/uptime) s after boot"
}

# --- what the scenario doesn't wait for -----------------------------------------------

# Alloy only ships logs once Loki works again, lvm-localpv's controller is
# only needed to resize a volume, and busybox is for the learner. Their images
# took 2.9 s to import and 12 s of CPU to unpack, on the two CPUs that the
# scenario needs until Loki crashes.
finish_platform() {
  import_later alloy
  helm upgrade --install alloy "$LAB/charts/alloy-1.16.1.tgz" \
    -n logging -f "$LAB/platform/alloy/values.yaml" >"$STATE/alloy-install.log" 2>&1 \
    || { cat "$STATE/alloy-install.log" >&2; die "helm install alloy failed"; }
  log "Alloy is installed"
  local image
  for image in csi-provisioner csi-resizer csi-snapshotter snapshot-controller; do
    import_later "$image"
  done
  apply -f "$LAB/lvm-localpv-controller.yaml"
  import_later busybox
  if kubectl get clusterrolebinding system:k3s-controller k3s-cloud-controller-manager >/dev/null 2>&1; then
    kubectl delete -f "$LAB/cluster/k3s-early-rbac.yaml" --ignore-not-found >/dev/null
  fi
  log "the lab is complete, $(cut -d' ' -f1 /proc/uptime) s after boot"
}

if [ -f "$STATE/scenario-ready" ]; then
  log "the scenario is ready already"
else
  build_scenario
fi
finish_platform
