# Spike results

The spikes from §11 of the plan (`plan-docs/BROKEN_LOKI_CHALLENGE_PLAN.md`), run on 2026-12-10 on stock
playgrounds built from `docs/spikes/spike-manifest.yaml`: `dev-machine` on
`ubuntu-k3s-dev-machine-e7654904`, and `cplane-01` on `ubuntu-k3s-server-e7654904` (k3s v1.37.3+k3s1,
Ubuntu 24.04.5, kernel 6.1.193) with a blank 3 GiB drive. Every result below was measured there.

## Changes to the plan

These results changed the design. The code already reflects them.

1. **Loki 3.7 refuses pushes at 90% disk usage (S1).** The ingester checks the WAL
   filesystem every 10 seconds (`ingester.wal.disk_full_threshold`, default 0.9) and rejects every
   push with `ErrReadOnly`, whose message is `Ingester is shutting down`. The check doesn't run during
   WAL replay, and it doesn't stop chunk flushes. With the team's rate limits (8 MB/s per tenant,
   3 MB/s per stream), a burst through the pod can't reliably jump from below 90% to 100% between two
   checks. So the history restore, the two canaries and the burst (plan stages 5 to 8) now run in a
   **Loki process on the node**, against the claim's LV mounted at `/var/loki`, with the same rendered
   config plus `-ingester.wal-disk-full-threshold=0`. The setup then checks that this Loki can't start
   on the full volume, and only then runs `helm install loki`. The pod crash-loops from its first
   start. There is no `kubectl delete pod` stage anymore. The setup runs Loki from a read-only
   mount of the imported Loki image, so the image doesn't carry a second copy.
2. **A ResourceQuota on `monitoring` (`requests.storage: 2Gi`).** lvm-localpv's controller accepts
   any resize, so a request that the volume group can't satisfy (for example 10Gi) updates the PV and
   the LVMVolume to 10Gi, and the node-side `lvextend` then fails with `exit status 5`. The claim stays
   in `NodeResizePending` for good. `RecoverVolumeExpansionFailure` is on in 1.37, but it doesn't help
   after a node-side failure that the driver reports as `Internal`. The quota rejects such a request
   when it is made, with `exceeded quota: storage, requested: requests.storage=9728Mi, ...`. `oncall`
   can read the quota but can't change it.
3. **Volume usage comes from `df` on the node (S2).** The kubelet reports no volume stats for these
   CSI volumes, so the graders find the LV's mount with `findmnt -S /dev/mapper/lokivg-<pv>`.
4. **The Loki memory limit is 1Gi.** At 768Mi, Loki was OOM-killed during a fast fill and on a broad
   30-day `{job=~".+"}` query. The graders only run narrow queries (a ten-minute window around each
   canary).
5. **The StorageClass has `shared: "yes"`.** Without it, lvm-localpv refuses a second pod on an
   in-use volume (`verifyMount: device already mounted`). With it, a read-only inspection pod works.
   The claim-level `persistentVolumeClaim.readOnly: true` fails (`Can't mount, would change RO
   state`), so the policy message points at the container's `volumeMounts.readOnly`.

## Results

| # | Result |
| --- | --- |
| S1 | On a full volume, Loki 3.7.11 exits at startup with `level=error ... msg="error running loki" err="mkdir /var/loki/tsdb-shipper-active/scratch/filesystem_2024-04-01: no space left on device\nbuilding tsdb from WALs ..."` (the tsdb head manager), which `--previous` shows. Some runs failed one step later, writing `.../index-<hash>.staging`. Both canaries (one flushed into a chunk, one only in the WAL) can be queried after the expansion. WAL replay takes under a second. See also "Changes to the plan", item 1. |
| S2 | `lvm2` installs in 5 s. `pvcreate /dev/vdb` and `vgcreate lokivg` work (`dm_mod` is there). lvm-localpv 1.10.1 installs in 12 s on k3s 1.37. The LV is named after the PV. Online expansion under a crash-looping pod sets the claim's capacity in 6 to 7 s and grows ext4 while mounted. No kubelet volume stats (see item 3). |
| S3 | A manifest drive with only `size:` appears as an unformatted `/dev/vdb`. |
| S4 | With `cplane-01` on `noSSH`, `dev-machine` can't SSH to `cplane-01` (`Permission denied (publickey)`), and `cplane-01` can still SSH and `scp` to `dev-machine`. The handoff of the oncall kubeconfig works, and the base `kubeconfig-setup.service` must be masked so the admin kubeconfig doesn't reach `dev-machine`. |
| S5 | `helm upgrade` with a changed `singleBinary.persistence.size` fails: `StatefulSet.apps "loki" is invalid: spec.volumeClaimTemplates: Invalid value: ...: field is immutable`, and leaves a failed revision. `kubectl delete sts loki --cascade=orphan` followed by `helm upgrade` works as `oncall`. The new StatefulSet restarts `loki-0` once, on the same claim. |
| S6 | The back-off is the classic one: 10 s, 20 s, 40s (`back-off 40s restarting failed container=loki ...`), up to five minutes. After an expansion without a pod delete, Loki was ready 2.5 to 3.5 minutes later. |
| S7 | A history baked by a native Loki 3.7.11 with the chart's rendered config restores into the claim and can be queried (30 days back with `logcli`). lvm-localpv mounts an LV that was formatted on the node (`mkfs.ext4 -F -m0`) without formatting it again. Calibrated: 30 days push in 26 s, `HISTORY_BYTES=462016512`, `DAILY_BYTES=15377476` (about 14.7 MiB a day), 441 MiB of chunks, 93% of the 488 MiB filesystem. Restore: 2 s. Fill to 100% with a burst: 21 s. Setup stages 3 to 6 take 45 s. |
| S8 | The server base already has the k3s system images (`airgap-images.tar`, 185 MB). With the v1 images on 2026-12-10: `labctl challenge start` to `init_scenario_ready` passed took about 2.7 minutes, of which `loki-lab-setup.service` took 94 s. That is a little over the 2-minute target, so the init timeout is 480 s. |
| S9 | Yes. `examinerctl task wait` on `dev-machine` waits for tasks that run on `cplane-01`, so `.solution.sh` ends with those waits. On a fresh v1 attempt, `.solution.sh` passed all tasks in 193 s. |
| S10 | `retention_enabled: true` without a delete request store stops Loki: `CONFIG ERROR: invalid compactor config: compactor.delete-request-store should be configured when retention is enabled`. With `delete_request_store: filesystem`, Loki accepts even a 12h period, so the check keeps its own 24h floor. `/config` prints `retention_period` in Prometheus format (`168h` becomes `1w`, unset is `0s`), with `compaction_interval: 10m0s` and `retention_delete_delay: 2h0m0s`. |
| S11 | Not tried. The graders are baked into the image (`/opt/loki-lab-tasks`, mode 0700), which was the fallback. |
| S12 | As `oncall` from `dev-machine`: `helm upgrade` of chart 7.7.0 works (`rbac.namespaced: true`, rules sidecar off). The PVC patch, `kubectl delete pod`, the read-only inspection pod, `kubectl delete sts --cascade=orphan` and `.solution.sh` all work. Denied: PVC delete (policy, readable message), PV delete (RBAC), `nodes/proxy`, `kubectl debug node` and hostPath pods (Pod Security `baseline`), read-write pods and init containers on the claim (policy), quota changes (RBAC), `helm list -A` (no cluster-wide Secrets). `kubectl auth can-i get nodes/proxy` wrongly says `yes`, because it reads `proxy` as a name. |
| S13 | Later, with the replay tab. |

## Other findings

- k3s runs the controller manager with `--use-service-account-credentials`, so the policy can tell
  the StatefulSet controller's pod creation apart (`system:serviceaccount:kube-system:statefulset-controller`).
- `crane pull` by tag writes `RepoTags` as `docker.io/...`, and containerd imports the tarball under
  the name the pods use. The config digest in the tarball equals the one in the pinned platform
  manifest, which is how the Dockerfile verifies every airgap image.
- Alloy retries a failed batch with a back-off of up to five minutes and drops it after ten tries
  (`final error sending batch, no retries left, dropping data`). After the fix, new shop logs can take
  a few minutes to arrive.
- `kubectl logs --previous` fails with `unable to retrieve container logs` for a few seconds while the
  kubelet replaces a container. Later in the crash loop it works.
- Under `set -o pipefail`, `cmd | grep -q` can fail when `grep` exits early and `cmd` gets SIGPIPE.
  The scripts use `grep ... >/dev/null` instead.
- On the v1 attempt, a StatefulSet init container that wiped `/var/loki` (the path the policy
  allows by design) made `verify_logs_kept` fail for good 63 s later, with the failcheck message
  `Loki runs on its volume again, but the logs it stored before the outage are gone. Restart the
  challenge to try again.` Every other blocked path in §4 of the plan was denied for `oncall` with a
  readable message.
