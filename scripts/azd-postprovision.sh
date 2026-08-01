#!/usr/bin/env bash

set -euo pipefail

AZD_ENVIRONMENT="${AZURE_ENV_NAME:-}"

if [[ -z "${AZD_ENVIRONMENT}" ]]; then
  echo "AZURE_ENV_NAME is not set. Run this script through 'azd provision'." >&2
  exit 1
fi

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Required command not found: $1" >&2
    exit 1
  fi
}

require_command az
require_command azd
require_command curl

azd_env_get() {
  local value
  value="$(azd env get-value "$1" --environment "${AZD_ENVIRONMENT}" 2>/dev/null)" || return 0
  echo "${value}"
}

# ---------------------------------------------------------------------------
# Read required values
# ---------------------------------------------------------------------------

UMAMI_ADMIN_USERNAME="$(azd_env_get "UMAMI_ADMIN_USERNAME")"
UMAMI_ADMIN_PASSWORD="$(azd_env_get "UMAMI_ADMIN_PASSWORD")"
UMAMI_NAME="$(azd_env_get "UMAMI_NAME")"

if [[ -z "${UMAMI_ADMIN_USERNAME}" || -z "${UMAMI_ADMIN_PASSWORD}" ]]; then
  echo "UMAMI_ADMIN_USERNAME or UMAMI_ADMIN_PASSWORD not set in azd environment. Skipping credential rotation." >&2
  exit 0
fi

# ---------------------------------------------------------------------------
# Resolve the Container App URL from Azure
# ---------------------------------------------------------------------------

NORMALIZED_NAME="$(printf '%s' "${UMAMI_NAME}" | tr '[:upper:]' '[:lower:]' | tr '_' '-')"
SHORT_NAME="$(printf '%s' "${NORMALIZED_NAME}" | cut -c1-18)"
RESOURCE_GROUP="$(az group list --query "[?starts_with(name, 'rg-${SHORT_NAME}-')].name | [0]" -o tsv 2>/dev/null)"

if [[ -z "${RESOURCE_GROUP}" ]]; then
  echo "Could not find resource group for '${UMAMI_NAME}'. Skipping credential rotation." >&2
  exit 0
fi

CONTAINER_APP_FQDN="$(az containerapp list \
  --resource-group "${RESOURCE_GROUP}" \
  --query "[0].properties.configuration.ingress.fqdn" \
  -o tsv 2>/dev/null)"

if [[ -z "${CONTAINER_APP_FQDN}" ]]; then
  echo "Could not resolve Container App FQDN. Skipping credential rotation." >&2
  exit 0
fi

UMAMI_URL="https://${CONTAINER_APP_FQDN}"

# ---------------------------------------------------------------------------
# Wait for Umami to become healthy
# ---------------------------------------------------------------------------

echo "Waiting for Umami at ${UMAMI_URL} to become healthy..."

MAX_WAIT=180
ELAPSED=0
INTERVAL=10

until curl -sf "${UMAMI_URL}/api/heartbeat" -o /dev/null 2>/dev/null; do
  if (( ELAPSED >= MAX_WAIT )); then
    echo "Umami did not become healthy within ${MAX_WAIT}s. Skipping credential rotation." >&2
    exit 0
  fi
  sleep "${INTERVAL}"
  ELAPSED=$(( ELAPSED + INTERVAL ))
  echo "  Still waiting... (${ELAPSED}s elapsed)"
done

echo "Umami is healthy."

# ---------------------------------------------------------------------------
# Attempt login with the default credentials (admin / umami).
# If that fails, try the desired credentials — the rotation may already be done.
# ---------------------------------------------------------------------------

DEFAULT_USERNAME="admin"
DEFAULT_PASSWORD="umami"

login_response="$(curl -sf \
  -X POST "${UMAMI_URL}/api/auth/login" \
  -H "Content-Type: application/json" \
  -d "{\"username\": \"${DEFAULT_USERNAME}\", \"password\": \"${DEFAULT_PASSWORD}\"}" \
  2>/dev/null || true)"

TOKEN="$(printf '%s' "${login_response}" | grep -o '"token":"[^"]*"' | cut -d'"' -f4 || true)"

if [[ -z "${TOKEN}" ]]; then
  # Try logging in with the already-configured credentials to verify they work.
  verify_response="$(curl -sf \
    -X POST "${UMAMI_URL}/api/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"username\": \"${UMAMI_ADMIN_USERNAME}\", \"password\": \"${UMAMI_ADMIN_PASSWORD}\"}" \
    2>/dev/null || true)"

  if printf '%s' "${verify_response}" | grep -q '"token"'; then
    echo "Admin credentials already rotated to the configured values. Nothing to do."
    exit 0
  fi

  echo "Could not log in with default or configured credentials. Manual intervention may be required." >&2
  exit 0
fi

USER_ID="$(printf '%s' "${login_response}" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4 || true)"

if [[ -z "${USER_ID}" ]]; then
  echo "Could not determine admin user ID from login response. Skipping credential rotation." >&2
  exit 0
fi

# ---------------------------------------------------------------------------
# Update username and password in a single request
# ---------------------------------------------------------------------------

update_payload="{\"password\": \"${UMAMI_ADMIN_PASSWORD}\""
if [[ "${UMAMI_ADMIN_USERNAME}" != "${DEFAULT_USERNAME}" ]]; then
  update_payload="${update_payload}, \"username\": \"${UMAMI_ADMIN_USERNAME}\""
fi
update_payload="${update_payload}}"

update_response="$(curl -sf \
  -X POST "${UMAMI_URL}/api/users/${USER_ID}" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d "${update_payload}" \
  2>/dev/null || true)"

if ! printf '%s' "${update_response}" | grep -q '"id"'; then
  echo "Credential update failed. Response: ${update_response}" >&2
  exit 1
fi

KV_NAME="$(az keyvault list --resource-group "${RESOURCE_GROUP}" --query '[0].name' -o tsv 2>/dev/null)"
echo "Admin credentials rotated and stored in Key Vault."
echo "  Username secret : ${KV_NAME}/secrets/umami-admin-username"
echo "  Password secret : ${KV_NAME}/secrets/umami-admin-password"
