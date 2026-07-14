#!/bin/bash
# Add tigera-* / calico-* namespaces to the exemption list on Rancher's
# rancher.cattle.io.namespaces{,.create-non-kubesystem} webhook rules so the
# Calico Cloud in-cluster installer can server-side-apply namespace manifests
# containing pod-security.kubernetes.io/enforce=privileged.
#
# Without this, the installer's SA gets denied by Rancher's webhook with
# "Unauthorized" — Rancher blocks non-admin SAs from touching PSA labels,
# and the calico-cloud SA is treated as non-admin in Rancher's model.
#
# Usage: ./patch-rancher-webhook.sh <kubeconfig-path> <cluster-name>
set -euo pipefail

KUBECONFIG_PATH="${1:?kubeconfig path required}"
CLUSTER_NAME="${2:?cluster name required}"

export KUBECONFIG="$KUBECONFIG_PATH"

# NOTE: must include EVERY namespace the Calico Cloud install can create,
# not just the ones present when core comes up. Feature components deploy
# their own namespaces later (log-collector -> tigera-fluentd, intrusion-
# detection -> tigera-intrusion-detection, etc.); if those aren't exempt, the
# operator's namespace CREATE is denied by rancher.cattle.io.namespaces.
# create-non-kubesystem ("Unauthorized") and the component sits Degraded, so
# Calico Cloud silently receives no flow/L7/audit logs. Adding extra names is
# harmless (NotIn just never matches a namespace that's never created), so keep
# this list generous.
EXEMPT='["tigera-operator","calico-system","calico-cloud","tigera-access","tigera-license","tigera-operator-cloud","tigera-prometheus","tigera-fluentd","tigera-intrusion-detection","tigera-compliance","tigera-dpi","tigera-packetcapture","tigera-manager","tigera-guardian","tigera-image-assurance","tigera-runtime-security","calico-monitoring","calico-apiserver"]'

echo "==> patching rancher.cattle.io webhook on ${CLUSTER_NAME}"

kubectl get validatingwebhookconfiguration rancher.cattle.io -o json \
  | jq --argjson exempt "$EXEMPT" \
       '(.webhooks[] | select(.name=="rancher.cattle.io.namespaces") | .namespaceSelector) =
          {"matchExpressions":[{"key":"kubernetes.io/metadata.name","operator":"NotIn","values":$exempt}]}' \
  | jq --argjson exempt "$EXEMPT" \
       '(.webhooks[] | select(.name=="rancher.cattle.io.namespaces.create-non-kubesystem") |
          .namespaceSelector.matchExpressions[0].values) |=
          (. + $exempt | unique)' \
  | kubectl apply -f - >/dev/null

echo "Rancher webhook exemption applied on ${CLUSTER_NAME}."
