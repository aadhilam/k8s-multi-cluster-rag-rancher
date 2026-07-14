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

## Current state (as of session 3, 2026-07-13)

**✅ CLEAN-APPLY VERIFIED (session 3, 2026-07-13).** The priority task
below is DONE. From a cold Azure sub (only `tfstate-rg` + empty state
blobs present), a single `make all && make rag-apply` ran to completion
with zero manual intervention, and the federation smoke test passed:

```
curl -X POST http://<frontend_lb_ip>/api/rag/query \
  -d '{"question":"What is Kubernetes?"}'
→ HTTP 200 in 2.6s, JSON with real .answer AND 3 populated .sources
  (source_count=3, embedding_dims=768)
```

Every one of the 18 codified gotchas held on the first try:
- All 10 nodes across 3 regions came up `Ready` with no manual untainting
  (gotcha #1 / #2 — VM-name = node-name fix works).
- All RAG PVCs `Bound`, none Pending (gotcha #1 CSI-attach fix works).
  The runtime `emptyDir` patch from earlier sessions was NOT needed.
- `check-cc` reported `License checks passed.` truthfully — the fixed
  fail-loudly version (gotcha #14) + Rancher webhook patch (#16) held.
- Federated `rag-agent` Service (in the `inference` ns on gateway-cluster)
  resolved to the real inference-cluster rag-agent pod IP via Calico
  Cloud's federatedservices controller (gotchas #16–#18).

The clean-apply itself was ~45–60 min end to end. The pipeline can now
be considered production-ready for this topology.

**Verified end-to-end during session 2 (superseded by session 3):**
cross-cluster RAG queries return HTTP 200 with real answers + source
retrieval. Federated `rag-agent` Service on gateway-cluster resolves to
inference-cluster pod IPs via Calico Cloud's federatedservices controller.

**Correction to session-1 claim:** the previous "verified end-to-end"
was misleading — the RAG *frontend landing page* returned 200 but the
`/api/rag/query` path was silently 502 (federation never worked because
`install-cc` never actually finished — `check-cc` was falsely reporting
success, see gotcha #14 below). RCCs being present ≠ federation working.

**Clean-apply caveat (RESOLVED in session 3 — see above).** Session-2
fixes were applied incrementally during rescue, not by a from-scratch
`make all` run, so a truly clean apply was still unverified at the end
of session 2. Session 3 ran exactly that from a cold sub and it passed.

**Sandbox note:** the previous agent (Claude Code) could not run
`az group delete` or `terraform destroy` directly — those had to be
invoked by the user with a `!<cmd>` prefix. Same limits apply going
forward. Everything else (terraform apply/init/plan, `az vm run-command`,
kubectl, helm, curl) works fine.

## Priority task: verify clean-apply pipeline  ✅ DONE (session 3, 2026-07-13)

This was the session-1/2 open item; session 3 completed it successfully
(see "Current state" above). Kept here as the canonical reference for the
exact from-scratch sequence — it is what session 3 ran and verified.

Assuming Azure is empty and `.env` is populated with
`LETSENCRYPT_EMAIL`, `RANCHER_BOOTSTRAP_PASSWORD`, `CALICO_CLOUD_KEY`:

```
make setup-backend
make infra                  # ~15 min (Rancher VM + LE issuance)
make rancher-ready          # ~5–15 min polling
make clusters               # ~15 min (10 VMs across 3 regions)
make bootstrap-cluster      # NEW: installs Calico OSS + CCM on server VMs
                            # directly via `az vm run-command` — breaks the
                            # CNI/CCM/import deadlock (gotcha #11)
make kubeconfigs
make install-azure-addons   # cloud-provider-azure + Disk CSI + GPU op
make install-calico check-api install-cc check-cc
make mesh
make rag-apply
```

Or just `make all && make rag-apply`. `make all` chains everything
through `mesh` (with the new `bootstrap-cluster` step inserted between
`clusters` and `kubeconfigs`).

**Smoke test that actually proves federation works** (previous session's
`curl http://<pip>/` was the wrong test — it hit the frontend, not the
RAG backend):

```
FRONTEND_IP=$(KUBECONFIG=./kubeconfigs/gateway-cluster.yaml \
  kubectl -n gateway get svc frontend -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
curl -sS -X POST http://$FRONTEND_IP/api/rag/query \
  -H 'Content-Type: application/json' \
  -d '{"question":"What is Kubernetes?"}'
```

Expect JSON with `.answer` and `.sources` fields. A 502 here means
federation is broken — see gotchas #16–#18.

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
list of 10 (found during session 1) with pointers to where each is
handled in code. Short version of session-1 rules:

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

## Session-2 gotchas (discovered 2026-07-08, all codified)

The original session missed these because it never actually tested a RAG
query end-to-end — `curl http://<pip>/` only hits the frontend landing
page. The `/api/rag/query` path was silently 502 the whole time.

11. **CNI/CCM/import deadlock.** RKE2 is configured with `cni: none` +
    `cloud-provider-name: external`, so nodes come up NotReady AND
    tainted `node.cloudprovider.kubernetes.io/uninitialized`. Both block
    `cattle-cluster-agent` from scheduling, so imported clusters never
    reach `state=active` in Rancher, so `fetch-kubeconfigs.sh` (which
    polls for active) hangs forever. `make all`'s original order
    (`clusters → kubeconfigs → install-azure-addons → install-calico`)
    can't self-bootstrap. Fix: new `scripts/bootstrap-cluster.sh` +
    Makefile target `bootstrap-cluster` inserted between `clusters` and
    `kubeconfigs`. It uses `az vm run-command invoke` on each cluster's
    server VM to install Calico OSS + cloud-provider-azure using the
    local `/etc/rancher/rke2/rke2.yaml`, so the cluster can reach
    `active` without an external kubeconfig.

12. **`az vm run-command` runs under dash, not bash.** `set -o pipefail`
    fails on line 1 with "Illegal option" and the entire remote script
    silently exits, but `az` still returns 0. Fix: wrap the actual work
    in `bash <<'BASH_EOF' ... BASH_EOF` inside the remote script, and
    emit an explicit `BOOTSTRAP_OK` marker at the end so the caller can
    grep for it (`az vm run-command` exit code is useless).
    See `scripts/bootstrap-cluster.sh`.

13. **Makefile `include .env` bakes values at parse time.** Targets
    later in `make all` see the OLD `RANCHER_URL` / `RANCHER_TOKEN`
    even after `rancher-ready` rewrites `.env`. This causes `clusters`
    to bake the *previous run's* Rancher URL into cloud-init → downstream
    VMs try to register with a dead Rancher → imports never happen.
    Fix: `clusters` and `kubeconfigs` targets re-source `.env` at recipe
    time via `set -a; . ./.env; set +a`.

14. **`check-cc` silently reported success on failure.** The target ran
    three `check-cc-license.sh` children in parallel then `wait` (no
    args), which returns 0 regardless of child exit, then unconditionally
    printed "License checks passed." This masked the CC install failing
    on all 3 clusters (gotcha #16). Fix: capture per-child PID, per-PID
    wait, aggregate failure, exit non-zero if any child failed.

15. **`azuredisk-csi-driver` chart doesn't ship a StorageClass.** The
    old script assumed the chart created `managed-csi` and just added
    the default-class annotation, but `managed-csi` never existed →
    script exited 1. Fix: bundle `scripts/manifests/managed-csi.yaml`
    (StandardSSD_LRS, matches AKS default so RAG PVCs work unchanged)
    and `kubectl apply` it explicitly.

16. **Rancher's admission webhook denies Calico Cloud installer's SSA
    calls that touch `pod-security.kubernetes.io/enforce`.** The
    calico-cloud operator's in-cluster kubectl (running as SA
    `calico-cloud:calico-cloud`) hits
    `rancher.cattle.io.namespaces.namespaces` with an SSA claim on
    that PSA label, and Rancher blocks non-admin SAs from setting PSA
    levels — returns 401 "Unauthorized." Installer retries every ~7
    min, never converges, `check-cc` (if fixed per #14) fails.
    Symptom in operator log: `error: You must be logged in to the
    server (admission webhook "rancher.cattle.io.namespaces" denied
    the request: Unauthorized)`. Fix: new
    `scripts/patch-rancher-webhook.sh` adds tigera-* / calico-*
    namespaces to the webhook's `namespaceSelector.NotIn` exemption
    list. Wired into `Makefile` `install-cc` target BEFORE
    `install-calico-cloud.sh` runs on each cluster.

17. **Cluster-mesh federation needs the right server URL, CRD group,
    and skip-flags.** Three sub-issues:
    - `scripts/cluster-mesh.sh` was verbatim from the AKS/Calico
      Enterprise repo — it created `RemoteClusterConfiguration` under
      `projectcalico.org/v3` (Enterprise API served by calico-apiserver).
      Calico Cloud only serves it at `crd.projectcalico.org/v1`. Fixed:
      manifest uses `crd.projectcalico.org/v1`, which works on both
      Cloud and Enterprise.
    - The script extracts the federation server URL from the
      Rancher-proxied kubeconfig (`https://rancher.../k8s/clusters/<id>`).
      That URL rejects downstream SA tokens as `system:unauthenticated`.
      Overrides needed: `FEDERATION_SERVER_<name>=https://<private-ip>:6443`
      (server VM private IPs, reachable via VNet mesh peering),
      `FEDERATION_INSECURE_SKIP_TLS=true` (RKE2 self-signed cert),
      `SKIP_LOCAL_TEST=true` (our machine can't reach the private IPs
      directly). All wired into the `Makefile` `mesh` target.

18. **Server VM private IPs are dynamic — don't hardcode them.** Any
    time a cluster server VM gets recreated (e.g., Terraform detects
    a cloud-init template diff), Azure may allocate a NEW private IP
    (agent VMs I saw claim IPs .4/.5/.6 in overlapping ways). The
    original Makefile mesh target hardcoded `10.20.1.4` for
    `inference-01`, but after one recreate that VM was on `10.20.1.5`
    → federation controller couldn't reach the API server → federation
    silently broken (RAG queries 502). Fix: mesh target now uses
    `$$(az vm show -g calico-clusters -n <vm-name> -d --query privateIps -o tsv)`
    inline at recipe execution to always resolve current IPs.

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
