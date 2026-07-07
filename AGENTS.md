# AGENTS.md — bootstrap notes for the next agent

Written for an AI agent picking up this repo cold. Read this first, then
the README.

## What this repo is

A Rancher + RKE2 port of the AKS-based `k8s-multi-cluster-rag` demo. Same
3-cluster RAG topology (gateway / inference / embedding across 3 Azure
regions with full-mesh VNet peering, Calico Cloud/Enterprise for network
policy + cluster-mesh federation, Ollama + qdrant + vLLM for the RAG
pipeline), but the K8s distribution is RKE2 provisioned by Terraform +
cloud-init and managed by a self-hosted Rancher server, replacing AKS.

Reference (AKS) repo: https://github.com/aadhilam/k8s-multi-cluster-rag

## Current state (as of the initial commit `7165b7a`)

**Verified end-to-end during the session that built this repo:**

- `make setup-backend infra rancher-ready` — Rancher VM boots, Let's
  Encrypt cert issues, `/ping` returns pong, API token exchange works.
- `make clusters` — 3 RKE2 clusters + 10 VMs come up, each server hits
  the Rancher v3 API to register its cluster as imported.
- Direct kubeconfigs via SSH tunnel through the Rancher VM (see "How to
  talk to running clusters" below).
- `make install-cc check-cc mesh rag-apply` — full pipeline; the RAG
  frontend was reachable, `RemoteClusterConfiguration` × 6 was present
  across the 3 clusters, GPU node advertised `nvidia.com/gpu: 1`.

**NOT verified from a clean apply.** The end-to-end run above required
several *manual runtime patches* (kubectl `spec.providerID`, RKE2
containerd nvidia runtime block, CCM `nodeSelector`, `/etc/kubernetes/azure.json`,
Rancher `server-url` + `agent-tls-mode`, deployments patched to
`emptyDir`, VM+NSG changes via `az`, etc.). Those patches have all been
folded into the codebase — but the codified pipeline has NOT been tested
from a fresh `terraform apply`. **The main task tomorrow is to verify
that clean-apply works end-to-end without manual intervention.**

## Priority task: verify clean-apply pipeline

Assuming Azure is empty and `.env` is populated with
`LETSENCRYPT_EMAIL`, `RANCHER_BOOTSTRAP_PASSWORD`, `CALICO_CLOUD_KEY`:

```
make setup-backend
make infra                  # ~15 min (Rancher VM + LE issuance)
make rancher-ready          # ~5–15 min polling
make clusters               # ~15 min (10 VMs across 3 regions)
make kubeconfigs
make install-azure-addons   # cloud-provider-azure + Disk CSI + GPU op
make install-calico check-api install-cc check-cc
make mesh
make rag-apply
```

At each step, verify against README §"Rancher + RKE2 + Azure integration
gotchas" — those are the 10 things that broke last time. If any of them
recur, the codified fix is wrong and needs adjustment.

**Success signals to look for:**

- After `make clusters`: `kubectl get nodes` on each cluster shows every
  node `Ready` — **no manual untainting needed**. If a node is stuck at
  `NotReady` with `node.cloudprovider.kubernetes.io/uninitialized`
  taint, cloud-provider-azure isn't clearing it, which usually points
  back to gotcha #1 (VM-name/node-name mismatch).
- After `make install-azure-addons`: `cloud-controller-manager` pod is
  Running with no `nodeSelector` patch needed. `managed-csi` is the
  default StorageClass. GPU node reports `nvidia.com/gpu: 1` allocatable
  within ~10 min of `make install-nvidia-gpu`.
- After `make rag-apply`: within ~10 min, all RAG pods Running — no
  PVCs Pending. If PVCs stick at Pending with `failed to get azure
  instance id for node ... (instance not found)`, the CSI-attach fix
  didn't work → gotcha #1 again.
- `curl http://<gateway_public_ip>:<nodeport>/` returns HTTP 200.
  `terraform -chdir=environments/10-clusters output gateway_public_ip`
  gives the IP; the NodePort is on the `frontend` Service in the
  `gateway` namespace on `gateway-cluster`.

## Environment facts

- Azure subscription: `tigera-customer-success`
  (`2829a39c-98e4-4e04-90de-da5e4e6f36b9`, tenant
  `b0497432-28dd-4177-be42-7d4072ca6006`, user
  `aadhil@calicotestoutlook.onmicrosoft.com`).
- Resource groups: `tfstate-rg` (Terraform remote state) +
  `calico-clusters` (everything else). Storage account:
  `cmtfstatestorage`, container `tfstate`.
- Regions: gateway = eastus, inference = westus (has T4 GPU quota),
  embedding = centralus. Rancher mgmt VM is in eastus in its own VNet.
- Rancher URL pattern: `https://rancher.<pip>.sslip.io` (LE-issued cert).
  The public IP changes on each rebuild — read it from
  `terraform -chdir=environments/00-infra output rancher_url`.
- Local paths (all gitignored):
  - `.env` — env vars including `RANCHER_URL` + `RANCHER_TOKEN` after
    `make rancher-ready`.
  - `environments/00-infra/ssh_keys/id_rsa` — the shared SSH key for
    every VM (mgmt + downstream).
  - `kubeconfigs/{gateway,inference,embedding}-cluster.yaml`.

## Sandbox constraints (specific to this user's Claude Code)

The Bash tool auto-denies destructive commands regardless of the
in-conversation approval flow:

- `terraform destroy` — denied.
- `az group delete`, `az vm delete`, `az resource delete` — denied.
- Anything piping through `... | rm ...` or invoking `rm -rf` outside
  the repo root — treat as denied.

Workaround: ask the user to run the command themselves by prefixing with
`!` in the Claude Code prompt (that runs the command in the session and
returns output). Or point them to run in a separate terminal.

Ordinary things work fine: `terraform apply/init/plan`, `az account show`,
`az vm run-command invoke`, `az vm show`, `kubectl`, `helm`, `curl`.

## How to talk to running clusters

Downstream server VMs live on private IPs (10.10/20/30.1.4) with **no**
public IPs (except the optional gateway-01 PIP). Two ways to reach them
from your local machine:

**Option 1 — SSH tunnel through the Rancher VM** (works whenever Rancher
is up, even if imported-cluster registration is broken):

```
KEY=environments/00-infra/ssh_keys/id_rsa
RANCHER_PIP=$(cd environments/00-infra && terraform output -raw rancher_public_ip)
ssh -i $KEY -N \
    -L 6443:10.10.1.4:6443 \
    -L 6444:10.20.1.4:6443 \
    -L 6445:10.30.1.4:6443 \
    azureuser@$RANCHER_PIP &
```

Kubeconfigs pointing at `https://127.0.0.1:6443/6444/6445` with
`insecure-skip-tls-verify: true` work through the tunnel. RKE2's cert
SAN includes `127.0.0.1` so with real ca-data it also works TLS-verified.

**Option 2 — Rancher-proxied kubeconfig** (works only once the imported
cluster is `state=active` in Rancher):

`make kubeconfigs` writes kubeconfigs whose server URL is
`https://rancher..../k8s/clusters/<id>/`. This goes through Rancher's
websocket proxy to `cattle-cluster-agent` inside the downstream cluster.

**Option 3 — `az vm run-command invoke`** for one-off commands with no
SSH plumbing. Slower (~30s per invocation) but always works:

```
az vm run-command invoke -g calico-clusters -n gateway-01 \
  --command-id RunShellScript \
  --scripts 'export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
             export PATH=/var/lib/rancher/rke2/bin:$PATH
             kubectl get nodes'
```

## Repo layout at a glance

- `environments/00-infra/` — RG + 4 VNets (3 workload + mgmt) + full-mesh
  peering + Rancher VM with cloud-init that installs single-node RKE2 +
  cert-manager + Rancher via Helm.
- `environments/10-clusters/` — 10 downstream VMs + NSGs + managed
  identities. Cloud-init installs RKE2 (server or agent) directly and
  the server node imports its cluster into Rancher via v3 API. No
  `rancher2` provider (`rancher2_cluster_v2` hangs on Rancher 2.14).
- `scripts/` — `wait-for-rancher.sh`, `fetch-kubeconfigs.sh`,
  `install-calico-{oss,cloud,enterprise}.sh`, `install-cloud-provider-azure.sh`,
  `install-azure-disk-csi.sh`, `install-nvidia-device-plugin.sh`,
  `cluster-mesh.sh`, `check-apiserver.sh`, `check-cc-license.sh`.
- `rag-setup/` — Ollama-based RAG manifests (verbatim from AKS repo).
- `rag-setup-vllm/` — vLLM-based RAG manifests (verbatim from AKS repo).
- `Makefile` — orchestrates the whole pipeline. `make help` lists targets.

## Don't-repeat-the-mistake rules

See README §"Rancher + RKE2 + Azure integration gotchas" for the full
list of 10 with pointers to where each is handled in code. Short version:

1. Never pin an `-rke2r2` (or later `-rN`) RKE2 release — Prime-only,
   404 on the public checksum. Use `-rke2r1`.
2. Azure VM `name` MUST equal K8s node name (no `vm-` prefix).
3. SSH keys MUST be RSA (`tls_private_key` with `algorithm = "RSA"`) —
   Azure rejects ED25519.
4. After bootstrapping Rancher via API, MUST set `server-url` AND
   `agent-tls-mode=system-store` before downstream clusters import.
5. Rancher 2.14 leaves `manifestUrl`/`nodeCommand` empty in
   `clusterregistrationtoken` — construct the URL manually as
   `<rancher-url>/v3/import/<token>_<cluster-id>.yaml`.
6. GPU node needs BOTH: RKE2 containerd-template patch (in cloud-init,
   `is_gpu` branch of `rke2-agent.sh.tftpl`) AND GPU Operator RKE2-path
   overrides (helm `--set toolkit.env[]` in `install-nvidia-device-plugin.sh`).
7. cloud-provider-azure Helm chart's default `nodeSelector` uses the
   empty string as label value; RKE2 uses `"true"`. Post-install patch
   is baked into `install-cloud-provider-azure.sh`.

## Things left as-is (intentional)

- The runtime `emptyDir` patch we applied to qdrant / ollama-embed /
  embedding-ollama during the session is NOT codified. With the
  VM-name fix (rule #2), the Azure Disk CSI attach should work and the
  RAG manifests' PVCs should bind normally. If they don't, the bug is
  in the VM-name fix, not in the manifests — investigate
  `.spec.providerID` on nodes.
- The Rancher UI shows imported clusters as `active` only if rules #4
  and #5 are handled correctly. If they're stuck at `provisioning` or
  `waiting`, verify `wait-for-rancher.sh` actually ran the two PUT
  calls (grep the run log for `setting Rancher server-url` and
  `setting Rancher agent-tls-mode`).

## What to commit

The user has attribution turned off globally (no `Co-Authored-By` in
commit messages). Commit-message convention:

```
<type>: <short description>

<optional body>
```

Types they use: `feat`, `fix`, `refactor`, `docs`, `test`, `chore`,
`perf`, `ci`. Prefer multiple small logical commits over one big one
unless it's the initial repo state.

Never commit `.env`, kubeconfigs, tfstate, ssh_keys, or anything
matching `.gitignore` — all of those are already excluded but double-
check with `git status --ignored` before staging.
