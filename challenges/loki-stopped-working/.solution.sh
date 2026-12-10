#!/bin/bash
# Solves the challenge from dev-machine, as laborant (the oncall user).
set -euo pipefail

# 1. Make room: the StorageClass allows volume expansion, so grow the claim.
kubectl -n monitoring patch pvc storage-loki-0 --type merge \
  -p '{"spec":{"resources":{"requests":{"storage":"1Gi"}}}}'
kubectl -n monitoring wait pvc/storage-loki-0 \
  --for=jsonpath='{.status.capacity.storage}'=1Gi --timeout=120s

# 2. Restart Loki now instead of waiting out the crash loop's back-off.
kubectl -n monitoring delete pod loki-0
kubectl -n monitoring rollout status sts/loki --timeout=300s
examinerctl task wait verify_loki_serving --timeout 120s
examinerctl task wait verify_logs_kept --timeout 180s

# 3. Retention that fits: 7 days at about 15 MiB a day is about 105 MiB,
#    well below 80% of 1Gi. Set it where the team deploys from.
yq -i '.loki.compactor.retention_enabled = true
     | .loki.compactor.delete_request_store = "filesystem"
     | .loki.limits_config.retention_period = "168h"' ~/platform/loki/values.yaml
cd ~/platform
helm upgrade loki charts/loki-7.7.0.tgz -n monitoring -f loki/values.yaml
kubectl -n monitoring rollout status sts/loki --timeout=300s
examinerctl task wait verify_wont_happen_again --timeout 120s
