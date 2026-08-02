#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SOURCE_AZD_ENV=""
TARGET_GITHUB_ENV=""
GITHUB_REPOSITORY=""

declare -A ENV_VALUES=()

readonly SECRET_KEYS=(
  "UMAMI_POSTGRES_ADMIN_PASSWORD"
  "UMAMI_APP_SECRET"
  "UMAMI_ADMIN_PASSWORD"
)

usage() {
  cat <<'EOF'
Usage:
  scripts/sync-azd-env-to-github-environment.sh [options]

Required options:
  --source-env VALUE          Local azd environment name (for .azure/<env>/.env)
  --target-environment VALUE  Destination GitHub environment name

Optional options:
  --repo VALUE                GitHub repository in owner/name format.
                              Default: inferred from git remote.origin.url
  --help                      Show this message.

This script reads values from .azure/<source-env>/.env and upserts the
deployment-consistency keys to a GitHub environment using gh:
  - Secrets:   UMAMI_POSTGRES_ADMIN_PASSWORD, UMAMI_APP_SECRET, UMAMI_ADMIN_PASSWORD
  - Variables: AZURE_LOCATION and all UMAMI_* keys except secret keys
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source-env)
      SOURCE_AZD_ENV="$2"
      shift 2
      ;;
    --target-environment)
      TARGET_GITHUB_ENV="$2"
      shift 2
      ;;
    --repo)
      GITHUB_REPOSITORY="$2"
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

infer_github_repository() {
  local remote_url

  remote_url="$(git -C "${REPO_ROOT}" config --get remote.origin.url 2>/dev/null || true)"

  if [[ -z "${remote_url}" ]]; then
    echo "Unable to infer the GitHub repository from remote.origin.url. Pass --repo owner/name." >&2
    exit 1
  fi

  case "${remote_url}" in
    git@github.com:*)
      remote_url="${remote_url#git@github.com:}"
      remote_url="${remote_url%.git}"
      ;;
    https://github.com/*)
      remote_url="${remote_url#https://github.com/}"
      remote_url="${remote_url%.git}"
      ;;
    *)
      echo "Unsupported remote.origin.url format: ${remote_url}. Pass --repo owner/name." >&2
      exit 1
      ;;
  esac

  echo "${remote_url}"
}

trim_value() {
  printf '%s' "$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

strip_wrapping_quotes() {
  local value="$1"

  if [[ "${value}" == \"*\" && "${value}" == *\" ]]; then
    value="${value:1:${#value}-2}"
  elif [[ "${value}" == \'*\' && "${value}" == *\' ]]; then
    value="${value:1:${#value}-2}"
  fi

  printf '%s' "${value}"
}

load_env_file() {
  local env_file="$1"
  local line
  local key
  local value

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="$(trim_value "${line}")"

    if [[ -z "${line}" || "${line}" == \#* ]]; then
      continue
    fi

    if [[ "${line}" != *=* ]]; then
      continue
    fi

    key="${line%%=*}"
    value="${line#*=}"
    key="$(trim_value "${key}")"
    value="$(trim_value "${value}")"
    value="$(strip_wrapping_quotes "${value}")"

    if [[ -n "${key}" ]]; then
      ENV_VALUES["${key}"]="${value}"
    fi
  done < "${env_file}"
}

resolve_secret_value() {
  local key="$1"

  if [[ "${key}" == "UMAMI_POSTGRES_ADMIN_PASSWORD" ]]; then
    local explicit_value="${ENV_VALUES[UMAMI_POSTGRES_ADMIN_PASSWORD]:-}"
    if [[ -n "${explicit_value}" ]]; then
      printf '%s' "${explicit_value}"
      return
    fi

    printf '%s' "${ENV_VALUES[POSTGRES_ADMIN_PASSWORD]:-}"
    return
  fi

  printf '%s' "${ENV_VALUES[${key}]:-}"
}

require_value() {
  local key="$1"
  local value
  value="$(resolve_secret_value "${key}")"

  if [[ -z "${value}" ]]; then
    echo "Missing required key '${key}' in .azure/${SOURCE_AZD_ENV}/.env." >&2
    exit 1
  fi
}

ensure_github_environment() {
  local repo="$1"
  local environment="$2"

  gh api \
    --method PUT \
    "repos/${repo}/environments/${environment}" \
    >/dev/null
}

upsert_environment_secrets() {
  local repo="$1"
  local environment="$2"
  local key
  local value

  for key in "${SECRET_KEYS[@]}"; do
    value="$(resolve_secret_value "${key}")"
    if [[ -z "${value}" ]]; then
      continue
    fi

    gh secret set "${key}" \
      --repo "${repo}" \
      --env "${environment}" \
      --body "${value}" \
      >/dev/null
  done
}

upsert_environment_variables() {
  local repo="$1"
  local environment="$2"
  local key
  local value

  for key in "${!ENV_VALUES[@]}"; do
    if [[ "${key}" != "AZURE_LOCATION" && "${key}" != UMAMI_* ]]; then
      continue
    fi

    case "${key}" in
      POSTGRES_ADMIN_PASSWORD|UMAMI_APP_SECRET|UMAMI_ADMIN_PASSWORD)
        continue
        ;;
    esac

    value="${ENV_VALUES[${key}]:-}"
    if [[ -z "${value}" ]]; then
      continue
    fi

    gh variable set "${key}" \
      --repo "${repo}" \
      --env "${environment}" \
      --body "${value}" \
      >/dev/null
  done
}

if [[ -z "${SOURCE_AZD_ENV}" || -z "${TARGET_GITHUB_ENV}" ]]; then
  echo "--source-env and --target-environment are required." >&2
  usage >&2
  exit 1
fi

require_command gh
require_command git

if [[ -z "${GITHUB_REPOSITORY}" ]]; then
  GITHUB_REPOSITORY="$(infer_github_repository)"
fi

ENV_FILE="${REPO_ROOT}/.azure/${SOURCE_AZD_ENV}/.env"
if [[ ! -f "${ENV_FILE}" ]]; then
  echo "Local azd environment file not found: ${ENV_FILE}" >&2
  exit 1
fi

load_env_file "${ENV_FILE}"

for key in "${SECRET_KEYS[@]}"; do
  require_value "${key}"
done

require_value "UMAMI_NAME"
require_value "AZURE_LOCATION"

ensure_github_environment "${GITHUB_REPOSITORY}" "${TARGET_GITHUB_ENV}"
upsert_environment_secrets "${GITHUB_REPOSITORY}" "${TARGET_GITHUB_ENV}"
upsert_environment_variables "${GITHUB_REPOSITORY}" "${TARGET_GITHUB_ENV}"

echo "Synced .azure/${SOURCE_AZD_ENV}/.env to GitHub environment '${TARGET_GITHUB_ENV}' in ${GITHUB_REPOSITORY}."
