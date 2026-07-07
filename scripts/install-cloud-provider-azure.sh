#!/bin/bash
# Install cloud-provider-azure (out-of-tree Azure cloud controller manager +
# cloud-node-manager) on a downstream RKE2 cluster so LoadBalancer services
# and Azure Disk PVCs resolve to real Azure resources.
#
# Usage: ./install-cloud-provider-azure.sh <kubeconfig-path> <cluster-name>
#
# Requires the following env vars (Makefile sets them from `az` + terraform):
#   AZURE_SUBSCRIPTION_ID  AZURE_TENANT_ID  AZURE_RESOURCE_GROUP  AZURE_LOCATION
set -euo pipefail

KUBECONFIG_PATH="${1:-}"
CLUSTER_NAME="${2:-}"

if [[ -z "$KUBECONFIG_PATH" || -z "$CLUSTER_NAME" ]]; then
  echo "Usage: $0 <kubeconfig-path> <cluster-name>" >&2
  exit 1
fi

: "${AZURE_SUBSCRIPTION_ID:?AZURE_SUBSCRIPTION_ID must be set}"
: "${AZURE_TENANT_ID:?AZURE_TENANT_ID must be set}"
: "${AZURE_RESOURCE_GROUP:?AZURE_RESOURCE_GROUP must be set}"
: "${AZURE_LOCATION:?AZURE_LOCATION must be set}"

export KUBECONFIG="$KUBECONFIG_PATH"

echo "==> installing cloud-provider-azure on ${CLUSTER_NAME}"

# Cloud config consumed by the CCM. Managed-identity auth means we don't ship
# secrets; each downstream VM has a system-assigned identity + Contributor on
# the RG (see 10-clusters/nodes.tf).
CLOUD_CONFIG=$(cat <<EOF
{
  "cloud": "AzurePublicCloud",
  "tenantId": "${AZURE_TENANT_ID}",
  "subscriptionId": "${AZURE_SUBSCRIPTION_ID}",
  "resourceGroup": "${AZURE_RESOURCE_GROUP}",
  "location": "${AZURE_LOCATION}",
  "useManagedIdentityExtension": true,
  "useInstanceMetadata": true,
  "vmType": "standard",
  "loadBalancerSku": "standard",
  "excludeMasterFromStandardLB": false,
  "securityGroupName": "nsg-${CLUSTER_NAME}",
  "cloudProviderBackoff": true,
  "cloudProviderBackoffMode": "v2",
  "cloudProviderBackoffRetries": 6,
  "cloudProviderRateLimit": true
}
EOF
)

kubectl create ns kube-system --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system create secret generic azure-cloud-provider \
  --from-literal=cloud-config="$CLOUD_CONFIG" \
  --dry-run=client -o yaml | kubectl apply -f -

helm repo add cloud-provider-azure \
  https://raw.githubusercontent.com/kubernetes-sigs/cloud-provider-azure/master/helm/repo >/dev/null
helm repo update cloud-provider-azure >/dev/null

helm upgrade --install cloud-provider-azure cloud-provider-azure/cloud-provider-azure \
  --namespace kube-system \
  --set infra.clusterName="${CLUSTER_NAME}" \
  --set cloudControllerManager.cloudConfigSecretName=azure-cloud-provider \
  --set cloudControllerManager.cloudConfigKey=cloud-config \
  --set cloudControllerManager.enableDynamicReloading=true \
  --set cloudNodeManager.enabled=true \
  --wait --timeout 5m || true

# RKE2 labels its control-plane node with node-role.kubernetes.io/control-plane
# = "true" (not the standard empty string). The chart's default nodeSelector
# is `{node-role.kubernetes.io/control-plane: ""}` which does NOT match, so
# the CCM Deployment stays Pending forever. Patch it after install.
echo "==> patching CCM nodeSelector for RKE2 label value"
kubectl -n kube-system patch deploy cloud-controller-manager \
  --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/nodeSelector","value":{"node-role.kubernetes.io/control-plane":"true"}}]'
kubectl -n kube-system rollout status deploy/cloud-controller-manager --timeout=3m

echo "cloud-provider-azure installed on ${CLUSTER_NAME}."
