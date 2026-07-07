#!/bin/bash
# Poll Rancher until the API is reachable, then exchange the bootstrap
# password for an API token. Writes RANCHER_URL and RANCHER_TOKEN into .env
# for downstream consumers (10-clusters Terraform + fetch-kubeconfigs.sh).
#
# Usage: ./wait-for-rancher.sh <rancher-url> <bootstrap-password> <env-file>
#
# Idempotent: if a valid token already exists in .env, it re-uses it.
set -euo pipefail

RANCHER_URL="${1:-}"
BOOTSTRAP_PASSWORD="${2:-}"
ENV_FILE="${3:-.env}"

if [[ -z "$RANCHER_URL" || -z "$BOOTSTRAP_PASSWORD" ]]; then
  echo "Usage: $0 <rancher-url> <bootstrap-password> [env-file]" >&2
  exit 1
fi

echo "==> waiting for Rancher at ${RANCHER_URL}"
attempt=0
max_attempts=120  # ~20 minutes at 10s intervals; LE cert issuance can be slow
until curl -fsS --max-time 5 "${RANCHER_URL}/ping" >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [[ $attempt -ge $max_attempts ]]; then
    echo "Rancher did not become ready in time." >&2
    exit 1
  fi
  sleep 10
  printf "."
done
echo
echo "Rancher /ping is up."

# Wait for /v3-public/authProviders to be served (Rancher chart bootstrap done)
until curl -fsS --max-time 5 "${RANCHER_URL}/v3-public/authProviders" >/dev/null 2>&1; do
  sleep 5
done

echo "==> logging in with bootstrap password"
LOGIN_JSON=$(curl -fsS -X POST \
  -H 'Content-Type: application/json' \
  -d "{\"username\":\"admin\",\"password\":\"${BOOTSTRAP_PASSWORD}\"}" \
  "${RANCHER_URL}/v3-public/localProviders/local?action=login")

LOGIN_TOKEN=$(echo "$LOGIN_JSON" | jq -r '.token')
if [[ -z "$LOGIN_TOKEN" || "$LOGIN_TOKEN" == "null" ]]; then
  echo "Login failed. Response:" >&2
  echo "$LOGIN_JSON" >&2
  exit 1
fi

echo "==> creating long-lived API token"
TOKEN_JSON=$(curl -fsS -X POST \
  -H "Authorization: Bearer ${LOGIN_TOKEN}" \
  -H 'Content-Type: application/json' \
  -d '{"type":"token","description":"terraform-10-clusters","ttl":0}' \
  "${RANCHER_URL}/v3/token")

API_TOKEN=$(echo "$TOKEN_JSON" | jq -r '.token')
if [[ -z "$API_TOKEN" || "$API_TOKEN" == "null" ]]; then
  echo "Token creation failed. Response:" >&2
  echo "$TOKEN_JSON" >&2
  exit 1
fi

################################################################################
# Post-bootstrap Rancher settings. When Rancher is bootstrapped via API (as we
# do here — no first-login UI flow), two settings stay at their unusable
# defaults and every downstream imported cluster gets stuck:
#
#  1. server-url ""            -> agents never see "AgentDeployed=True";
#                                 the cluster hangs at state=provisioning.
#  2. agent-tls-mode "strict"  -> generated cattle-cluster-agent manifest
#                                 uses STRICT_VERIFY=true; with a public LE
#                                 cert (empty /cacerts), the agent aborts
#                                 with "requested strict CA verification
#                                 with no CA checksum provided".
################################################################################
echo "==> setting Rancher server-url to ${RANCHER_URL}"
curl -fsS -X PUT \
  -H "Authorization: Bearer ${API_TOKEN}" \
  -H 'Content-Type: application/json' \
  -d "{\"value\":\"${RANCHER_URL}\"}" \
  "${RANCHER_URL}/v3/settings/server-url" > /dev/null

echo "==> setting Rancher agent-tls-mode to system-store (trusts OS CA / LE)"
curl -fsS -X PUT \
  -H "Authorization: Bearer ${API_TOKEN}" \
  -H 'Content-Type: application/json' \
  -d '{"value":"system-store"}' \
  "${RANCHER_URL}/v3/settings/agent-tls-mode" > /dev/null

echo "==> writing RANCHER_URL and RANCHER_TOKEN to ${ENV_FILE}"
tmp=$(mktemp)
{
  # keep every existing line except previous RANCHER_URL / RANCHER_TOKEN
  if [[ -f "$ENV_FILE" ]]; then
    grep -v '^RANCHER_URL=\|^RANCHER_TOKEN=' "$ENV_FILE" || true
  fi
  echo "RANCHER_URL=${RANCHER_URL}"
  echo "RANCHER_TOKEN=${API_TOKEN}"
} > "$tmp"
mv "$tmp" "$ENV_FILE"

echo "Rancher is ready. API token written to ${ENV_FILE}."
