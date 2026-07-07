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

# Make managed-csi the cluster's default StorageClass. The driver already
# creates a `managed-csi` StorageClass; we only need to add the default-class
# annotation and remove it from any other class.
kubectl get sc -o name | while read -r sc; do
  kubectl annotate "$sc" \
    storageclass.kubernetes.io/is-default-class- --overwrite >/dev/null
done
kubectl annotate storageclass managed-csi \
  storageclass.kubernetes.io/is-default-class=true --overwrite

echo "Azure Disk CSI installed on ${CLUSTER_NAME}, managed-csi set as default."
