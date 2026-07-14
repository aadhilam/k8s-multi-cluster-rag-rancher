#!/bin/bash
# Install Calico OSS + cloud-provider-azure on each downstream cluster's
# server node via `az vm run-command invoke`. Runs BEFORE `make kubeconfigs`.
#
# Why this exists: downstream RKE2 clusters are configured with `cni: none`
# and `cloud-provider-name: external`. That leaves every node NotReady (no
# CNI) and tainted with node.cloudprovider.kubernetes.io/uninitialized. Both
# conditions block cattle-cluster-agent from scheduling, so the imported
# cluster never reaches state=active in Rancher, and fetch-kubeconfigs.sh
# (which polls for state=active) hangs forever.
#
# We can't use `make install-calico` / `make install-cloud-provider-azure`
# to fix this because those scripts consume the Rancher-proxied kubeconfigs
# from `make kubeconfigs` — which fails for the same reason. So we bootstrap
# both from the server VM itself, using /etc/rancher/rke2/rke2.yaml locally.
#
# After this runs, later re-invocations of install-calico-oss.sh and
# install-cloud-provider-azure.sh through Rancher-proxied kubeconfigs are
# no-ops (both check for existing releases).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFESTS_DIR="${SCRIPT_DIR}/manifests"
INFRA_DIR="${SCRIPT_DIR}/../environments/00-infra"

: "${AZURE_RESOURCE_GROUP:=calico-clusters}"

SUB_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"

# Cluster locations come from the 00-infra output (populated by main.tf).
LOCS_JSON="$(cd "$INFRA_DIR" && terraform output -json cluster_locations)"

bootstrap_one() {
  local cluster="$1"     # e.g. gateway-cluster
  local vm="$2"          # e.g. gateway-01
  local values_file="${MANIFESTS_DIR}/${cluster}-values.yaml"
  local loc
  loc="$(echo "$LOCS_JSON" | jq -r ".\"$(echo "$cluster" | sed 's/-cluster//')\"")"

  if [[ ! -f "$values_file" ]]; then
    echo "missing values file: $values_file" >&2
    return 1
  fi

  local values_b64
  values_b64="$(base64 < "$values_file" | tr -d '\n')"

  local remote_script
  remote_script=$(cat <<REMOTE
# az vm run-command --command-id RunShellScript runs under dash on Ubuntu,
# which doesn't support 'set -o pipefail'. Wrap the actual work in a bash
# heredoc so we get pipefail + [[ ]] + \${var:-} etc. The 'BASH_EOF' delimiter
# is quoted so dash preserves the body verbatim before piping to bash.
bash <<'BASH_EOF'
set -euo pipefail

export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH=/var/lib/rancher/rke2/bin:\$PATH

# Wait for the RKE2 API to answer — cloud-init should have finished before
# we get here, but be defensive.
for i in \$(seq 1 30); do
  if kubectl get --request-timeout=5s ns >/dev/null 2>&1; then break; fi
  sleep 5
done

# Install helm if missing.
if ! command -v helm >/dev/null 2>&1; then
  echo "installing helm"
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi

################################################################################
# 1) Calico OSS — brings the CNI up so nodes go Ready.
################################################################################
if helm status calico -n tigera-operator >/dev/null 2>&1; then
  echo "calico already installed"
else
  echo "installing calico"
  echo '$values_b64' | base64 -d > /tmp/calico-values.yaml
  helm repo add projectcalico https://docs.tigera.io/calico/charts >/dev/null 2>&1 || true
  helm repo update projectcalico >/dev/null
  helm install calico projectcalico/tigera-operator --version v3.29.1 \\
    -f /tmp/calico-values.yaml --namespace tigera-operator --create-namespace
fi

# Wait for at least one node to report Ready before installing CCM — CCM must
# schedule its deployment on the control-plane node.
echo "waiting for nodes Ready"
for i in \$(seq 1 60); do
  ready=\$(kubectl get nodes -o json | jq -r '[.items[] | select(.status.conditions[]? | select(.type=="Ready" and .status=="True"))] | length')
  if [ "\$ready" != "0" ]; then
    echo "at least one node Ready"
    break
  fi
  sleep 10
done

################################################################################
# 2) cloud-provider-azure — clears node.cloudprovider.kubernetes.io/uninitialized
#    so cattle-cluster-agent can finally schedule.
################################################################################
if helm status cloud-provider-azure -n kube-system >/dev/null 2>&1; then
  echo "cloud-provider-azure already installed"
else
  echo "installing cloud-provider-azure"
  cat > /tmp/cloud-config.json <<CFG
{
  "cloud": "AzurePublicCloud",
  "tenantId": "${TENANT_ID}",
  "subscriptionId": "${SUB_ID}",
  "resourceGroup": "${AZURE_RESOURCE_GROUP}",
  "location": "${loc}",
  "useManagedIdentityExtension": true,
  "useInstanceMetadata": true,
  "vmType": "standard",
  "loadBalancerSku": "standard",
  "excludeMasterFromStandardLB": false,
  "securityGroupName": "nsg-${cluster}",
  "cloudProviderBackoff": true,
  "cloudProviderBackoffMode": "v2",
  "cloudProviderBackoffRetries": 6,
  "cloudProviderRateLimit": true
}
CFG

  kubectl -n kube-system create secret generic azure-cloud-provider \\
    --from-file=cloud-config=/tmp/cloud-config.json \\
    --dry-run=client -o yaml | kubectl apply -f -

  helm repo add cloud-provider-azure \\
    https://raw.githubusercontent.com/kubernetes-sigs/cloud-provider-azure/master/helm/repo >/dev/null 2>&1 || true
  helm repo update cloud-provider-azure >/dev/null

  helm upgrade --install cloud-provider-azure cloud-provider-azure/cloud-provider-azure \\
    --namespace kube-system \\
    --set infra.clusterName="${cluster}" \\
    --set cloudControllerManager.cloudConfigSecretName=azure-cloud-provider \\
    --set cloudControllerManager.cloudConfigKey=cloud-config \\
    --set cloudControllerManager.enableDynamicReloading=true \\
    --set cloudNodeManager.enabled=true \\
    --timeout 5m || true

  # Gotcha #7: chart's default nodeSelector uses empty-string value; RKE2 sets
  # node-role.kubernetes.io/control-plane=true. Repatch here.
  kubectl -n kube-system patch deploy cloud-controller-manager \\
    --type=json \\
    -p='[{"op":"replace","path":"/spec/template/spec/nodeSelector","value":{"node-role.kubernetes.io/control-plane":"true"}}]'
  kubectl -n kube-system rollout status deploy/cloud-controller-manager --timeout=3m
fi

################################################################################
# 3) Wait for uninitialized taint to clear on all nodes.
################################################################################
echo "waiting for uninitialized taint to clear"
for i in \$(seq 1 60); do
  tainted=\$(kubectl get nodes -o json | jq '[.items[] | select(.spec.taints[]? | select(.key=="node.cloudprovider.kubernetes.io/uninitialized"))] | length')
  if [ "\$tainted" = "0" ]; then
    echo "all nodes untainted"
    echo "BOOTSTRAP_OK"
    exit 0
  fi
  sleep 10
done
echo "timed out waiting for uninitialized taint to clear" >&2
kubectl get nodes -o wide >&2 || true
exit 1
BASH_EOF
REMOTE
)

  echo "==> bootstrapping ${cluster} on ${vm} (region=${loc})"
  local out
  out="$(az vm run-command invoke \
    --resource-group "$AZURE_RESOURCE_GROUP" \
    --name "$vm" \
    --command-id RunShellScript \
    --scripts "$remote_script" \
    --query "value[0].message" \
    -o tsv)"
  echo "$out"
  # az run-command returns 0 regardless of inner-script exit. Confirm the
  # remote bash block printed its explicit success marker.
  if ! echo "$out" | grep -q "BOOTSTRAP_OK"; then
    echo "BOOTSTRAP_FAILED_ON_VM: ${vm}" >&2
    return 1
  fi
}

# Run all 3 clusters in parallel — they're independent.
pids=()
for c in gateway-cluster:gateway-01 inference-cluster:inference-01 embedding-cluster:embedding-01; do
  cluster="${c%:*}"
  vm="${c#*:}"
  (bootstrap_one "$cluster" "$vm" > "/tmp/bootstrap-${cluster}.log" 2>&1 || echo "BOOTSTRAP_FAILED: $cluster" >> "/tmp/bootstrap-${cluster}.log") &
  pids+=($!)
done

# Wait for all, collect status.
fail=0
for pid in "${pids[@]}"; do
  wait "$pid" || true
done

for c in gateway-cluster inference-cluster embedding-cluster; do
  echo
  echo "---- /tmp/bootstrap-${c}.log ----"
  cat "/tmp/bootstrap-${c}.log"
  if grep -q "BOOTSTRAP_FAILED" "/tmp/bootstrap-${c}.log"; then
    fail=1
  fi
done

if [ "$fail" != "0" ]; then
  echo "one or more bootstrap runs failed" >&2
  exit 1
fi

echo
echo "All 3 clusters bootstrapped (Calico + cloud-provider-azure installed, taints cleared)."
