# Platform: logging stack

This repository holds the Helm values for the logging stack of the shop cluster.

| Component | Namespace | Chart | Values |
| --- | --- | --- | --- |
| Loki (single binary) | `monitoring` | `charts/loki-7.7.0.tgz` | `loki/values.yaml` |
| Alloy (log collector) | `logging` | `charts/alloy-1.16.1.tgz` | `alloy/values.yaml` |

Alloy runs on every node, reads the logs of the pods in the `shop` namespace,
and pushes them to Loki at `http://loki.monitoring.svc.cluster.local:3100`.

## Deploying Loki

The on-call engineer deploys Loki. Run this from this directory:

```sh
helm upgrade --install loki charts/loki-7.7.0.tgz -n monitoring -f loki/values.yaml
```

Change `loki/values.yaml` first, then deploy. Changes made with `kubectl`
directly are lost on the next deploy.

## Alloy

The cluster admins deploy Alloy. On-call can read the `logging` namespace but
can't change it.

## Querying logs

Loki has no ingress. Forward its port, then use `logcli`:

```sh
kubectl -n monitoring port-forward svc/loki 3100:3100
logcli query '{namespace="shop", app="checkout"}'
```
