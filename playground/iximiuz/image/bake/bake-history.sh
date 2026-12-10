#!/bin/bash
# Bake Loki's history: run Loki with the config the chart renders from the
# team's values, push HISTORY_DAYS days of shop logs into it, flush, stop it,
# and pack its data directory. Runs once, in a build stage of
# Dockerfile.cplane (spike S7 ran the same script on a playground).
#
# Inputs (environment):
#   LOKI_BIN      the Loki binary (the same version the cluster runs)
#   HISTORY_GEN   the history-gen binary
#   LOKI_CONFIG   config.yaml rendered by `helm template` from platform/loki/values.yaml
#   OUT_DIR       where history.tar and expected.env are written
#   HISTORY_DAYS  days of history (default 30)
#   HISTORY_END   end of the history, RFC3339 (default: now)
#   MIN_BYTES / MAX_BYTES  fail unless the packed data is within this range
set -euo pipefail

: "${LOKI_BIN:?}" "${HISTORY_GEN:?}" "${LOKI_CONFIG:?}" "${OUT_DIR:?}"
HISTORY_DAYS="${HISTORY_DAYS:-30}"
HISTORY_END="${HISTORY_END:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
DATA=/var/loki          # common.path_prefix in the rendered config
URL=http://127.0.0.1:3100

grep -q "path_prefix: ${DATA}\$" "$LOKI_CONFIG" || { echo "unexpected path_prefix in $LOKI_CONFIG" >&2; exit 1; }
rm -rf "$DATA" && mkdir -p "$DATA" "$OUT_DIR" /etc/loki/runtime-config
echo '{}' > /etc/loki/runtime-config/runtime-config.yaml

# The same config as in the cluster, except that the bake may write old
# timestamps at full speed and has no Kubernetes services to talk to.
"$LOKI_BIN" -config.file="$LOKI_CONFIG" -target=all \
  -validation.reject-old-samples=false \
  -distributor.ingestion-rate-limit-mb=1024 \
  -distributor.ingestion-burst-size-mb=2048 \
  -ingester.per-stream-rate-limit=512MB \
  -ingester.per-stream-rate-limit-burst=1024MB \
  -common.compactor-grpc-address=127.0.0.1:9095 \
  -ingester.flush-on-shutdown=true \
  > /tmp/loki-bake.log 2>&1 &
loki_pid=$!
trap 'kill "$loki_pid" 2>/dev/null || true; tail -n 30 /tmp/loki-bake.log >&2' ERR

for _ in $(seq 1 120); do
  [ "$(curl -fs "$URL/ready" 2>/dev/null)" = "ready" ] && break
  kill -0 "$loki_pid" || { echo "Loki exited during startup" >&2; exit 1; }
  sleep 1
done
[ "$(curl -fs "$URL/ready")" = "ready" ]

start_s=$(date +%s)
"$HISTORY_GEN" history -url "$URL" -days "$HISTORY_DAYS" -end "$HISTORY_END"
echo "history pushed in $(( $(date +%s) - start_s ))s"

metric() { curl -fs "$URL/metrics" | awk -v m="$1" '$1 == m { s += $2 } END { print s + 0 }'; }
curl -fs -X POST "$URL/flush"
for _ in $(seq 1 300); do
  [ "$(metric loki_ingester_memory_chunks)" = "0" ] && [ "$(metric loki_ingester_flush_queue_length)" = "0" ] && break
  sleep 1
done
[ "$(metric loki_ingester_memory_chunks)" = "0" ] || { echo "chunks still in memory after flush" >&2; exit 1; }

kill -TERM "$loki_pid"
for _ in $(seq 1 120); do kill -0 "$loki_pid" 2>/dev/null || break; sleep 1; done
! kill -0 "$loki_pid" 2>/dev/null || { echo "Loki did not stop" >&2; exit 1; }
trap - ERR
grep -E 'level=(error|warn)' /tmp/loki-bake.log | grep -v -E 'memberlist|ratestore|empty ring' | tail -n 5 || true

# Pack what a running Loki keeps: the chunks (with any shipped index) and
# the TSDB head, which Loki turns into an index the next time it starts. The
# ingester WAL is empty after the flush, and the compactor rebuilds its own
# working directory.
chunk_bytes=$(du -sB1 "$DATA/chunks/fake" | cut -f1)
daily_bytes=$(( chunk_bytes / HISTORY_DAYS ))
tar -C "$DATA" --numeric-owner --owner=10001 --group=10001 \
  -cf "$OUT_DIR/history.tar" chunks tsdb-shipper-active
history_bytes=$(du -sB1 "$DATA/chunks" "$DATA/tsdb-shipper-active" | awk '{ s += $1 } END { print s }')

cat > "$OUT_DIR/expected.env" <<EOF
# Written by bake-history.sh when the image was built.
HISTORY_DAYS=${HISTORY_DAYS}
HISTORY_END=${HISTORY_END}
HISTORY_BYTES=${history_bytes}
DAILY_BYTES=${daily_bytes}
EOF
cat "$OUT_DIR/expected.env"

if [ -n "${MIN_BYTES:-}" ] && [ "$history_bytes" -lt "$MIN_BYTES" ]; then
  echo "history is smaller than MIN_BYTES=${MIN_BYTES}" >&2; exit 1
fi
if [ -n "${MAX_BYTES:-}" ] && [ "$history_bytes" -gt "$MAX_BYTES" ]; then
  echo "history is larger than MAX_BYTES=${MAX_BYTES}" >&2; exit 1
fi
