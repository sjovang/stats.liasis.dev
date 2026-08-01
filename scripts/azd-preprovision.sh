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
require_command openssl

normalize_name() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | tr '_' '-'
}

generate_password() {
  openssl rand -base64 48 | tr -d '\n' | cut -c1-48
}

azd_env_get() {
  local value
  value="$(azd env get-value "$1" --environment "${AZD_ENVIRONMENT}" 2>/dev/null)" || return 0
  echo "${value}"
}

azd_env_set() {
  azd env set "$1" "$2" --environment "${AZD_ENVIRONMENT}" >/dev/null
}

read_or_default() {
  local env_key="$1"
  local default_value="$2"
  local persisted_value

  persisted_value="$(azd_env_get "${env_key}")"

  if [[ -n "${persisted_value}" ]]; then
    echo "${persisted_value}"
  else
    echo "${default_value}"
  fi
}

trim_value() {
  printf '%s' "$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

dedupe_admin_users() {
  local seen=""
  local user
  local deduped=()

  for user in "$@"; do
    if [[ "${seen}" == *"|${user}|"* ]]; then
      continue
    fi

    seen="${seen}|${user}|"
    deduped+=("${user}")
  done

  printf '%s\n' "${deduped[@]}"
}

read_saved_admin_users() {
  local persisted_value
  persisted_value="$(azd_env_get "UMAMI_ADMIN_USERS")"
  persisted_value="${persisted_value//,/;}"

  local raw_entries=()
  local cleaned_entries=()
  local admin_user
  IFS=';' read -r -a raw_entries <<< "${persisted_value}"

  for admin_user in "${raw_entries[@]}"; do
    admin_user="$(echo "${admin_user}" | xargs)"
    if [[ -n "${admin_user}" ]]; then
      cleaned_entries+=("${admin_user}")
    fi
  done

  if [[ ${#cleaned_entries[@]} -eq 0 ]]; then
    return
  fi

  mapfile -t ADMIN_USERS < <(dedupe_admin_users "${cleaned_entries[@]}")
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

declare -a ADMIN_USERS=()
read_saved_admin_users

NAME="$(read_or_default "UMAMI_NAME" "umami-analytics")"
REGION="$(read_or_default "AZURE_LOCATION" "swedencentral")"
POSTGRES_ADMIN_LOGIN="$(read_or_default "UMAMI_POSTGRES_ADMIN_LOGIN" "umamiadmin")"
CONTAINER_IMAGE="$(read_or_default "UMAMI_CONTAINER_IMAGE" "ghcr.io/umami-software/umami:latest")"
POSTGRES_DATABASE_NAME="$(read_or_default "UMAMI_POSTGRES_DATABASE_NAME" "umami")"
CONTAINER_CPU="$(read_or_default "UMAMI_CONTAINER_CPU" "0.5")"
CONTAINER_MEMORY="$(read_or_default "UMAMI_CONTAINER_MEMORY" "1Gi")"
MAX_REPLICAS="$(trim_value "$(read_or_default "UMAMI_MAX_REPLICAS" "3")")"
POSTGRES_ADMIN_PASSWORD="$(trim_value "$(azd_env_get "POSTGRES_ADMIN_PASSWORD")")"
UMAMI_APP_SECRET="$(trim_value "$(azd_env_get "UMAMI_APP_SECRET")")"
UMAMI_ADMIN_USERNAME="$(trim_value "$(read_or_default "UMAMI_ADMIN_USERNAME" "admin")")"
UMAMI_ADMIN_PASSWORD="$(trim_value "$(azd_env_get "UMAMI_ADMIN_PASSWORD")")"

if [[ ! "${MAX_REPLICAS}" =~ ^[0-9]+$ ]]; then
  echo "UMAMI_MAX_REPLICAS must be a whole number, got '${MAX_REPLICAS}'." >&2
  exit 1
fi

if (( MAX_REPLICAS < 1 || MAX_REPLICAS > 10 )); then
  echo "UMAMI_MAX_REPLICAS must be between 1 and 10, got '${MAX_REPLICAS}'." >&2
  exit 1
fi

if [[ -z "${POSTGRES_ADMIN_PASSWORD}" ]]; then
  POSTGRES_ADMIN_PASSWORD="$(generate_password)"
fi

if [[ -z "${UMAMI_APP_SECRET}" ]]; then
  UMAMI_APP_SECRET="$(generate_password)"
fi

if [[ -z "${UMAMI_ADMIN_PASSWORD}" ]]; then
  UMAMI_ADMIN_PASSWORD="$(generate_password)"
fi

azd_env_set "UMAMI_NAME" "${NAME}"
azd_env_set "AZURE_LOCATION" "${REGION}"
azd_env_set "UMAMI_POSTGRES_ADMIN_LOGIN" "${POSTGRES_ADMIN_LOGIN}"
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
ADMIN_GROUP_MAIL_NICKNAME="$(printf '%s' "${ADMIN_GROUP_DISPLAY_NAME}" | tr -dc '[:alnum:]' | cut -c1-64)"

GROUP_LOOKUP_URL="https://graph.microsoft.com/v1.0/groups?\$filter=mailNickname%20eq%20'${ADMIN_GROUP_MAIL_NICKNAME}'"

set +e
ADMIN_GROUP_OBJECT_ID="$(az rest --method get --url "${GROUP_LOOKUP_URL}" --query 'value[0].id' -o tsv 2>/dev/null)"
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
        \"securityEnabled\": true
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

azd_env_set "ADMIN_GROUP_DISPLAY_NAME" "${ADMIN_GROUP_DISPLAY_NAME}"
azd_env_set "ADMIN_GROUP_OBJECT_ID" "${ADMIN_GROUP_OBJECT_ID}"
azd_env_set "POSTGRES_ADMIN_PASSWORD" "${POSTGRES_ADMIN_PASSWORD}"
azd_env_set "UMAMI_APP_SECRET" "${UMAMI_APP_SECRET}"
azd_env_set "UMAMI_ADMIN_USERNAME" "${UMAMI_ADMIN_USERNAME}"
azd_env_set "UMAMI_ADMIN_PASSWORD" "${UMAMI_ADMIN_PASSWORD}"

if [[ ${#ADMIN_USERS[@]} -eq 0 ]]; then
  echo "Warning: UMAMI_ADMIN_USERS is empty. The admin group has no members." >&2
fi

cat <<EOF
Prepared azd environment '${AZD_ENVIRONMENT}' for provisioning.

Infra inputs:
  UMAMI_NAME=${NAME}
  AZURE_LOCATION=${REGION}
  UMAMI_POSTGRES_ADMIN_LOGIN=${POSTGRES_ADMIN_LOGIN}
  UMAMI_POSTGRES_DATABASE_NAME=${POSTGRES_DATABASE_NAME}
  UMAMI_CONTAINER_IMAGE=${CONTAINER_IMAGE}
  UMAMI_CONTAINER_CPU=${CONTAINER_CPU}
  UMAMI_CONTAINER_MEMORY=${CONTAINER_MEMORY}
  UMAMI_MAX_REPLICAS=${MAX_REPLICAS}
  ADMIN_GROUP_DISPLAY_NAME=${ADMIN_GROUP_DISPLAY_NAME}
  ADMIN_GROUP_OBJECT_ID=${ADMIN_GROUP_OBJECT_ID}

Umami admin credentials (will be applied after deploy):
  UMAMI_ADMIN_USERNAME=${UMAMI_ADMIN_USERNAME}
  UMAMI_ADMIN_PASSWORD=${UMAMI_ADMIN_PASSWORD}
EOF
