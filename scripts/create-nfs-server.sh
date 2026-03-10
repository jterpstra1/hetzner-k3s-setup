#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Source .env if present
if [[ -f "${REPO_DIR}/.env" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${REPO_DIR}/.env"
  set +a
fi

API="https://api.hetzner.cloud/v1"
: "${HCLOUD_TOKEN:?HCLOUD_TOKEN is required}"

CLUSTER_NAME="${CLUSTER_NAME:-vdgt-k3s}"
SERVER_NAME="${SERVER_NAME:-nfs-01}"
SERVER_TYPE="${SERVER_TYPE:-cx22}"
IMAGE="${IMAGE:-ubuntu-24.04}"
LOCATION="${LOCATION:-nbg1}"
VOLUME_NAME="${VOLUME_NAME:-nfs-data-01}"
VOLUME_SIZE="${VOLUME_SIZE:-100}"
SSH_KEY_NAME="${SSH_KEY_NAME:-default}"
ALLOWED_SSH_CIDR="${ALLOWED_SSH_CIDR:-0.0.0.0/0}"

require_bin() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required binary: $1" >&2
    exit 1
  }
}

require_bin curl
require_bin jq

hcloud_api() {
  local method="$1"
  local path="$2"
  local body="${3:-}"

  if [[ -n "$body" ]]; then
    curl -fsS -X "$method" \
      -H "Authorization: Bearer ${HCLOUD_TOKEN}" \
      -H "Content-Type: application/json" \
      "${API}${path}" \
      -d "$body"
  else
    curl -fsS -X "$method" \
      -H "Authorization: Bearer ${HCLOUD_TOKEN}" \
      "${API}${path}"
  fi
}

wait_for_action() {
  local action_id="$1"
  while true; do
    local status
    status="$(hcloud_api GET "/actions/${action_id}" | jq -r '.action.status')"
    case "$status" in
      success)
        break
        ;;
      running)
        sleep 2
        ;;
      error)
        hcloud_api GET "/actions/${action_id}" | jq . >&2
        exit 1
        ;;
      *)
        echo "Unexpected action status: $status" >&2
        exit 1
        ;;
    esac
  done
}

# ── Discover existing cluster resources ──────────────────────────────────────
echo "==> Discovering existing hetzner-k3s resources for cluster: ${CLUSTER_NAME}"

"${SCRIPT_DIR}/discover-cluster-resources.sh"

# Re-source .env to pick up discovered values
set -a
# shellcheck source=/dev/null
source "${REPO_DIR}/.env"
set +a

if [[ -z "${CLUSTER_NETWORK_ID:-}" ]]; then
  echo "ERROR: Could not find network '${CLUSTER_NAME}'. Is the cluster deployed?" >&2
  exit 1
fi

if [[ -z "${CLUSTER_FIREWALL_ID:-}" ]]; then
  echo "ERROR: Could not find firewall '${CLUSTER_NAME}'. Is the cluster deployed?" >&2
  exit 1
fi

# Use the cluster's private network subnet as the NFS allowed CIDR
NFS_CIDR="${CLUSTER_NETWORK_SUBNET}"
echo "Using network ${CLUSTER_NETWORK_NAME} (id=${CLUSTER_NETWORK_ID}, subnet=${NFS_CIDR})"
echo "Using firewall ${CLUSTER_FIREWALL_NAME} (id=${CLUSTER_FIREWALL_ID})"

# ── Add NFS + SSH rules to the existing cluster firewall ─────────────────────
echo ""
echo "==> Checking cluster firewall rules"

EXISTING_RULES="$(hcloud_api GET "/firewalls/${CLUSTER_FIREWALL_ID}" | jq '.firewall.rules')"

has_rule() {
  local protocol="$1" port="$2"
  echo "$EXISTING_RULES" | jq -e \
    --arg proto "$protocol" --arg port "$port" \
    'any(.[]; .protocol == $proto and .port == $port and .direction == "in")' \
    >/dev/null 2>&1
}

# Check if the existing SSH rule already covers ALLOWED_SSH_CIDR
ssh_cidr_covered() {
  echo "$EXISTING_RULES" | jq -e \
    --arg cidr "$ALLOWED_SSH_CIDR" \
    'any(.[]; .protocol == "tcp" and .port == "22" and .direction == "in" and (.source_ips | index($cidr)))' \
    >/dev/null 2>&1
}

UPDATED_RULES="$EXISTING_RULES"
CHANGES=0

# Ensure SSH rule includes ALLOWED_SSH_CIDR
if has_rule "tcp" "22"; then
  if ! ssh_cidr_covered; then
    echo "  Extending SSH rule to include ${ALLOWED_SSH_CIDR}"
    UPDATED_RULES="$(echo "$UPDATED_RULES" | jq \
      --arg cidr "$ALLOWED_SSH_CIDR" \
      'map(if .protocol == "tcp" and .port == "22" and .direction == "in"
        then .source_ips += [$cidr] | .source_ips |= unique
        else . end)')"
    CHANGES=$((CHANGES + 1))
  else
    echo "  SSH rule already covers ${ALLOWED_SSH_CIDR}"
  fi
else
  echo "  Adding: tcp/22 (SSH) from ${ALLOWED_SSH_CIDR}"
  UPDATED_RULES="$(echo "$UPDATED_RULES" | jq \
    --arg cidr "$ALLOWED_SSH_CIDR" \
    '. + [{direction:"in", protocol:"tcp", port:"22", source_ips:[$cidr], description:"SSH"}]')"
  CHANGES=$((CHANGES + 1))
fi

# NFS rules
if ! has_rule "tcp" "2049"; then
  echo "  Adding: tcp/2049 (nfs) from ${NFS_CIDR}"
  UPDATED_RULES="$(echo "$UPDATED_RULES" | jq \
    --arg cidr "$NFS_CIDR" \
    '. + [{direction:"in", protocol:"tcp", port:"2049", source_ips:[$cidr], description:"nfs"}]')"
  CHANGES=$((CHANGES + 1))
fi

if ! has_rule "tcp" "111"; then
  echo "  Adding: tcp/111 (rpcbind) from ${NFS_CIDR}"
  UPDATED_RULES="$(echo "$UPDATED_RULES" | jq \
    --arg cidr "$NFS_CIDR" \
    '. + [{direction:"in", protocol:"tcp", port:"111", source_ips:[$cidr], description:"rpcbind"}]')"
  CHANGES=$((CHANGES + 1))
fi

if ! has_rule "udp" "111"; then
  echo "  Adding: udp/111 (rpcbind-udp) from ${NFS_CIDR}"
  UPDATED_RULES="$(echo "$UPDATED_RULES" | jq \
    --arg cidr "$NFS_CIDR" \
    '. + [{direction:"in", protocol:"udp", port:"111", source_ips:[$cidr], description:"rpcbind-udp"}]')"
  CHANGES=$((CHANGES + 1))
fi

if [[ "$CHANGES" -gt 0 ]]; then
  echo "  Applying ${CHANGES} firewall change(s)"
  FIREWALL_UPDATE="$(jq -n --argjson rules "$UPDATED_RULES" '{rules: $rules}')"
  hcloud_api POST "/firewalls/${CLUSTER_FIREWALL_ID}/actions/set_rules" "$FIREWALL_UPDATE" >/dev/null
  echo "  Firewall updated"
else
  echo "  All rules already present, skipping"
fi

# ── Look up SSH key ──────────────────────────────────────────────────────────
echo ""
echo "==> Looking up SSH key: ${SSH_KEY_NAME}"
SSH_KEY_ID="$(hcloud_api GET "/ssh_keys?name=${SSH_KEY_NAME}" | jq -r '.ssh_keys[0].id')"
if [[ -z "$SSH_KEY_ID" || "$SSH_KEY_ID" == "null" ]]; then
  echo "SSH key '${SSH_KEY_NAME}' not found in Hetzner Cloud project" >&2
  exit 1
fi

# ── Create server on the existing network and firewall ───────────────────────
echo ""
echo "==> Creating server ${SERVER_NAME}"
SERVER_PAYLOAD="$({
  jq -n \
    --arg name "$SERVER_NAME" \
    --arg server_type "$SERVER_TYPE" \
    --arg image "$IMAGE" \
    --arg location "$LOCATION" \
    --argjson ssh_key_id "$SSH_KEY_ID" \
    --argjson firewall_id "$CLUSTER_FIREWALL_ID" \
    --argjson network_id "$CLUSTER_NETWORK_ID" \
    '{
      name: $name,
      server_type: $server_type,
      image: $image,
      location: $location,
      ssh_keys: [$ssh_key_id],
      firewalls: [{firewall: $firewall_id}],
      networks: [$network_id]
    }'
})"

SERVER_JSON="$(hcloud_api POST "/servers" "$SERVER_PAYLOAD")"
SERVER_ID="$(echo "$SERVER_JSON" | jq -r '.server.id')"
SERVER_ACTION_ID="$(echo "$SERVER_JSON" | jq -r '.action.id')"
wait_for_action "$SERVER_ACTION_ID"

# ── Create and attach volume ─────────────────────────────────────────────────
echo ""
echo "==> Creating volume ${VOLUME_NAME} (${VOLUME_SIZE} GiB)"
VOLUME_PAYLOAD="$({
  jq -n \
    --arg name "$VOLUME_NAME" \
    --arg location "$LOCATION" \
    --argjson size "$VOLUME_SIZE" \
    '{
      name: $name,
      size: $size,
      location: $location,
      format: "xfs"
    }'
})"

VOLUME_JSON="$(hcloud_api POST "/volumes" "$VOLUME_PAYLOAD")"
VOLUME_ID="$(echo "$VOLUME_JSON" | jq -r '.volume.id')"

echo "==> Attaching volume ${VOLUME_ID} to server ${SERVER_ID}"
ATTACH_PAYLOAD="$(jq -n --argjson server_id "$SERVER_ID" '{server: $server_id, automount: false}')"
ATTACH_JSON="$(hcloud_api POST "/volumes/${VOLUME_ID}/actions/attach" "$ATTACH_PAYLOAD")"
ATTACH_ACTION_ID="$(echo "$ATTACH_JSON" | jq -r '.action.id')"
wait_for_action "$ATTACH_ACTION_ID"

# ── Summary ──────────────────────────────────────────────────────────────────
PUBLIC_IPV4="$(hcloud_api GET "/servers/${SERVER_ID}" | jq -r '.server.public_net.ipv4.ip')"
PRIVATE_IP="$(hcloud_api GET "/servers/${SERVER_ID}" | jq -r '.server.private_net[0].ip // empty')"

echo ""
echo "==> Done"
echo "Cluster:      ${CLUSTER_NAME}"
echo "Firewall:     ${CLUSTER_FIREWALL_NAME} (id=${CLUSTER_FIREWALL_ID}) — NFS rules added"
echo "Network:      ${CLUSTER_NETWORK_NAME} (id=${CLUSTER_NETWORK_ID})"
echo "Server ID:    ${SERVER_ID}"
echo "Volume ID:    ${VOLUME_ID}"
echo "Public IPv4:  ${PUBLIC_IPV4}"
if [[ -n "${PRIVATE_IP:-}" ]]; then
  echo "Private IPv4: ${PRIVATE_IP}"
fi

echo ""
echo "Next step: run the Ansible playbook against ${PUBLIC_IPV4}"