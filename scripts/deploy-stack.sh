#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

AZD_ENVIRONMENT="dev"
NAME=""
REGION=""
STACK_NAME=""
POSTGRES_ADMIN_LOGIN=""
POSTGRES_ADMIN_PASSWORD=""
UMAMI_APP_SECRET=""
CONTAINER_IMAGE=""
POSTGRES_DATABASE_NAME=""
CONTAINER_CPU=""
CONTAINER_MEMORY=""
MAX_REPLICAS=""
declare -a ADMIN_USERS=()

usage() {
  cat <<'EOF'
Usage:
  scripts/deploy-stack.sh [options]

Options:
  --environment VALUE             azd environment name. Default: dev
  --name VALUE                    Base workload name. Persisted in the azd environment.
  --region VALUE                  Azure region. Persisted in the azd environment.
  --stack-name VALUE              Deployment stack name. Persisted in the azd environment.
  --admin-user VALUE              User principal name to add to the Entra admin group. Repeat to replace the saved azd environment list.
  --postgres-admin-login VALUE    PostgreSQL administrator login. Persisted in the azd environment.
  --container-image VALUE         Umami container image. Persisted in the azd environment.
  --postgres-database VALUE       Database name. Persisted in the azd environment.
  --container-cpu VALUE           Container Apps CPU allocation. Persisted in the azd environment.
  --container-memory VALUE        Container Apps memory allocation. Persisted in the azd environment.
  --max-replicas VALUE            Maximum container replicas. Persisted in the azd environment.
  --help                          Show this message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      NAME="$2"
      shift 2
      ;;
    --environment)
      AZD_ENVIRONMENT="$2"
      shift 2
      ;;
    --region)
      REGION="$2"
      shift 2
      ;;
    --stack-name)
      STACK_NAME="$2"
      shift 2
      ;;
    --admin-user)
      ADMIN_USERS+=("$2")
      shift 2
      ;;
    --postgres-admin-login)
      POSTGRES_ADMIN_LOGIN="$2"
      shift 2
      ;;
    --container-image)
      CONTAINER_IMAGE="$2"
      shift 2
      ;;
    --postgres-database)
      POSTGRES_DATABASE_NAME="$2"
      shift 2
      ;;
    --container-cpu)
      CONTAINER_CPU="$2"
      shift 2
      ;;
    --container-memory)
      CONTAINER_MEMORY="$2"
      shift 2
      ;;
    --max-replicas)
      MAX_REPLICAS="$2"
      shift 2
      ;;
    --help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Required command not found: $1" >&2
    exit 1
  fi
}

require_command az
require_command azd
require_command openssl

normalize_name() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | tr '_' '-'
}

generate_password() {
  openssl rand -base64 48 | tr -d '\n' | cut -c1-48
}

azd_env_file() {
  echo "${REPO_ROOT}/.azure/${AZD_ENVIRONMENT}/.env"
}

ensure_azd_environment() {
  if [[ ! -f "$(azd_env_file)" ]]; then
    azd env new "${AZD_ENVIRONMENT}" --no-prompt >/dev/null
  fi
}

azd_env_get() {
  azd env get-value "$1" --environment "${AZD_ENVIRONMENT}" 2>/dev/null || true
}

azd_env_set() {
  azd env set "$1" "$2" --environment "${AZD_ENVIRONMENT}" >/dev/null
}

read_or_default() {
  local explicit_value="$1"
  local env_key="$2"
  local default_value="$3"
  local persisted_value

  persisted_value="$(azd_env_get "${env_key}")"

  if [[ -n "${explicit_value}" ]]; then
    echo "${explicit_value}"
  elif [[ -n "${persisted_value}" ]]; then
    echo "${persisted_value}"
  else
    echo "${default_value}"
  fi
}

read_saved_admin_users() {
  local persisted_value
  persisted_value="$(azd_env_get "UMAMI_ADMIN_USERS")"

  if [[ -n "${persisted_value}" ]]; then
    IFS=';' read -r -a ADMIN_USERS <<< "${persisted_value}"
  fi
}

persist_admin_users() {
  if [[ ${#ADMIN_USERS[@]} -eq 0 ]]; then
    azd_env_set "UMAMI_ADMIN_USERS" ""
    return
  fi

  local joined=""
  local admin_user
  for admin_user in "${ADMIN_USERS[@]}"; do
    if [[ -n "${joined}" ]]; then
      joined="${joined};"
    fi
    joined="${joined}${admin_user}"
  done

  azd_env_set "UMAMI_ADMIN_USERS" "${joined}"
}

ensure_azd_environment

if [[ ${#ADMIN_USERS[@]} -eq 0 ]]; then
  read_saved_admin_users
fi

NAME="$(read_or_default "${NAME}" "UMAMI_NAME" "umami-analytics")"
REGION="$(read_or_default "${REGION}" "AZURE_LOCATION" "swedencentral")"
STACK_NAME="$(read_or_default "${STACK_NAME}" "UMAMI_STACK_NAME" "${NAME}")"
POSTGRES_ADMIN_LOGIN="$(read_or_default "${POSTGRES_ADMIN_LOGIN}" "UMAMI_POSTGRES_ADMIN_LOGIN" "umamiadmin")"
UMAMI_APP_SECRET="$(read_or_default "${UMAMI_APP_SECRET}" "UMAMI_APP_SECRET" "")"
CONTAINER_IMAGE="$(read_or_default "${CONTAINER_IMAGE}" "UMAMI_CONTAINER_IMAGE" "ghcr.io/umami-software/umami:latest")"
POSTGRES_DATABASE_NAME="$(read_or_default "${POSTGRES_DATABASE_NAME}" "UMAMI_POSTGRES_DATABASE_NAME" "umami")"
CONTAINER_CPU="$(read_or_default "${CONTAINER_CPU}" "UMAMI_CONTAINER_CPU" "0.5")"
CONTAINER_MEMORY="$(read_or_default "${CONTAINER_MEMORY}" "UMAMI_CONTAINER_MEMORY" "1Gi")"
MAX_REPLICAS="$(read_or_default "${MAX_REPLICAS}" "UMAMI_MAX_REPLICAS" "3")"

if [[ -z "${UMAMI_APP_SECRET}" ]]; then
  UMAMI_APP_SECRET="$(generate_password)"
fi

azd_env_set "UMAMI_NAME" "${NAME}"
azd_env_set "AZURE_LOCATION" "${REGION}"
azd_env_set "UMAMI_STACK_NAME" "${STACK_NAME}"
azd_env_set "UMAMI_POSTGRES_ADMIN_LOGIN" "${POSTGRES_ADMIN_LOGIN}"
azd_env_set "UMAMI_APP_SECRET" "${UMAMI_APP_SECRET}"
azd_env_set "UMAMI_CONTAINER_IMAGE" "${CONTAINER_IMAGE}"
azd_env_set "UMAMI_POSTGRES_DATABASE_NAME" "${POSTGRES_DATABASE_NAME}"
azd_env_set "UMAMI_CONTAINER_CPU" "${CONTAINER_CPU}"
azd_env_set "UMAMI_CONTAINER_MEMORY" "${CONTAINER_MEMORY}"
azd_env_set "UMAMI_MAX_REPLICAS" "${MAX_REPLICAS}"
persist_admin_users

SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
NORMALIZED_NAME="$(normalize_name "${NAME}")"
SHORT_NAME="$(printf '%s' "${NORMALIZED_NAME}" | cut -c1-18)"
SUBSCRIPTION_SUFFIX="$(printf '%s' "${SUBSCRIPTION_ID//-/}" | cut -c1-6)"
ADMIN_GROUP_DISPLAY_NAME="grp-${SHORT_NAME}-${SUBSCRIPTION_SUFFIX}-db-admins"
ADMIN_GROUP_MAIL_NICKNAME="$(printf '%s' "${ADMIN_GROUP_DISPLAY_NAME}" | tr -d '-' | cut -c1-64)"
ADMIN_GROUP_UNIQUE_NAME="$(printf 'grp%s%sdbadmins' "${SHORT_NAME//-/}" "${SUBSCRIPTION_SUFFIX}" | cut -c1-64)"
POSTGRES_ADMIN_PASSWORD="$(generate_password)"

GROUP_LOOKUP_URL="https://graph.microsoft.com/v1.0/groups(uniqueName='${ADMIN_GROUP_UNIQUE_NAME}')"

set +e
ADMIN_GROUP_OBJECT_ID="$(az rest --method get --url "${GROUP_LOOKUP_URL}" --query id -o tsv 2>/dev/null)"
LOOKUP_EXIT_CODE=$?
set -e

if [[ ${LOOKUP_EXIT_CODE} -ne 0 || -z "${ADMIN_GROUP_OBJECT_ID}" ]]; then
  ADMIN_GROUP_OBJECT_ID="$(
    az rest \
      --method post \
      --url "https://graph.microsoft.com/v1.0/groups" \
      --headers "Content-Type=application/json" \
      --body "{
        \"displayName\": \"${ADMIN_GROUP_DISPLAY_NAME}\",
        \"description\": \"Administrators for the Umami Analytics PostgreSQL flexible server.\",
        \"mailEnabled\": false,
        \"mailNickname\": \"${ADMIN_GROUP_MAIL_NICKNAME}\",
        \"securityEnabled\": true,
        \"uniqueName\": \"${ADMIN_GROUP_UNIQUE_NAME}\"
      }" \
      --query id \
      -o tsv
  )"
fi

for admin_user in "${ADMIN_USERS[@]}"; do
  USER_OBJECT_ID="$(az ad user show --id "${admin_user}" --query id -o tsv)"
  IS_MEMBER="$(az ad group member check --group "${ADMIN_GROUP_OBJECT_ID}" --member-id "${USER_OBJECT_ID}" --query value -o tsv)"

  if [[ "${IS_MEMBER}" != "true" ]]; then
    az ad group member add --group "${ADMIN_GROUP_OBJECT_ID}" --member-id "${USER_OBJECT_ID}" >/dev/null
  fi
done

az stack sub create \
  --name "${STACK_NAME}" \
  --location "${REGION}" \
  --template-file "${REPO_ROOT}/main.bicep" \
  --parameters @"${REPO_ROOT}/main.bicepparam" \
  --parameters name="${NAME}" \
  --parameters region="${REGION}" \
  --parameters adminGroupDisplayName="${ADMIN_GROUP_DISPLAY_NAME}" \
  --parameters adminGroupObjectId="${ADMIN_GROUP_OBJECT_ID}" \
  --parameters postgresAdminLogin="${POSTGRES_ADMIN_LOGIN}" \
  --parameters postgresAdminPassword="${POSTGRES_ADMIN_PASSWORD}" \
  --parameters postgresDatabaseName="${POSTGRES_DATABASE_NAME}" \
  --parameters umamiAppSecret="${UMAMI_APP_SECRET}" \
  --parameters containerImage="${CONTAINER_IMAGE}" \
  --parameters containerCpu="${CONTAINER_CPU}" \
  --parameters containerMemory="${CONTAINER_MEMORY}" \
  --parameters maxReplicas="${MAX_REPLICAS}" \
  --action-on-unmanage deleteResources \
  --deny-settings-mode none
