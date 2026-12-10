#!/bin/bash
# Issue a client certificate for user "oncall" through the CSR API and print a
# kubeconfig that uses it. Runs on cplane-01 as root with the admin kubeconfig.
#
#   issue-oncall-kubeconfig.sh <output-file>
set -euo pipefail

out="$1"
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

openssl ecparam -name prime256v1 -genkey -noout -out "$work/oncall.key" 2>/dev/null
openssl req -new -key "$work/oncall.key" -subj "/CN=oncall" -out "$work/oncall.csr"

kubectl delete csr oncall --ignore-not-found >/dev/null
kubectl apply -f - >/dev/null <<EOF
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: oncall
spec:
  request: $(base64 -w0 < "$work/oncall.csr")
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 604800
  usages: [client auth]
EOF
kubectl certificate approve oncall >/dev/null

cert=""
for _ in $(seq 1 150); do
  cert="$(kubectl get csr oncall -o jsonpath='{.status.certificate}')"
  [ -n "$cert" ] && break
  sleep 0.2
done
[ -n "$cert" ] || { echo "the oncall certificate was not issued" >&2; exit 1; }
kubectl delete csr oncall >/dev/null

ca="$(kubectl config view --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
umask 077
cat > "$out" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: loki-lab
    cluster:
      server: https://172.16.0.2:6443
      certificate-authority-data: ${ca}
users:
  - name: oncall
    user:
      client-certificate-data: ${cert}
      client-key-data: $(base64 -w0 < "$work/oncall.key")
contexts:
  - name: oncall@loki-lab
    context:
      cluster: loki-lab
      user: oncall
current-context: oncall@loki-lab
EOF
