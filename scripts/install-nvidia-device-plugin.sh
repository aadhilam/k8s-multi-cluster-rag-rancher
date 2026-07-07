#!/bin/bash
# Install the NVIDIA GPU Operator on the inference cluster. The operator
# installs the driver (via a DKMS DaemonSet), nvidia-container-toolkit, the
# device plugin, and DCGM exporter. This lets the GPU VM added by
# 10-clusters/nodes.tf schedule GPU workloads.
#
# Usage: ./install-nvidia-device-plugin.sh <kubeconfig-path>
#
# RKE2-specific: the default chart values assume upstream containerd at
# /etc/containerd + /var/run/containerd/containerd.sock. RKE2 puts its config
# template at /var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl and
# its socket at /run/k3s/containerd/containerd.sock. Without these overrides
# the toolkit DaemonSet crashloops with "no such file or directory".
set -euo pipefail

KUBECONFIG_PATH="${1:-}"

if [[ -z "$KUBECONFIG_PATH" ]]; then
  echo "Usage: $0 <kubeconfig-path>" >&2
  exit 1
fi

export KUBECONFIG="$KUBECONFIG_PATH"

echo "==> installing NVIDIA GPU Operator (RKE2 paths)"

helm repo add nvidia https://helm.ngc.nvidia.com/nvidia >/dev/null
helm repo update nvidia >/dev/null

kubectl create namespace gpu-operator --dry-run=client -o yaml | kubectl apply -f -

helm upgrade --install gpu-operator nvidia/gpu-operator \
  --namespace gpu-operator \
  --set driver.enabled=true \
  --set toolkit.enabled=true \
  --set devicePlugin.enabled=true \
  --set "toolkit.env[0].name=CONTAINERD_CONFIG" \
  --set "toolkit.env[0].value=/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl" \
  --set "toolkit.env[1].name=CONTAINERD_SOCKET" \
  --set "toolkit.env[1].value=/run/k3s/containerd/containerd.sock" \
  --set "toolkit.env[2].name=CONTAINERD_RUNTIME_CLASS" \
  --set "toolkit.env[2].value=nvidia" \
  --set-string "toolkit.env[3].name=CONTAINERD_SET_AS_DEFAULT" \
  --set-string "toolkit.env[3].value=false" \
  --wait --timeout 15m

echo "NVIDIA GPU Operator installed."
