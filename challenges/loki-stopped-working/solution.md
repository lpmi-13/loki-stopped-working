Loki crash-loops because its 512Mi volume is full, and it has never deleted a log line.
The fix grows the volume in place, which keeps all the data, and then turns on retention in the team's Helm values.

<!--more-->

Each step shows the command, what it printed in this cluster, and why the finding leads to the next step.
All the commands run on `dev-machine` as the `oncall` user.

## 1. Find Loki and look at its pods

Start with the namespaces:

```sh
kubectl get ns
```

```text
NAME              STATUS   AGE
default           Active   95m
kube-node-lease   Active   95m
kube-public       Active   95m
kube-system       Active   95m
logging           Active   31m
monitoring        Active   84m
openebs           Active   87m
shop              Active   31m
```

Loki usually lives in a namespace like `monitoring`, and Helm confirms it:

```sh
helm list -n monitoring
```

```text
NAME  NAMESPACE   REVISION  UPDATED                                  STATUS    CHART       APP VERSION
loki  monitoring  1         2026-12-10 16:18:18.236560133 +0000 UTC  deployed  loki-7.7.0  3.6.20
```

The `APP VERSION` column shows the chart's default version, and the team's values pin the image to Loki 3.7.11.
`helm list -A` fails for the `oncall` user, because Helm keeps its release records in Secrets, and `oncall` can only read the Secrets of `monitoring`.

Now look at the pods:

```sh
kubectl get pods -n monitoring
```

```text
NAME     READY   STATUS             RESTARTS      AGE
loki-0   0/1     CrashLoopBackOff   5 (82s ago)   4m31s
```

The single Loki pod never becomes ready, and its restart count keeps growing.
Kubernetes restarts the container after each crash and waits longer each time, up to five minutes.

The log collector in the `logging` namespace is `Running`.
It retries each batch of logs for about seven minutes, and it logs nothing until it gives up on one:

```sh
kubectl -n logging logs ds/alloy | grep level=error
```

```text
ts=2026-12-10T17:20:15.539943946Z level=error msg="final error sending batch, no retries left, dropping data" component_id=loki.write.default host=loki.monitoring.svc.cluster.local:3100 status=-1 ...
```

If the outage is only a few minutes old, the command prints nothing yet.
The error is a symptom, and an important one: from then on, the outage drops new logs for good.
The cause is in Loki itself.

## 2. Read the logs of the previous container

The logs of the container that crashed last are the most reliable place to find out why it crashed:

```sh
kubectl -n monitoring logs loki-0 --previous
```

While `kubectl get pods` shows the pod as `Error` instead of `CrashLoopBackOff`, the container that crashed is still the current one.
The command then fails with `unable to retrieve container logs`, because the container before it is already gone.
Run it without `--previous` to read the same error.

The last line is the reason (trimmed):

```text
level=error ts=2026-12-10T16:18:31.371229934Z caller=log.go:223 msg="error running loki" err="mkdir /var/loki/tsdb-shipper-active/scratch/filesystem_2024-04-01: no space left on device\nbuilding tsdb from WALs\n..."
```

At startup, Loki rebuilds its index from its write-ahead logs (WALs), and it can't even create a directory for that under `/var/loki`.
`no space left on device` means that the filesystem behind `/var/loki` is full.
The next question is which filesystem that is.

## 3. Follow `/var/loki` to the volume

The pod's description lists its mounts and volumes:

```sh
kubectl -n monitoring describe pod loki-0
```

```text
    Mounts:
      /etc/loki/config from config (rw)
      /etc/loki/runtime-config from runtime-config (rw)
      /var/loki from storage (rw)
...
Volumes:
  storage:
    Type:       PersistentVolumeClaim (a reference to a PersistentVolumeClaim in the same namespace)
    ClaimName:  storage-loki-0
    ReadOnly:   false
```

`/var/loki` is the `storage` volume, which is the PersistentVolumeClaim `storage-loki-0`.
The StatefulSet's `volumeClaimTemplates` created that claim for the pod `loki-0`, which is where the name comes from.

```sh
kubectl -n monitoring get pvc storage-loki-0
```

```text
NAME             STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
storage-loki-0   Bound    pvc-8654e629-98d1-442c-99a9-79653bb33943   512Mi      RWO            openebs-lvm    <unset>                 59s
```

## 4. Confirm that the volume is full

`kubectl exec` can't help here.
A crashing container isn't running most of the time, and Loki's image is distroless, so it has no shell anyway.
Another pod can mount the same claim, though.
In this cluster, a policy allows only Loki to write to the claim, so the pod must mount it read-only:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: inspect-loki-storage
  namespace: monitoring
spec:
  containers:
    - name: inspect
      image: busybox:1.38.0
      command: ["sleep", "3600"]
      volumeMounts:
        - name: storage
          mountPath: /var/loki
          readOnly: true
  volumes:
    - name: storage
      persistentVolumeClaim:
        claimName: storage-loki-0
```

Without `readOnly: true`, the API server rejects the pod with a message that says why:

```text
The pods "inspect-loki-storage" is invalid: : ValidatingAdmissionPolicy 'protect-loki-volume' with binding 'protect-loki-volume' denied request: storage-loki-0 holds the team's only copy of its logs. Only Loki may write to it. Other pods can mount it read-only: set readOnly: true on the container's volumeMount.
```

With the pod running, check the usage:

```sh
kubectl -n monitoring exec inspect-loki-storage -- df -h /var/loki
kubectl -n monitoring exec inspect-loki-storage -- \
  du -sh /var/loki/chunks /var/loki/wal /var/loki/tsdb-shipper-active /var/loki/compactor
```

```text
Filesystem                Size      Used Available Use% Mounted on
/dev/mapper/lokivg-pvc--8654e629--98d1--442c--99a9--79653bb33943
                        487.2M    477.0M         0 100% /var/loki
440.3M  /var/loki/chunks
36.3M   /var/loki/wal
380.0K  /var/loki/tsdb-shipper-active
4.0K    /var/loki/compactor
```

The volume is 100% full, and almost all of it is `chunks/`, which holds the stored log data.
`/var/loki/chunks/index` has one index table per day, about 30 of them.
Loki has kept every log line since it was installed, and it has never deleted anything.

## 5. Make room without losing data

The first fix should keep every byte of the existing data, so check whether the volume can grow in place:

```sh
kubectl get storageclass
```

```text
NAME                    PROVISIONER            RECLAIMPOLICY   VOLUMEBINDINGMODE   ALLOWVOLUMEEXPANSION   AGE
openebs-lvm (default)   local.csi.openebs.io   Delete          Immediate           true                   32m
```

`ALLOWVOLUMEEXPANSION` is `true`, so a bigger request on the claim is enough:

```sh
kubectl -n monitoring patch pvc storage-loki-0 --type merge \
  -p '{"spec":{"resources":{"requests":{"storage":"1Gi"}}}}'
```

The CSI driver grows the logical volume and the ext4 filesystem on it while it stays mounted.
Within seconds, the claim's `CAPACITY` shows `1Gi`.
The `monitoring` namespace has a storage quota of 2Gi (`kubectl -n monitoring describe quota`), so the API server rejects a bigger request with an `exceeded quota` error.
Without a quota, a request that the storage behind the class can't satisfy may get stuck half-way: here, the driver would accept it, fail to grow the volume on the node, and leave the claim waiting for good.

Loki starts on its own at its next restart, but the crash loop's back-off can delay that by up to five minutes.
Deleting the pod restarts it at once, and the StatefulSet recreates it with the same claim:

```sh
kubectl -n monitoring delete pod loki-0
kubectl -n monitoring rollout status sts/loki
```

On startup, Loki replays its write-ahead log, so the logs it received just before the volume filled up come back too.
Check that both old and new logs can be queried:

```sh
kubectl -n monitoring port-forward svc/loki 3100:3100 &
logcli query --since=1h --limit=5 '{namespace="shop", app="checkout"}'
logcli query --since=720h --forward --limit=5 '{namespace="shop", app="cart"}'
```

The first query shows the latest logs, and the second one shows the oldest logs of the last 30 days.
Alloy waits up to five minutes between its retries, so new logs can take a few minutes to show up.
The batches that it gave up on during the outage are lost, which is one more reason to fix an outage like this one quickly.

Grow the volume with enough headroom.
Loki 3.7 rejects pushes while its volume is 90% full or more, and it answers them with the confusing error `Ingester is shutting down`.
Its own logs show the real reason, `disk usage exceeded threshold, throttling writes`.

## 6. Make sure it doesn't happen again

Loki is working again, but nothing has changed in how it uses the volume, so it will fill up again.
The reason is in its configuration.
By default, Loki's compactor never deletes old logs.
The running configuration shows it:

```sh
curl -s localhost:3100/config | yq '.compactor.retention_enabled, .limits_config.retention_period'
```

```text
false
0s
```

To choose a retention period, work out how much a day of logs takes.
About 440 MiB of chunks for about 30 days of logs is about 15 MiB a day.
The hint of the last check gives the same rate.
Keep the steady state well below the volume's size, because a burst of logs (the kind that filled the volume this time) needs room too.
On 1 GiB, 80% allows up to about 55 days.
Seven days, about 105 MiB, leaves plenty of room and is a common choice for operational logs.

Set it where the team deploys from, which is the Helm values in `~/platform`:

```yaml
loki:
  compactor:
    retention_enabled: true
    delete_request_store: filesystem
  limits_config:
    retention_period: 168h
```

Then deploy it the way the README describes:

```sh
cd ~/platform
helm upgrade loki charts/loki-7.7.0.tgz -n monitoring -f loki/values.yaml
kubectl -n monitoring rollout status sts/loki
```

Each of the three keys matters:

- `retention_period` alone does nothing. The compactor only applies it when `retention_enabled` is `true`, and this is a common mistake.
- With retention on, Loki refuses to start without `delete_request_store`. Its log says `CONFIG ERROR: invalid compactor config: compactor.delete-request-store should be configured when retention is enabled`.
- Loki's documentation sets the shortest retention period at 24 hours.

The volume doesn't shrink at once.
The compactor runs every 10 minutes, and it deletes the chunks it has marked only after `retention_delete_delay`, which is two hours by default.

Editing the `loki` ConfigMap with `kubectl` and restarting the pod would also turn retention on, but only until the team's next `helm upgrade`.
That upgrade would render the ConfigMap from the values again and turn retention off without anyone noticing.
The values file is the place that the next deploy reads, so the fix belongs there (and in the team's repository).

## 7. Bring the Helm values in line with the claim

The values still say `singleBinary.persistence.size: 512Mi`, while the claim is now 1Gi.
That size only feeds the StatefulSet's `volumeClaimTemplates`, which Kubernetes doesn't let you change.
Setting it to `1Gi` and running `helm upgrade` fails:

```text
Error: UPGRADE FAILED: ... StatefulSet.apps "loki" is invalid: spec.volumeClaimTemplates: Invalid value: ...: field is immutable
```

To change it, delete only the StatefulSet object and keep its pod and claim, then upgrade:

```sh
kubectl -n monitoring delete sts loki --cascade=orphan
helm upgrade loki charts/loki-7.7.0.tgz -n monitoring -f loki/values.yaml
```

Helm recreates the StatefulSet with the new template, and the StatefulSet adopts `loki-0` and its claim, then restarts the pod once.
Until then, the old value does no harm, because the claim already exists and keeps its size.

## 8. Other fixes and what they cost

Several quick fixes make Loki start again and cost data:

- **Deleting the claim (or its PersistentVolume).** The class's reclaim policy is `Delete`, so the logical volume and 30 days of logs go with it. In this cluster, a policy blocks it.
- **Deleting `wal/` to free space.** Loki starts, but the logs it received just before the outage were only in the write-ahead log, and they are gone.
- **Reinstalling Loki without persistence, or on a new volume.** The old logs stay behind on the old volume, and the new Loki doesn't see them.

Two more fixes are fine in an emergency, as long as the team knows what they cost:

- **Deleting the oldest chunk files by hand.** It frees space at once, but Loki's index still lists those chunks, so queries over those days return errors or partial results until retention cleans up the index. Agree on it with the team first.
- **Migrating to a new, bigger claim.** It is the way out when the StorageClass can't expand volumes: stop Loki, copy `/var/loki` into the new claim with a pod that mounts both, and point Loki at the new claim. It takes longer, and the copy is a new chance to lose data.

## Summary

The investigation starts with the namespace and the pods, reads the previous container's logs, and follows the error's path to the mount, the claim, and the StorageClass.
It confirms that the volume is full before changing anything, picks the fix that keeps all the data, and checks that the old logs are still there.
Getting Loki to start again is only half of the work.
The other half is to find out why the volume filled up, size the retention from the daily volume of logs, and make the change where the team deploys from, so that the next deploy doesn't undo it.
