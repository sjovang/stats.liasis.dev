# stats.liasis.dev

Deploy a self-hosted [Umami Analytics](https://umami.is/) service in Azure with a subscription-scope Bicep deployment stack.

## What the stack creates

- A dedicated resource group
- An Azure Container Apps managed environment
- A public Azure Container App for Umami
- An Azure Database for PostgreSQL Flexible Server and Umami database
- A Microsoft Entra ID security group for PostgreSQL administration
- One group membership per `adminUsers` UPN input
- A PostgreSQL Microsoft Entra administrator assignment for that group
- A Log Analytics workspace for Container Apps diagnostics

## Repository layout

- `main.bicep` - subscription-scope entrypoint that creates the resource group
- `modules/umami-platform.bicep` - resource-group resources for Umami
- `main.bicepparam` - sample parameter file with the requested defaults
- `scripts/deploy-stack.sh` - wrapper that creates or updates the Entra admin group, resolves `adminUsers`, and invokes `az stack sub create`
- `AGENTS.md` - AI-agent guidance for this repository

## Required inputs

| Parameter | Type | Default | Notes |
| --- | --- | --- | --- |
| `name` | string | `umami-analytics` | Used to derive CAF-aligned resource names. |
| `region` | string | `swedencentral` | Deployment region for all Azure resources. |
| `adminUsers` | array | `[]` | List of user principal names added to the Entra admin group. The wrapper resolves them before deployment. |
| `postgresAdminPassword` | secure string | none | Password for the PostgreSQL administrator account used by Umami. |
| `umamiAppSecret` | secure string | none | Random secret used by Umami for application encryption. |

Additional parameters are available for image, database name, CPU, memory, and replica settings. The Bicep template also takes `adminGroupDisplayName` and `adminGroupObjectId`, which are intended to be supplied by `scripts/deploy-stack.sh`.

## Prerequisites

1. Azure CLI with Bicep support
2. Permission to create subscription-scope deployments and resource groups
3. Microsoft Entra permissions for the signed-in Azure CLI user to:
   - create or update security groups
   - read users by UPN
   - add group members

The wrapper script performs the Entra group and membership operations before the Bicep stack deployment. This keeps the Azure infrastructure declarative while still letting `adminUsers` remain the user-facing deployment input.

## Deploy with Azure Deployment Stacks

Example:

```bash
./scripts/deploy-stack.sh \
  --postgres-admin-password '<strong-password>' \
  --umami-app-secret '<long-random-secret>'
```

Override the defaults and supply admin users when needed:

```bash
./scripts/deploy-stack.sh \
  --name umami-analytics \
  --region swedencentral \
  --admin-user 'alice@contoso.com' \
  --admin-user 'bob@contoso.com' \
  --postgres-admin-password '<strong-password>' \
  --umami-app-secret '<long-random-secret>'
```

## Current networking model

This first version keeps PostgreSQL public network access enabled and adds the `0.0.0.0` firewall rule that allows Azure services to connect. That keeps the initial Container Apps deployment simple, but it is a good candidate for a later hardening pass with private networking.
