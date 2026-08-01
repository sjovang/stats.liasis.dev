#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

NAME="umami-analytics"
REGION="swedencentral"
STACK_NAME="umami-analytics"
POSTGRES_ADMIN_LOGIN="umamiadmin"
POSTGRES_ADMIN_PASSWORD=""
UMAMI_APP_SECRET=""
CONTAINER_IMAGE="ghcr.io/umami-software/umami:latest"
POSTGRES_DATABASE_NAME="umami"
CONTAINER_CPU="0.5"
CONTAINER_MEMORY="1Gi"
MAX_REPLICAS="3"
declare -a ADMIN_USERS=()

usage() {
  cat <<'EOF'
Usage:
  scripts/deploy-stack.sh [options]

Options:
  --name VALUE                    Base workload name. Default: umami-analytics
  --region VALUE                  Azure region. Default: swedencentral
  --stack-name VALUE              Deployment stack name. Default: umami-analytics
  --admin-user VALUE              User principal name to add to the Entra admin group. Repeat for multiple users.
  --postgres-admin-login VALUE    PostgreSQL administrator login. Default: umamiadmin
  --postgres-admin-password VALUE PostgreSQL administrator password. Required.
  --umami-app-secret VALUE        Umami APP_SECRET value. Required.
  --container-image VALUE         Umami container image. Default: ghcr.io/umami-software/umami:latest
  --postgres-database VALUE       Database name. Default: umami
  --container-cpu VALUE           Container Apps CPU allocation. Default: 0.5
  --container-memory VALUE        Container Apps memory allocation. Default: 1Gi
  --max-replicas VALUE            Maximum container replicas. Default: 3
  --help                          Show this message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      NAME="$2"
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
    --postgres-admin-password)
      POSTGRES_ADMIN_PASSWORD="$2"
      shift 2
      ;;
    --umami-app-secret)
      UMAMI_APP_SECRET="$2"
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

if [[ -z "${POSTGRES_ADMIN_PASSWORD}" ]]; then
  echo "--postgres-admin-password is required." >&2
  exit 1
fi

if [[ -z "${UMAMI_APP_SECRET}" ]]; then
  echo "--umami-app-secret is required." >&2
  exit 1
fi

normalize_name() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | tr '_' '-'
}

json_array_from_admin_users() {
  if [[ ${#ADMIN_USERS[@]} -eq 0 ]]; then
    echo "[]"
    return
  fi

  local json="["
  local index
  for index in "${!ADMIN_USERS[@]}"; do
    if [[ "${index}" -gt 0 ]]; then
      json+=","
    fi
    json+="\"${ADMIN_USERS[$index]}\""
  done
  json+="]"
  echo "${json}"
}

SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
NORMALIZED_NAME="$(normalize_name "${NAME}")"
SHORT_NAME="$(printf '%s' "${NORMALIZED_NAME}" | cut -c1-18)"
SUBSCRIPTION_SUFFIX="$(printf '%s' "${SUBSCRIPTION_ID//-/}" | cut -c1-6)"
ADMIN_GROUP_DISPLAY_NAME="grp-${SHORT_NAME}-${SUBSCRIPTION_SUFFIX}-db-admins"
ADMIN_GROUP_MAIL_NICKNAME="$(printf '%s' "${ADMIN_GROUP_DISPLAY_NAME}" | tr -d '-' | cut -c1-64)"
ADMIN_GROUP_UNIQUE_NAME="$(printf 'grp%s%sdbadmins' "${SHORT_NAME//-/}" "${SUBSCRIPTION_SUFFIX}" | cut -c1-64)"
ADMIN_USERS_JSON="$(json_array_from_admin_users)"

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
  --parameters adminUsers="${ADMIN_USERS_JSON}" \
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
