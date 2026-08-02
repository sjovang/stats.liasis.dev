#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

IDENTITY_RESOURCE_GROUP="rg-github-identities"
IDENTITY_LOCATION="swedencentral"
IDENTITY_NAME=""
GITHUB_REPOSITORY=""
GITHUB_BRANCH="main"
GITHUB_ENVIRONMENT="prod"
ROLE_SCOPE=""
CONFIGURE_GITHUB=false
CONFIGURE_DEPLOYMENT_SECRETS=false

readonly GRAPH_APP_ID="00000003-0000-0000-c000-000000000000"
readonly GRAPH_GROUP_READWRITE_ALL_APP_ROLE_ID="62a82d76-70ea-41e2-9197-370581804d09"
readonly GRAPH_USER_READ_ALL_APP_ROLE_ID="df021288-bdef-4463-88db-98f22de89214"
readonly GITHUB_OIDC_ISSUER="https://token.actions.githubusercontent.com"
readonly GITHUB_OIDC_AUDIENCE="api://AzureADTokenExchange"

usage() {
  cat <<'EOF'
Usage:
  scripts/bootstrap-github-identity.sh [options]

Options:
  --resource-group VALUE          Resource group that will hold the user-assigned managed identity.
                                  Default: rg-github-identities
  --location VALUE                Azure region for the managed identity resource.
                                  Default: swedencentral
  --identity-name VALUE           User-assigned managed identity name.
                                  Default: gha-<repo-name>-deploy
  --repo VALUE                    GitHub repository in owner/name format.
                                  Default: inferred from git remote.origin.url
  --branch VALUE                  Git branch allowed to deploy automatically.
                                  Default: main
  --environment VALUE             GitHub environment allowed for manual workflow_dispatch runs.
                                  Default: prod
  --scope VALUE                   Azure scope for role assignments.
                                  Default: current subscription
  --configure-github              Write AZURE_CLIENT_ID, AZURE_TENANT_ID, and AZURE_SUBSCRIPTION_ID
                                  to GitHub repository secrets with gh.
  --configure-deployment-secrets  Ensure GitHub environment secrets UMAMI_POSTGRES_ADMIN_PASSWORD
                                  and UMAMI_APP_SECRET exist for the selected environment.
  --help                          Show this message.

This script bootstraps the Azure-side identity used by .github/workflows/deploy.yml.
It creates or reuses a user-assigned managed identity, grants the Azure roles required
for subscription-scope deployments, assigns the Microsoft Graph application permissions
used by azd provisioning and scripts/azd-preprovision.sh, and configures federated credentials for both:

  - push events on the selected branch
  - workflow_dispatch runs bound to the selected GitHub environment
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --resource-group)
      IDENTITY_RESOURCE_GROUP="$2"
      shift 2
      ;;
    --location)
      IDENTITY_LOCATION="$2"
      shift 2
      ;;
    --identity-name)
      IDENTITY_NAME="$2"
      shift 2
      ;;
    --repo)
      GITHUB_REPOSITORY="$2"
      shift 2
      ;;
    --branch)
      GITHUB_BRANCH="$2"
      shift 2
      ;;
    --environment)
      GITHUB_ENVIRONMENT="$2"
      shift 2
      ;;
    --scope)
      ROLE_SCOPE="$2"
      shift 2
      ;;
    --configure-github)
      CONFIGURE_GITHUB=true
      shift
      ;;
    --configure-deployment-secrets)
      CONFIGURE_DEPLOYMENT_SECRETS=true
      shift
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

retry() {
  local attempts="$1"
  local sleep_seconds="$2"
  shift 2

  local attempt=1
  while true; do
    if "$@"; then
      return 0
    fi

    if [[ "${attempt}" -ge "${attempts}" ]]; then
      return 1
    fi

    sleep "${sleep_seconds}"
    attempt=$((attempt + 1))
  done
}

ensure_role_assignment() {
  local assignee_object_id="$1"
  local role_name="$2"
  local scope="$3"
  local existing_count

  existing_count="$(
    az role assignment list \
      --assignee-object-id "${assignee_object_id}" \
      --scope "${scope}" \
      --query "[?roleDefinitionName=='${role_name}'] | length(@)" \
      -o tsv
  )"

  if [[ "${existing_count}" == "0" ]]; then
    az role assignment create \
      --assignee-object-id "${assignee_object_id}" \
      --assignee-principal-type ServicePrincipal \
      --role "${role_name}" \
      --scope "${scope}" \
      >/dev/null
  fi
}

ensure_graph_app_role_assignment() {
  local principal_object_id="$1"
  local resource_object_id="$2"
  local app_role_id="$3"
  local existing_count

  existing_count="$(
    az rest \
      --method get \
      --url "https://graph.microsoft.com/v1.0/servicePrincipals/${principal_object_id}/appRoleAssignments" \
      --query "value[?resourceId=='${resource_object_id}' && appRoleId=='${app_role_id}'] | length(@)" \
      -o tsv
  )"

  if [[ "${existing_count}" == "0" ]]; then
    az rest \
      --method post \
      --url "https://graph.microsoft.com/v1.0/servicePrincipals/${principal_object_id}/appRoleAssignments" \
      --headers "Content-Type=application/json" \
      --body "{
        \"principalId\": \"${principal_object_id}\",
        \"resourceId\": \"${resource_object_id}\",
        \"appRoleId\": \"${app_role_id}\"
      }" \
      >/dev/null
  fi
}

ensure_federated_credential() {
  local credential_name="$1"
  local subject="$2"

  if az identity federated-credential show \
    --identity-name "${IDENTITY_NAME}" \
    --resource-group "${IDENTITY_RESOURCE_GROUP}" \
    --name "${credential_name}" \
    >/dev/null 2>&1; then
    az identity federated-credential update \
      --identity-name "${IDENTITY_NAME}" \
      --resource-group "${IDENTITY_RESOURCE_GROUP}" \
      --name "${credential_name}" \
      --issuer "${GITHUB_OIDC_ISSUER}" \
      --subject "${subject}" \
      --audiences "${GITHUB_OIDC_AUDIENCE}" \
      >/dev/null
  else
    az identity federated-credential create \
      --identity-name "${IDENTITY_NAME}" \
      --resource-group "${IDENTITY_RESOURCE_GROUP}" \
      --name "${credential_name}" \
      --issuer "${GITHUB_OIDC_ISSUER}" \
      --subject "${subject}" \
      --audiences "${GITHUB_OIDC_AUDIENCE}" \
      >/dev/null
  fi
}

configure_github_secrets() {
  local repo="$1"
  local client_id="$2"
  local tenant_id="$3"
  local subscription_id="$4"

  gh secret set AZURE_CLIENT_ID --repo "${repo}" --body "${client_id}" >/dev/null
  gh secret set AZURE_TENANT_ID --repo "${repo}" --body "${tenant_id}" >/dev/null
  gh secret set AZURE_SUBSCRIPTION_ID --repo "${repo}" --body "${subscription_id}" >/dev/null
}

generate_secret() {
  openssl rand -base64 48 | tr -d '\n' | cut -c1-48
}

ensure_environment_secret() {
  local repo="$1"
  local environment="$2"
  local secret_name="$3"
  local existing_count

  existing_count="$(
    gh secret list \
      --repo "${repo}" \
      --env "${environment}" \
      --json name \
      --jq "[.[] | select(.name == \"${secret_name}\")] | length"
  )"

  if [[ "${existing_count}" != "0" ]]; then
    return
  fi

  gh secret set "${secret_name}" \
    --repo "${repo}" \
    --env "${environment}" \
    --body "$(generate_secret)" \
    >/dev/null
}

configure_deployment_secrets() {
  local repo="$1"
  local environment="$2"

  ensure_environment_secret "${repo}" "${environment}" "UMAMI_POSTGRES_ADMIN_PASSWORD"
  ensure_environment_secret "${repo}" "${environment}" "UMAMI_APP_SECRET"
}

require_command az
require_command git
require_command gh

if [[ "${CONFIGURE_DEPLOYMENT_SECRETS}" == "true" ]]; then
  require_command openssl
fi

if [[ -z "${GITHUB_REPOSITORY}" ]]; then
  GITHUB_REPOSITORY="$(infer_github_repository)"
fi

REPO_NAME="${GITHUB_REPOSITORY##*/}"
REPO_NAME_SLUG="${REPO_NAME//./-}"
if [[ -z "${IDENTITY_NAME}" ]]; then
  IDENTITY_NAME="gha-${REPO_NAME_SLUG}-deploy"
fi

# GitHub includes numeric owner and repo IDs in OIDC subject claims to prevent
# repo-transfer spoofing. Fetch both so federated credential subjects match exactly.
GITHUB_REPO_JSON="$(gh api /repos/"${GITHUB_REPOSITORY}" --jq '{owner_id: .owner.id, repo_id: .id}')"
GITHUB_OWNER_ID="$(echo "${GITHUB_REPO_JSON}" | grep -o '"owner_id":[0-9]*' | grep -o '[0-9]*')"
GITHUB_REPO_ID="$(echo "${GITHUB_REPO_JSON}" | grep -o '"repo_id":[0-9]*' | grep -o '[0-9]*')"
GITHUB_OWNER="${GITHUB_REPOSITORY%/*}"
GITHUB_OIDC_REPO="repo:${GITHUB_OWNER}@${GITHUB_OWNER_ID}/${REPO_NAME}@${GITHUB_REPO_ID}"

SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"

if [[ -z "${ROLE_SCOPE}" ]]; then
  ROLE_SCOPE="/subscriptions/${SUBSCRIPTION_ID}"
fi

az group create \
  --name "${IDENTITY_RESOURCE_GROUP}" \
  --location "${IDENTITY_LOCATION}" \
  >/dev/null

if az identity show --name "${IDENTITY_NAME}" --resource-group "${IDENTITY_RESOURCE_GROUP}" >/dev/null 2>&1; then
  az identity show --name "${IDENTITY_NAME}" --resource-group "${IDENTITY_RESOURCE_GROUP}" >/dev/null
else
  az identity create \
    --name "${IDENTITY_NAME}" \
    --resource-group "${IDENTITY_RESOURCE_GROUP}" \
    --location "${IDENTITY_LOCATION}" \
    >/dev/null
fi

IDENTITY_CLIENT_ID="$(az identity show --name "${IDENTITY_NAME}" --resource-group "${IDENTITY_RESOURCE_GROUP}" --query clientId -o tsv)"
IDENTITY_PRINCIPAL_ID="$(az identity show --name "${IDENTITY_NAME}" --resource-group "${IDENTITY_RESOURCE_GROUP}" --query principalId -o tsv)"
IDENTITY_RESOURCE_ID="$(az identity show --name "${IDENTITY_NAME}" --resource-group "${IDENTITY_RESOURCE_GROUP}" --query id -o tsv)"

retry 12 10 az ad sp show --id "${IDENTITY_CLIENT_ID}" >/dev/null

ensure_role_assignment "${IDENTITY_PRINCIPAL_ID}" "Contributor" "${ROLE_SCOPE}"
ensure_role_assignment "${IDENTITY_PRINCIPAL_ID}" "User Access Administrator" "${ROLE_SCOPE}"

GRAPH_SERVICE_PRINCIPAL_OBJECT_ID="$(az ad sp show --id "${GRAPH_APP_ID}" --query id -o tsv)"

ensure_graph_app_role_assignment "${IDENTITY_PRINCIPAL_ID}" "${GRAPH_SERVICE_PRINCIPAL_OBJECT_ID}" "${GRAPH_GROUP_READWRITE_ALL_APP_ROLE_ID}"
ensure_graph_app_role_assignment "${IDENTITY_PRINCIPAL_ID}" "${GRAPH_SERVICE_PRINCIPAL_OBJECT_ID}" "${GRAPH_USER_READ_ALL_APP_ROLE_ID}"

BRANCH_SLUG="${GITHUB_BRANCH//[^a-zA-Z0-9]/-}"
ENVIRONMENT_SLUG="${GITHUB_ENVIRONMENT//[^a-zA-Z0-9]/-}"
BRANCH_CREDENTIAL_NAME="github-${REPO_NAME_SLUG}-${BRANCH_SLUG}"
ENVIRONMENT_CREDENTIAL_NAME="github-${REPO_NAME_SLUG}-${ENVIRONMENT_SLUG}"

ensure_federated_credential "${BRANCH_CREDENTIAL_NAME}" "${GITHUB_OIDC_REPO}:ref:refs/heads/${GITHUB_BRANCH}"
ensure_federated_credential "${ENVIRONMENT_CREDENTIAL_NAME}" "${GITHUB_OIDC_REPO}:environment:${GITHUB_ENVIRONMENT}"

if [[ "${CONFIGURE_GITHUB}" == "true" ]]; then
  configure_github_secrets "${GITHUB_REPOSITORY}" "${IDENTITY_CLIENT_ID}" "${TENANT_ID}" "${SUBSCRIPTION_ID}"
fi

if [[ "${CONFIGURE_DEPLOYMENT_SECRETS}" == "true" ]]; then
  configure_deployment_secrets "${GITHUB_REPOSITORY}" "${GITHUB_ENVIRONMENT}"
fi

cat <<EOF
Bootstrap complete.

Managed identity:
  Name: ${IDENTITY_NAME}
  Resource group: ${IDENTITY_RESOURCE_GROUP}
  Resource ID: ${IDENTITY_RESOURCE_ID}
  Client ID: ${IDENTITY_CLIENT_ID}
  Principal ID: ${IDENTITY_PRINCIPAL_ID}

GitHub OIDC trust:
  Branch subject: ${GITHUB_OIDC_REPO}:ref:refs/heads/${GITHUB_BRANCH}
  Environment subject: ${GITHUB_OIDC_REPO}:environment:${GITHUB_ENVIRONMENT}

GitHub secrets to configure:
  AZURE_CLIENT_ID=${IDENTITY_CLIENT_ID}
  AZURE_TENANT_ID=${TENANT_ID}
  AZURE_SUBSCRIPTION_ID=${SUBSCRIPTION_ID}
  UMAMI_POSTGRES_ADMIN_PASSWORD=<environment secret:${GITHUB_ENVIRONMENT}>
  UMAMI_APP_SECRET=<environment secret:${GITHUB_ENVIRONMENT}>

Azure role assignment scope:
  ${ROLE_SCOPE}

Microsoft Graph application permissions assigned:
  Group.ReadWrite.All
  User.Read.All
EOF
