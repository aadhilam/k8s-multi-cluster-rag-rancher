#!/bin/bash
# Install the Azure Disk CSI driver on a downstream RKE2 cluster and mark
# `managed-csi` as the default StorageClass so the RAG PVCs (which don't
# specify storageClassName) work unchanged.
#
# Usage: ./install-azure-disk-csi.sh <kubeconfig-path> <cluster-name>
set -euo pipefail

KUBECONFIG_PATH="${1:-}"
CLUSTER_NAME="${2:-}"

if [[ -z "$KUBECONFIG_PATH" || -z "$CLUSTER_NAME" ]]; then
  echo "Usage: $0 <kubeconfig-path> <cluster-name>" >&2
  exit 1
fi

export KUBECONFIG="$KUBECONFIG_PATH"

echo "==> installing azuredisk-csi-driver on ${CLUSTER_NAME}"

helm repo add azuredisk-csi-driver \
  https://raw.githubusercontent.com/kubernetes-sigs/azuredisk-csi-driver/master/charts >/dev/null
helm repo update azuredisk-csi-driver >/dev/null

helm upgrade --install azuredisk-csi-driver azuredisk-csi-driver/azuredisk-csi-driver \
  --namespace kube-system \
  --set controller.cloudConfigSecretName=azure-cloud-provider \
  --set node.cloudConfigSecretName=azure-cloud-provider \
  --wait --timeout 5m

# The azuredisk-csi-driver chart doesn't ship a StorageClass, so we create
# our own `managed-csi` (StandardSSD_LRS) — matches the AKS default so the
# RAG PVCs (which reference `managed-csi` by name) work unchanged.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
kubectl apply -f "${SCRIPT_DIR}/manifests/managed-csi.yaml"

# Mark managed-csi as the default StorageClass. Clear the flag from anything
# else that might have inherited it.
kubectl get sc -o name | while read -r sc; do
  kubectl annotate "$sc" \
    storageclass.kubernetes.io/is-default-class- --overwrite >/dev/null
done
kubectl annotate storageclass managed-csi \
  storageclass.kubernetes.io/is-default-class=true --overwrite

echo "Azure Disk CSI installed on ${CLUSTER_NAME}, managed-csi set as default."
