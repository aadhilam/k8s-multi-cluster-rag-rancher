# K8s Multi-Cluster RAG on Rancher + RKE2

A demo environment that provisions a multi-cluster RAG mesh on Azure using
**Rancher-managed RKE2 clusters**, with network policy and observability via
**Calico Cloud** or **Calico Enterprise**.

This is the RKE2 companion to the AKS version of the demo — the VNet layout,
subnet CIDRs, VNet peering, Calico installation, and cluster-mesh peering are
identical; only the Kubernetes distribution and provisioning path differ.

**What it does:**
1. Terraform creates 3 workload VNets across 3 Azure regions (East US, West
   US, Central US) with full-mesh peering, plus a small management VNet for
   Rancher.
2. A single-node RKE2 VM in the management VNet is bootstrapped with Helm,
   cert-manager, and Rancher. Rancher gets a public IP and a Let's Encrypt
   cert on an `sslip.io` hostname.
3. Rancher provisions 3 downstream RKE2 clusters — `gateway-cluster`,
   `inference-cluster`, `embedding-cluster` — as custom clusters. Terraform
   creates Azure VMs in each workload VNet and cloud-init runs the Rancher
   registration command.
4. Calico OSS is installed on each downstream cluster, then upgraded to
   Calico Cloud (`make all`) or Calico Enterprise (`make all-ce`), and
   cluster-mesh peering is configured.
5. Azure add-ons install cloud-provider-azure (for real Azure LoadBalancer
   services), Azure Disk CSI (default StorageClass = `managed-csi`), and the
   NVIDIA GPU Operator on the inference cluster.
6. The RAG application manifests are applied to each cluster.

Kubeconfigs are written to `kubeconfigs/gateway-cluster.yaml`,
`kubeconfigs/inference-cluster.yaml`, and
`kubeconfigs/embedding-cluster.yaml`.

## Prerequisites

- [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli) (`az`) 2.54+
- [Terraform](https://developer.hashicorp.com/terraform/downloads) 1.6+
- [kubectl](https://kubernetes.io/docs/tasks/tools/)
- [helm](https://helm.sh/docs/intro/install/) 3.x
- [jq](https://stedolan.github.io/jq/)
- [make](https://www.gnu.org/software/make/)

Log in to Azure before starting:

```bash
az login
az account set --subscription <your-subscription-id>
```

## Configuration

1. Copy the environment template:
   ```bash
   cp .env.example .env
   ```

2. Fill in the required values in `.env`:
   ```bash
   CALICO_CLOUD_KEY="<your-cloud-key>"           # required for `make all`
   RANCHER_BOOTSTRAP_PASSWORD="<something-long>" # min 12 chars
   LETSENCRYPT_EMAIL="you@example.com"           # real address (LE emails to it)
   ```
   `RANCHER_URL` and `RANCHER_TOKEN` are written back to `.env` automatically
   by `make rancher-ready` — don't set them by hand.

## Quick start

Run the whole pipeline end-to-end:

- **Calico Cloud**:
  ```bash
  make all
  ```
  Runs: `setup-backend` → `infra` → `rancher-ready` → `clusters` →
  `kubeconfigs` → `install-azure-addons` → `install-calico` → `install-cc` →
  `mesh`.

- **Calico Enterprise**:
  ```bash
  make all-ce
  ```

Then apply the RAG manifests:

```bash
make rag-apply           # or: make rag-apply-vllm
```

## Step-by-step

Every stage is a separate target so you can inspect state or resume after a
failure:

1. `make setup-backend` — Azure Storage account for Terraform state.
2. `make infra` — apply `environments/00-infra`: VNets, peering, Rancher VM.
   Takes ~10 minutes; the VM's cloud-init installs RKE2 + Rancher + LE.
3. `make rancher-ready` — polls `https://rancher.<ip>.sslip.io/ping`, then
   exchanges `RANCHER_BOOTSTRAP_PASSWORD` for a long-lived API token and
   writes it to `.env`.
4. `make clusters` — apply `environments/10-clusters`: creates 10 Azure VMs
   (3 servers + 6 agents + 1 GPU worker) and their NSGs/NICs. Cloud-init on
   the first node of each cluster installs RKE2 in server mode with
   `cni: none`, writes `/etc/kubernetes/azure.json` for the CCM, then hits
   the Rancher API to create an imported-cluster stub and applies the
   returned manifest. Cloud-init on the other nodes joins as RKE2 agents.
   The GPU node additionally rewrites RKE2's containerd config template to
   register the "nvidia" OCI runtime handler.
5. `make kubeconfigs` — pulls per-cluster kubeconfigs from Rancher's proxy
   endpoint (imported clusters get a `/k8s/clusters/<id>/` proxied endpoint).
6. `make install-azure-addons` — installs cloud-provider-azure (CCM +
   node-manager), the Azure Disk CSI driver, and the NVIDIA GPU Operator on
   the inference cluster. Runs *before* Calico so that the CCM removes the
   `node.cloudprovider.kubernetes.io/uninitialized:NoSchedule` taint from
   every node.
7. `make install-calico` — installs Calico OSS on each cluster using the
   values files in `scripts/manifests/`.
8. `make install-cc` or `make install-ce` — upgrades to Calico Cloud or
   installs Calico Enterprise.
9. `make mesh` — configures cluster-mesh federation between the 3 clusters
   (uses `scripts/cluster-mesh.sh` with `FEDERATION_SERVER_*` and
   `FEDERATION_INSECURE_SKIP_TLS=true` overrides — see the script for
   details).
10. `make rag-apply` — deploys the RAG application manifests.

## Repository layout

```
environments/
  00-infra/         Terraform: RG, workload VNets, peering, Rancher mgmt VM
  10-clusters/      Terraform: 10 downstream VMs (RKE2 server + agents + GPU)
                    Cloud-init installs RKE2 directly and imports each
                    cluster into Rancher via API (no rancher2 provider).
scripts/
  install-calico-oss.sh          Base Calico OSS (Helm) – unchanged from AKS
  install-calico-cloud.sh        Upgrade to Calico Cloud – unchanged
  install-calico-enterprise.sh   Calico Enterprise – unchanged
  install-cloud-provider-azure.sh   Azure CCM Helm install (new)
  install-azure-disk-csi.sh      Azure Disk CSI + default class (new)
  install-nvidia-device-plugin.sh   NVIDIA GPU Operator (new)
  wait-for-rancher.sh            Poll Rancher + bootstrap API token (new)
  fetch-kubeconfigs.sh           Extract kubeconfigs from terraform output (new)
  check-apiserver.sh             API-server reachability probe – unchanged
  check-cc-license.sh            Calico Cloud/CE license check – unchanged
  cluster-mesh.sh                Calico federation setup – unchanged
  manifests/                     Calico Helm values + tigera-elasticsearch SC
rag-setup/                       RAG manifests (Ollama-based) – unchanged
rag-setup-vllm/                  RAG manifests (vLLM/llm-d) – unchanged
```

## Key design choices

- **Rancher lives in its own VNet** (10.0.0.0/16) with a public IP, so
  downstream nodes reach it over the internet on the `sslip.io` FQDN. The
  Rancher VNet is peered with each workload VNet so `kubectl` from your
  local machine can reach downstream cluster APIs via SSH tunnel through
  the Rancher VM.
- **RKE2 direct install + Rancher import**, not `rancher2_cluster_v2`
  provisioning. Cloud-init installs RKE2 directly on each VM and applies
  the Rancher import manifest to register the cluster. The
  `rancher2_cluster_v2` provisioning path in Rancher 2.14 gets stuck at
  `state=waiting` in imported-cluster mode; direct RKE2 + import is the
  battle-tested path.
- **Azure VM name = K8s node name.** `cloud-provider-azure` and the
  Azure Disk CSI driver both look up VMs by the K8s node name (`gateway-01`),
  so the Azure resource name must match — no `vm-` prefix. This is enforced
  in `environments/10-clusters/nodes.tf`.
- **RKE2 with `cni: none`** in per-node config.yaml so the existing Calico
  OSS install script from the AKS repo runs unchanged.
- **RKE2 with `cloud-provider-name: external`** so the out-of-tree Azure
  CCM handles LoadBalancer services and node metadata. Each downstream VM
  has a system-assigned managed identity with `Contributor` on the RG so
  the CCM has permission to create LBs, public IPs, and disks. `azure.json`
  (consumed by the CCM as a hostPath) is written by cloud-init on each CP
  server node.
- **GPU worker**: one `Standard_NC4as_T4_v3` VM joins the inference cluster
  as an agent with `workload=llm` label. Cloud-init appends the "nvidia"
  runtime handler to RKE2's containerd `config.toml.tmpl` and restarts
  rke2-agent before the GPU Operator lands. The Operator (installed via
  `make install-nvidia-gpu`) then installs the driver, toolkit, and device
  plugin — with RKE2-specific socket + config-template paths.
- **Two-stack Terraform** (`00-infra` + `10-clusters`). The stacks share
  state through the Azure Storage backend and `10-clusters` reads
  `00-infra` outputs via `data "terraform_remote_state"`.

## Rancher + RKE2 + Azure integration gotchas (all handled in this repo)

These are all landmines we stepped on while porting the AKS demo. They're
codified in the Terraform / scripts, but worth knowing when reading the code
or debugging a variation:

1. **Azure VM name must equal K8s node name.** cloud-provider-azure and the
   Azure Disk CSI driver look up VMs by `Node.metadata.name` (not
   `Node.spec.providerID`). If they differ, LB backend pools fail with
   `instance not found` and PVC attach fails the same way. See the naming
   note in `environments/10-clusters/nodes.tf`.
2. **RKE2 `-rke2r2` (and later) releases are Prime-only.** The public
   channel only ships `-rke2r1` releases; pinning an `-r2` breaks the RKE2
   install with a 404 on the release checksum. Default is
   `v1.32.13+rke2r1`.
3. **Rancher `server-url` setting is empty when bootstrapped via API.**
   Without it, imported clusters hang at `state=provisioning` with
   `AgentDeployed=False: waiting for server-url setting to be set`.
   `wait-for-rancher.sh` sets it explicitly after issuing the token.
4. **Rancher `agent-tls-mode=strict` is incompatible with LE server certs.**
   The `cattle-cluster-agent` manifest generated by Rancher sets
   `STRICT_VERIFY=true`, and Rancher's `/cacerts` endpoint is empty when a
   public cert is used — so the agent bails. Fix: set
   `agent-tls-mode=system-store` (done by `wait-for-rancher.sh`).
5. **Rancher 2.14 empty `manifestUrl` / `nodeCommand`.** The v3 API's
   `clusterregistrationtoken` returns empty strings for
   `manifestUrl`/`nodeCommand`. The server cloud-init constructs the URL
   manually: `<rancher-url>/v3/import/<token>_<cluster-id>.yaml`.
6. **`rancher2_cluster_v2` provider hangs on Rancher 2.14.** The rancher2
   provider (both v5 and v14) fails at read-back with
   `Unknown schema type [rkeK8sSystemImage]` when talking to Rancher 2.14.
   We install RKE2 directly and register via the Rancher API instead —
   `providers.tf` in 10-clusters no longer depends on rancher2.
7. **Azure only supports RSA SSH keys** — not ED25519. The shared SSH key
   in `environments/00-infra/main.tf` is RSA-4096.
8. **cloud-provider-azure Helm chart's `nodeSelector` value doesn't match
   RKE2 labels.** The chart selects nodes with
   `node-role.kubernetes.io/control-plane: ""`, but RKE2 sets the value to
   `"true"`. `scripts/install-cloud-provider-azure.sh` post-install-patches
   the Deployment to use `"true"`.
9. **NVIDIA GPU Operator needs RKE2-specific paths.** The toolkit
   DaemonSet defaults to `/etc/containerd` + `/var/run/containerd`, but
   RKE2 uses `/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl`
   and `/run/k3s/containerd/containerd.sock`. Also RKE2's containerd
   template needs the `nvidia` runtime handler added — done by cloud-init
   on the GPU node (`is_gpu` branch of `rke2-agent.sh.tftpl`) and via
   `toolkit.env[]` overrides in `install-nvidia-device-plugin.sh`.
10. **Kubernetes NodePort range (30000-32767) must be opened in the NSG.**
    The workload NSG in `nodes.tf` includes an `allow-nodeport-range` rule.
    Without it, `type: LoadBalancer` services that fall back to NodePort
    (or a direct-attached PIP-on-node setup) can't be reached externally.

## Utilities

- **Clean local artifacts**:
  ```bash
  make clean
  ```
- **Destroy Azure resources** (both stacks + local artifacts):
  ```bash
  make destroy
  ```
- **Nuclear option** (when `terraform destroy` is stuck or state has drifted):
  ```bash
  make nuke-rg
  ```
  Runs `az group delete calico-clusters --yes --no-wait`. Terraform state
  (in `tfstate-rg`) is preserved so the next `make infra` picks up cleanly
  — it refreshes, sees everything gone, and re-creates from scratch.

## Troubleshooting

### Rancher never becomes ready
`make rancher-ready` polls for up to 20 minutes. Common causes:
- **Let's Encrypt issuance failed** — check
  `/var/log/rancher-init.log` on the Rancher VM. Rate-limit errors (5
  duplicate certs / week) usually mean you're re-running `make destroy;
  make infra` a lot; pin `letsEncrypt.environment=staging` in
  `environments/00-infra/cloud-init/rancher-server.sh.tftpl` while iterating,
  then flip back to production.
- **NSG blocking port 80** — LE HTTP-01 challenge needs inbound 80. The
  default NSG opens it, but a customer policy may override.
- **DNS not resolving** — sslip.io is public; verify with
  `dig rancher.<ip>.sslip.io`.

To watch cloud-init:
```bash
ssh -i environments/00-infra/ssh_keys/id_rsa azureuser@$(cd environments/00-infra && terraform output -raw rancher_public_ip)
sudo tail -f /var/log/rancher-init.log
```

### Downstream nodes / imported clusters stuck in `waiting` or `provisioning`
The cluster-agent has connected but Rancher won't mark the cluster `active`.
Two Rancher-wide settings, both auto-populated only by the UI first-login
flow (not the API bootstrap we use), block progress. `wait-for-rancher.sh`
sets both after issuing the API token:
- `server-url` — if empty, Rancher shows `AgentDeployed=False: waiting for
  server-url setting to be set`. Fix: `PUT /v3/settings/server-url` =
  `https://rancher.<ip>.sslip.io`.
- `agent-tls-mode` — defaults to `strict`, which makes the generated
  cattle-cluster-agent manifest use `STRICT_VERIFY=true`. With an LE-issued
  server cert Rancher exposes an empty `/cacerts`, so the agent aborts with
  `Strict CA verification is enabled but encountered error finding root CA`.
  Fix: set to `system-store` so the agent trusts the OS CA bundle.

If you're resuming an environment where those weren't set at bootstrap:
```bash
curl -fsS -X PUT -H "Authorization: Bearer $RANCHER_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "{\"value\":\"$RANCHER_URL\"}" "$RANCHER_URL/v3/settings/server-url"
curl -fsS -X PUT -H "Authorization: Bearer $RANCHER_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"value":"system-store"}' "$RANCHER_URL/v3/settings/agent-tls-mode"
```
Then re-apply the import manifest on each server node — its generated
`STRICT_VERIFY` env var will now be `false`, letting `cattle-cluster-agent`
connect.

### GPU / vCPU quota (`ErrCode_InsufficientVCPUQuota` on NCASv3_T4)
The inference cluster has an optional GPU worker. If you hit quota in West
US, either:

1. Pick a smaller VM you have quota for:
   ```
   terraform apply -var 'gpu_vm_size=Standard_NC6s_v3'
   ```
2. Move the inference cluster to a region with capacity by editing
   `vnet_2_location` in `environments/00-infra/variables.tf` (or supply it
   via a `terraform.tfvars` file).
3. Disable the GPU pool while you request a quota increase:
   ```
   terraform apply -var 'gpu_node_pool_enabled=false'
   ```

### Requesting a quota increase from the CLI
Requires Azure CLI 2.54+ (quota extension installs automatically):
```bash
SUB_ID=$(az account show --query id -o tsv)
REGION=westus
az quota list --scope "/subscriptions/${SUB_ID}/providers/Microsoft.Compute/locations/${REGION}" -o table
az quota update \
  --resource-name "Standard NCASv3_T4 Family" \
  --scope "/subscriptions/${SUB_ID}/providers/Microsoft.Compute/locations/${REGION}" \
  --resource-type dedicated \
  --limit-object value=8
```
For a **new** quota, use `az quota create` with the same parameters.

### LoadBalancer service stuck `<pending>`
Means cloud-provider-azure isn't up (or lacks Contributor). Check:
```bash
KUBECONFIG=./kubeconfigs/gateway-cluster.yaml kubectl -n kube-system logs deploy/cloud-controller-manager --tail=100
```
The most common cause is `make install-azure-addons` being skipped or the
VM's managed identity missing the role assignment (see
`environments/10-clusters/nodes.tf`).

### PVCs stuck `Pending`
Confirm `managed-csi` is the default StorageClass and the CSI controller is
healthy:
```bash
KUBECONFIG=./kubeconfigs/embedding-cluster.yaml kubectl get sc
KUBECONFIG=./kubeconfigs/embedding-cluster.yaml kubectl -n kube-system get pods -l app=csi-azuredisk-controller
```

### Recovering from partial destroy
If `make destroy` fails mid-way (typical if the Rancher token expired), you
can force-clean the Azure side and reset Terraform state:
```bash
az group delete --name calico-clusters --yes --no-wait
rm -rf environments/00-infra/.terraform environments/10-clusters/.terraform
```
Then re-run `make setup-backend infra`.
