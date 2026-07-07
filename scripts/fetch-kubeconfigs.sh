#!/bin/bash
# Extract per-cluster kubeconfigs from Rancher after the imported clusters
# report as connected. Writes:
#   kubeconfigs/gateway-cluster.yaml
#   kubeconfigs/inference-cluster.yaml
#   kubeconfigs/embedding-cluster.yaml
#
# Requires RANCHER_URL + RANCHER_TOKEN in the environment (Makefile handles).
set -euo pipefail

: "${RANCHER_URL:?RANCHER_URL must be set (source .env after 'make rancher-ready')}"
: "${RANCHER_TOKEN:?RANCHER_TOKEN must be set (source .env after 'make rancher-ready')}"

OUT_DIR="${OUT_DIR:-kubeconfigs}"
mkdir -p "$OUT_DIR"

wait_for_cluster_active() {
  local name="$1"
  local attempts=0
  local max=90   # ~15 min
  echo -n "  ${name}: "
  while [ $attempts -lt $max ]; do
    state=$(curl -sS -H "Authorization: Bearer $RANCHER_TOKEN" \
      "$RANCHER_URL/v3/cluster?name=${name}" | jq -r '.data[0].state // "missing"')
    if [ "$state" = "active" ]; then
      echo "active"
      return 0
    fi
    printf "."
    attempts=$((attempts + 1))
    sleep 10
  done
  echo " gave up (last state: $state)"
  return 1
}

echo "==> waiting for imported clusters to reach 'active' state (agent connected)"
for c in gateway-cluster inference-cluster embedding-cluster; do
  wait_for_cluster_active "$c" || { echo "cluster $c never became active"; exit 1; }
done

echo "==> fetching kubeconfigs"
for c in gateway-cluster inference-cluster embedding-cluster; do
  cid=$(curl -sS -H "Authorization: Bearer $RANCHER_TOKEN" \
    "$RANCHER_URL/v3/cluster?name=${c}" | jq -r '.data[0].id')

  kubeconfig=$(curl -sS -X POST \
    -H "Authorization: Bearer $RANCHER_TOKEN" \
    -H 'Content-Type: application/json' \
    "$RANCHER_URL/v3/clusters/${cid}?action=generateKubeconfig" \
    | jq -r '.config')

  out="${OUT_DIR}/${c}.yaml"
  echo "$kubeconfig" > "$out"
  chmod 600 "$out"
  echo "wrote ${out}"
done

echo "==> verifying API reachability via Rancher proxy"
for c in gateway-cluster inference-cluster embedding-cluster; do
  cfg="${OUT_DIR}/${c}.yaml"
  attempts=0
  echo -n "  ${c}: "
  until KUBECONFIG="$cfg" kubectl get --request-timeout=5s ns >/dev/null 2>&1; do
    attempts=$((attempts + 1))
    if [ $attempts -ge 30 ]; then
      echo "timed out"
      exit 1
    fi
    printf "."
    sleep 10
  done
  echo "ok"
done

echo "All kubeconfigs saved and reachable."
