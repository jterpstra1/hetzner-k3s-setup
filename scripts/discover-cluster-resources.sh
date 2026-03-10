#!/usr/bin/env bash
set -euo pipefail

# Discover existing Hetzner Cloud resources created by hetzner-k3s
# and write the results into the .env file.
#
# Required: HCLOUD_TOKEN set in .env or environment
# Optional: CLUSTER_NAME (defaults to vdgt-k3s)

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

  curl -fsS -X "$method" \
    -H "Authorization: Bearer ${HCLOUD_TOKEN}" \
    "${API}${path}"
}

# --- Firewall ---
echo "Looking up firewall for cluster: ${CLUSTER_NAME}" >&2
FIREWALL_JSON="$(hcloud_api GET "/firewalls?name=${CLUSTER_NAME}")"
CLUSTER_FIREWALL_ID="$(echo "$FIREWALL_JSON" | jq -r '.firewalls[0].id // empty')"
CLUSTER_FIREWALL_NAME="$(echo "$FIREWALL_JSON" | jq -r '.firewalls[0].name // empty')"

if [[ -z "$CLUSTER_FIREWALL_ID" ]]; then
  echo "WARNING: No firewall named '${CLUSTER_NAME}' found" >&2
else
  RULE_COUNT="$(echo "$FIREWALL_JSON" | jq '.firewalls[0].rules | length')"
  echo "  Found firewall '${CLUSTER_FIREWALL_NAME}' (id=${CLUSTER_FIREWALL_ID}, ${RULE_COUNT} rules)" >&2
fi

# --- Network ---
echo "Looking up network for cluster: ${CLUSTER_NAME}" >&2
NETWORK_JSON="$(hcloud_api GET "/networks?name=${CLUSTER_NAME}")"
CLUSTER_NETWORK_ID="$(echo "$NETWORK_JSON" | jq -r '.networks[0].id // empty')"
CLUSTER_NETWORK_NAME="$(echo "$NETWORK_JSON" | jq -r '.networks[0].name // empty')"
CLUSTER_NETWORK_SUBNET="$(echo "$NETWORK_JSON" | jq -r '.networks[0].subnets[0].ip_range // empty')"

if [[ -z "$CLUSTER_NETWORK_ID" ]]; then
  echo "WARNING: No network named '${CLUSTER_NAME}' found" >&2
else
  echo "  Found network '${CLUSTER_NETWORK_NAME}' (id=${CLUSTER_NETWORK_ID}, subnet=${CLUSTER_NETWORK_SUBNET})" >&2
fi

# --- SSH keys ---
echo "Looking up SSH keys in project" >&2
SSH_KEYS_JSON="$(hcloud_api GET "/ssh_keys")"
CLUSTER_SSH_KEY_IDS="$(echo "$SSH_KEYS_JSON" | jq -r '[.ssh_keys[].id] | map(tostring) | join(",")')"
SSH_KEY_NAMES="$(echo "$SSH_KEYS_JSON" | jq -r '[.ssh_keys[].name] | join(", ")')"
echo "  Found SSH keys: ${SSH_KEY_NAMES}" >&2

# --- Existing cluster nodes ---
echo "Looking up existing servers with label cluster=${CLUSTER_NAME}" >&2
SERVERS_JSON="$(hcloud_api GET "/servers?label_selector=cluster%3D${CLUSTER_NAME}")"
CLUSTER_NODE_IPS="$(echo "$SERVERS_JSON" | jq -r '[.servers[].private_net[0].ip // empty] | map(select(. != "")) | join(",")')"
NODE_COUNT="$(echo "$SERVERS_JSON" | jq '.servers | length')"
echo "  Found ${NODE_COUNT} nodes" >&2

# --- Existing firewall SSH CIDRs ---
CLUSTER_SSH_CIDRS=""
if [[ -n "$CLUSTER_FIREWALL_ID" ]]; then
  CLUSTER_SSH_CIDRS="$(echo "$FIREWALL_JSON" | jq -r \
    '[.firewalls[0].rules[] | select(.direction == "in" and .protocol == "tcp" and .port == "22") | .source_ips[]] | unique | join(",")' \
  )"
  if [[ -n "$CLUSTER_SSH_CIDRS" ]]; then
    echo "  Existing SSH allowed CIDRs: ${CLUSTER_SSH_CIDRS}" >&2
  fi

  echo "" >&2
  echo "Current firewall rules:" >&2
  echo "$FIREWALL_JSON" | jq -r '.firewalls[0].rules[] | "  \(.direction) \(.protocol)/\(.port) from \(.source_ips // .destination_ips | join(",")) [\(.description // "no description")]"' >&2
fi

# --- Write discovered values into .env ───────────────────────────────────────
ENV_FILE="${REPO_DIR}/.env"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: ${ENV_FILE} not found" >&2
  exit 1
fi

update_env_var() {
  local key="$1" value="$2"
  if grep -q "^${key}=" "$ENV_FILE" 2>/dev/null; then
    # Update existing line
    sed -i '' "s|^${key}=.*|${key}=${value}|" "$ENV_FILE"
  elif grep -q "^# *${key}=" "$ENV_FILE" 2>/dev/null; then
    # Uncomment and set
    sed -i '' "s|^# *${key}=.*|${key}=${value}|" "$ENV_FILE"
  else
    # Append
    echo "${key}=${value}" >> "$ENV_FILE"
  fi
}

echo "" >&2
echo "Writing discovered values to ${ENV_FILE}" >&2

update_env_var "CLUSTER_FIREWALL_ID" "${CLUSTER_FIREWALL_ID:-}"
update_env_var "CLUSTER_FIREWALL_NAME" "${CLUSTER_FIREWALL_NAME:-}"
update_env_var "CLUSTER_NETWORK_ID" "${CLUSTER_NETWORK_ID:-}"
update_env_var "CLUSTER_NETWORK_NAME" "${CLUSTER_NETWORK_NAME:-}"
update_env_var "CLUSTER_NETWORK_SUBNET" "${CLUSTER_NETWORK_SUBNET:-}"
update_env_var "CLUSTER_SSH_CIDRS" "${CLUSTER_SSH_CIDRS:-}"
update_env_var "CLUSTER_SSH_KEY_IDS" "${CLUSTER_SSH_KEY_IDS:-}"
update_env_var "CLUSTER_NODE_IPS" "${CLUSTER_NODE_IPS:-}"

echo "Done — .env updated" >&2
