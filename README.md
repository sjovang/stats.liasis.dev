# stats.liasis.dev

Deploy a self-hosted [Umami Analytics](https://umami.is/) service in Azure with subscription-scope Bicep infrastructure provisioned through `azd provision`.

## What the deployment creates

- A dedicated resource group
- An Azure Container Apps managed environment
- A public Azure Container App for Umami
- An Azure Database for PostgreSQL Flexible Server and Umami database
- An Azure Key Vault for deployment-generated secrets
- A Microsoft Entra ID security group for PostgreSQL administration
- One group membership per `adminUsers` UPN input
- A PostgreSQL Microsoft Entra administrator assignment for that group
- A Log Analytics workspace for Container Apps diagnostics

## Repository layout

- `main.bicep` - subscription-scope entrypoint that creates the resource group
- `modules/umami-platform.bicep` - resource-group resources for Umami
- `main.bicepparam` - Bicep parameter file that reads all values from azd environment variables
- `azure.yaml` - azd project configuration, infra path/module wiring, and hook registration
- `.github/compose.yaml` - Umami image reference used by the GitHub deployment and tracked by Dependabot
- `scripts/azd-preprovision.sh` - hook that creates or updates the Entra admin group, resolves `adminUsers`, generates secrets, and prepares azd environment values before provisioning
- `scripts/azd-postprovision.sh` - hook that waits for Umami to be healthy and rotates the default admin credentials via the API
- `scripts/bootstrap-github-identity.sh` - one-time bootstrap for the GitHub Actions managed identity, OIDC trust, and required permissions
- `scripts/sync-azd-env-to-github-environment.sh` - sync deployment values from a local azd `.env` file into a GitHub environment
- `scripts/import-umami-cloud.py` - transforms a `cloud.umami.is` export into self-hosted Umami import files and can load them into PostgreSQL with `psql`
- `AGENTS.md` - AI-agent guidance for this repository

## Required inputs

### User-configurable

Set any of these with `azd env set <KEY> <value> --environment <env>` before running `azd provision`.

| `azd env` key | Bicep param | Required | Default | Notes |
| --- | --- | --- | --- | --- |
| `UMAMI_NAME` | `name` | No | `umami-analytics` | Base workload name used to derive all resource names. 2–24 characters. |
| `AZURE_LOCATION` | `region` | No | `swedencentral` | Azure region for all resources. |
| `UMAMI_ADMIN_USERS` | — | No | _(empty)_ | Comma- or semicolon-separated UPNs. The preprovision hook adds each user to the Entra database admin group. |
| `UMAMI_ADMIN_USERNAME` | `umamiAdminUsername` | No | `admin` | Umami UI login username. |
| `UMAMI_ADMIN_PASSWORD` | `umamiAdminPassword` | No | _(auto-generated)_ | Umami UI login password. Auto-generated on first run and stored in Key Vault. Set explicitly to keep it stable in CI. |
| `POSTGRES_ADMIN_PASSWORD` | `postgresAdminPassword` | No | _(auto-generated)_ | PostgreSQL flexible server admin password. Auto-generated on first run. Set explicitly in CI to prevent regeneration. |
| `UMAMI_APP_SECRET` | `umamiAppSecret` | No | _(auto-generated)_ | Umami JWT signing secret. Auto-generated on first run. Set explicitly in CI to keep sessions valid across deployments. |
| `UMAMI_POSTGRES_ADMIN_LOGIN` | `postgresAdminLogin` | No | `umamiadmin` | PostgreSQL admin login name. 1–63 characters. |
| `UMAMI_POSTGRES_DATABASE_NAME` | `postgresDatabaseName` | No | `umami` | Umami database name. 1–63 characters. |
| `UMAMI_CONTAINER_IMAGE` | `containerImage` | No | `ghcr.io/umami-software/umami:latest` | Container image reference for local provisioning. GitHub Actions uses its own pinned image. |
| `UMAMI_CONTAINER_CPU` | `containerCpu` | No | `0.5` | Container Apps CPU allocation. Fractional values are supported (e.g. `0.5`, `1.0`). |
| `UMAMI_CONTAINER_MEMORY` | `containerMemory` | No | `1Gi` | Container Apps memory allocation (e.g. `1Gi`, `2Gi`). |
| `UMAMI_MAX_REPLICAS` | `maxReplicas` | No | `3` | Maximum container replicas. Integer between 1 and 10. |
| `UMAMI_CUSTOM_DOMAIN` | `customDomain` | No | _(empty)_ | Custom domain to serve Umami on (e.g. `stats.example.com`). See [Custom domain](#custom-domain) below. |

### Hook-managed

These are set automatically by the preprovision hook and passed into Bicep. They are persisted in the azd environment for subsequent runs and do not need to be set manually.

| `azd env` key | Bicep param | Notes |
| --- | --- | --- |
| `ADMIN_GROUP_DISPLAY_NAME` | `adminGroupDisplayName` | Display name of the Entra security group created or reused for PostgreSQL administration. |
| `ADMIN_GROUP_OBJECT_ID` | `adminGroupObjectId` | Object ID of the same group. Used to assign the Entra administrator role on the PostgreSQL server and Key Vault Secrets Officer access. |

For local runs, auto-generated secrets are written once and reused on subsequent provisioning runs from the same azd environment. In GitHub Actions, set `UMAMI_ADMIN_PASSWORD`, `POSTGRES_ADMIN_PASSWORD`, and `UMAMI_APP_SECRET` as **GitHub environment secrets** so they remain stable across runs.

## Prerequisites

1. Azure CLI with Bicep support
2. Azure Developer CLI (`azd`)
3. Permission to create subscription-scope deployments and resource groups
4. Microsoft Entra permissions for the signed-in Azure CLI user to:
   - create or update security groups
   - read users by UPN
   - add group members

`azd` is both the local configuration layer and the provisioning entrypoint. Most inputs are persisted in the selected `azd` environment so subsequent runs stay short and clean. The preprovision hook performs Entra group and membership operations, generates strong random secrets for PostgreSQL and Umami, and passes resulting values into Bicep provisioning. The Entra admin group is granted Key Vault access through Azure RBAC.

## Deploy with `azd provision`

Example:

```bash
azd env new dev
azd provision --environment dev
```

Override the defaults and seed admin users when needed:

```bash
azd env set UMAMI_NAME umami-analytics --environment dev
azd env set AZURE_LOCATION swedencentral --environment dev
azd env set UMAMI_ADMIN_USERS 'alice@contoso.com,bob@contoso.com' --environment dev
azd env set UMAMI_CONTAINER_MEMORY '1Gi' --environment dev
azd provision --environment dev
```

After the first run, chosen values are stored in `.azure/<environment>/.env` and reused by later executions. Update values with `azd env set ...` and run `azd provision` again.

## Retrieving the Umami admin password

The postprovision hook rotates the default Umami credentials and stores the result in Key Vault. To retrieve them after a deployment:

```bash
KV=$(az keyvault list --resource-group <resource-group> --query '[0].name' -o tsv)
az keyvault secret show --vault-name "$KV" --name umami-admin-username --query value -o tsv
az keyvault secret show --vault-name "$KV" --name umami-admin-password --query value -o tsv
```

The resource group name is printed in the `azd provision` output, or you can look it up with `az group list --query "[?starts_with(name,'rg-')].name" -o tsv`.

To use a specific password instead of the auto-generated one, set it before provisioning:

```bash
azd env set UMAMI_ADMIN_USERNAME yourname
azd env set UMAMI_ADMIN_PASSWORD yourpassword
azd provision --environment dev
```

## Importing historical data from Umami Cloud

This repo includes a repository-owned importer for `cloud.umami.is` exports:

- input can be either the original export zip or an extracted export directory
- `website_event.csv` is used as the source of truth for `website_event` and reconstructed `session` rows
- `session_data.csv` and `event_data.csv` are imported when they contain rows
- output timestamps can optionally be rewritten into a target IANA timezone
- PostgreSQL import mode uses `psql \copy` with explicit column lists, so it does not depend on physical table column order

### Import prerequisites

1. Python 3.9+
2. `psql` available on your machine
3. A destination Umami `website_id`
4. A PostgreSQL connection string for the deployed Umami database
5. If importing from your laptop to Azure Database for PostgreSQL, either:
   - allow your public IPv4 address in the PostgreSQL firewall first, or
   - pass the optional firewall arguments shown below so the script can create the rule for you

To find the destination `website_id` in self-hosted Umami:

1. Open the website in Umami.
2. Open **Settings** or **Edit** for that website.
3. Copy the **Website ID** value.

If you prefer the API and already have a login session or bearer token, you can also list websites and IDs from `/api/websites`.

For Azure Database for PostgreSQL, the connection string should include `sslmode=require`, for example:

```text
postgresql://<user>:<password>@<server>.postgres.database.azure.com:5432/umami?sslmode=require
```

If your local machine is not already allowed by the Azure PostgreSQL firewall, you can have the script create that rule before importing. For that, you need:

- the PostgreSQL **resource group**
- the PostgreSQL **server name**
- your current **public IPv4 address**

### Run the importer

Generate the CSV files and import them in one step:

```bash
python3 ./scripts/import-umami-cloud.py \
  --input ~/Downloads/<umami-export>.zip \
  --website-id 00000000-0000-0000-0000-000000000000 \
  --output-dir ~/umami-import-output \
  --database-url 'postgresql://<user>:<password>@<server>.postgres.database.azure.com:5432/umami?sslmode=require' \
  --import-to-db
```

If you only want to generate the files first, omit `--import-to-db`.

To rerun an import for the same destination website with corrected settings (for example the wrong `--shift-timezone`), add `--replace-website-data` with `--import-to-db`:

```bash
python3 ./scripts/import-umami-cloud.py \
  --input ~/Downloads/<umami-export>.zip \
  --website-id 00000000-0000-0000-0000-000000000000 \
  --database-url 'postgresql://<user>:<password>@<server>.postgres.database.azure.com:5432/umami?sslmode=require' \
  --shift-timezone Europe/Oslo \
  --import-to-db \
  --replace-website-data
```

If you want the script to add your current public IPv4 address to the Azure PostgreSQL firewall before importing, add:

```bash
python3 ./scripts/import-umami-cloud.py \
  --input ~/Downloads/<umami-export>.zip \
  --website-id 00000000-0000-0000-0000-000000000000 \
  --database-url 'postgresql://<user>:<password>@<server>.postgres.database.azure.com:5432/umami?sslmode=require' \
  --import-to-db \
  --azure-postgres-resource-group rg-umami-analytics-xxxxxx \
  --azure-postgres-server psqlfs-umami-analytics-xxxxxx \
  --azure-firewall-client-ip 203.0.113.10
```

Optional:

- `--azure-firewall-rule-name` lets you override the default rule name `umami-import-client`

The script does not try to discover your public IP automatically. Pass the IPv4 address you want Azure to allow.

### How `--shift-timezone` works

`cloud.umami.is` exports do not include an explicit timezone name in the CSV data. In practice, many exports can be imported as-is, while some users have seen exports whose timestamps appear offset and need correction.

The importer behaves like this:

- without `--shift-timezone`, it preserves the exported wall-clock time and just normalizes the output format to `YYYY-MM-DD HH:MM:SS`
- with `--shift-timezone <zone>`, it interprets the export timestamp as UTC and rewrites it into the timezone you provide

Examples:

```bash
# Keep the export time as-is, only normalize formatting.
python3 ./scripts/import-umami-cloud.py ...

# Write output in UTC.
python3 ./scripts/import-umami-cloud.py ... --shift-timezone Etc/UTC

# Write output in Oslo local time (CET/CEST, DST-aware).
python3 ./scripts/import-umami-cloud.py ... --shift-timezone Europe/Oslo

# Apply the correction reported for some Umami Cloud exports.
python3 ./scripts/import-umami-cloud.py ... --shift-timezone America/New_York
```

If your goal is "GMT+2 for Oslo", prefer `Europe/Oslo` over a fixed GMT offset. `Europe/Oslo` follows daylight saving time correctly, so it is UTC+1 in winter and UTC+2 in summer.

If your export came from an Umami Cloud environment affected by the timestamp shift described in the migration notes, use:

```bash
--shift-timezone America/New_York
```

### Generated files

The script writes these files into `--output-dir`:

- `session_import.csv`
- `website_event_import.csv`
- `session_data_import.csv`
- `event_data_import.csv`
- `event_data_unmatched.csv` only when some `event_data` rows could not be mapped back to a unique website event

### Import behavior and safety notes

- Import mode loads `session`, `website_event`, `session_data`, and `event_data` in dependency order inside a single transaction.
- By default, the script does **not** delete or overwrite existing data for the target website.
- Use `--replace-website-data` (together with `--import-to-db`) to delete existing rows for that `website_id` and re-import in one transaction.
- Review `event_data_unmatched.csv` before retrying if the script reports unmatched custom-event rows.

## Deploy with GitHub Actions

The repository can also deploy through `.github/workflows/deploy.yml`.

### Triggers

Run the workflow manually via `workflow_dispatch`.

### Manual inputs

The manual workflow keeps the prompt surface small and only asks for:

- `environment`
- `name`
- `region`
- `admin_users` as a comma-separated list of UPNs

Everything else continues to use defaults or generated values.

### Required GitHub configuration

Run the one-time bootstrap first:

```bash
./scripts/bootstrap-github-identity.sh \
  --repo sjovang/stats.liasis.dev \
  --environment prod \
  --configure-deployment-secrets
```

That script creates or reuses a user-assigned managed identity, grants the Azure and Microsoft Graph permissions that `azd provision` plus `scripts/azd-preprovision.sh` needs, and adds federated credentials for both:

- pushes to `main`
- manual runs targeting the selected GitHub environment

It prints the values needed by GitHub Actions and can also write them directly when you add `--configure-github`.

The workflow needs these repository or environment secrets:

- `AZURE_CLIENT_ID`
- `AZURE_TENANT_ID`
- `AZURE_SUBSCRIPTION_ID`
- `UMAMI_POSTGRES_ADMIN_PASSWORD`
- `UMAMI_APP_SECRET`
- `UMAMI_ADMIN_PASSWORD`

`UMAMI_POSTGRES_ADMIN_PASSWORD`, `UMAMI_APP_SECRET`, and `UMAMI_ADMIN_PASSWORD` should be set as **GitHub environment secrets** for the deployment environment (for example `prod`) so GitHub Actions does not regenerate them on every run.

For manual deployments, `UMAMI_CUSTOM_DOMAIN` can be set as a repository or environment variable. The name, region, and admin UPNs come from the workflow inputs.

The workflow installs `azd`, signs in to Azure with OIDC, sets `azd` environment values from workflow inputs/variables plus the three deployment secrets above, and then runs `azd provision`.

### Upgrading Umami

The GitHub workflow deploys the image pinned in `.github/compose.yaml`, currently `ghcr.io/umami-software/umami:3.5.0`. Dependabot checks weekly for new versions and opens pull requests to update the image. Review and merge the pull request, then run the workflow manually with the existing environment, name, region, and admin UPNs.

PostgreSQL takes automatic daily backups with seven-day retention. Before deploying, verify that a suitable restore point is available and retain the existing deployment secrets, especially `UMAMI_APP_SECRET`. Umami automatically applies database migrations on startup; rolling back the image may also require restoring the database. After deployment, check the version under **Settings → Preferences** in Umami.

Local `azd provision` uses the image configured in the selected azd environment, defaulting to `latest`. Set `UMAMI_CONTAINER_IMAGE` to the same pinned image before provisioning locally to avoid reverting the GitHub deployment's image reference.

### Sync local azd values to a GitHub environment

To keep local `azd provision` inputs aligned with GitHub Actions, sync values from `.azure/<source-env>/.env` into a target GitHub environment:

```bash
./scripts/sync-azd-env-to-github-environment.sh \
  --source-env prod \
  --target-environment prod \
  --repo sjovang/stats.liasis.dev
```

The script creates the GitHub environment if needed and upserts:

- environment secrets: `UMAMI_POSTGRES_ADMIN_PASSWORD`, `UMAMI_APP_SECRET`, `UMAMI_ADMIN_PASSWORD`
- environment variables: `AZURE_LOCATION` plus all `UMAMI_*` keys in the source `.env`, except the secret keys above

It only syncs deployment input keys and does not publish runtime outputs such as `resourceGroupName` or `containerAppUrl`.

### Bootstrap prerequisites

The operator running `scripts/bootstrap-github-identity.sh` needs permission to:

- create or update user-assigned managed identities
- assign Azure RBAC at the selected scope
- grant Microsoft Graph application permissions with admin consent

## Current networking model

This first version keeps PostgreSQL public network access enabled and adds the `0.0.0.0` firewall rule that allows Azure services to connect. That keeps the initial Container Apps deployment simple, but it is a good candidate for a later hardening pass with private networking.

## Custom domain

Umami can be served under your own domain instead of the default `*.azurecontainerapps.io` address. Azure provisions and renews a TLS certificate automatically (Let's Encrypt via Azure managed certificates) — no certificate needs to be supplied manually.

The setup is a two-phase deploy because you need to know the container app hostname before you can configure DNS.

### Phase 1 - deploy and read the required DNS records

Run a normal `azd provision` without setting `UMAMI_CUSTOM_DOMAIN`. After provisioning, read the two DNS record outputs:

```bash
azd provision --environment dev
# Outputs include:
#   dnsRecordCname   CNAME  <your-hostname>  ->  ca-umami-xxx.kindbeach-abc.swedencentral.azurecontainerapps.io
#   dnsRecordTxt     TXT    asuid.<your-hostname>  ->  <verification-id>
```

You can also read them at any time with:

```bash
az deployment sub show \
  --name <deployment-name> \
  --query 'properties.outputs.{cname:dnsRecordCname.value, txt:dnsRecordTxt.value}' \
  -o table
```

### Phase 2 - configure DNS and redeploy

Add both records at your DNS provider:

- **CNAME** — routes traffic from your domain to the container app endpoint
- **TXT (`asuid.<hostname>`)** — Azure Container Apps requires this for domain ownership verification before it will issue a certificate. Unlike some other services, Azure does not accept the CNAME as proof of ownership; the TXT record is mandatory.

Then set the custom domain and reprovision:

```bash
azd env set UMAMI_CUSTOM_DOMAIN stats.example.com --environment dev
azd provision --environment dev
```

The template now applies the domain in a staged sequence during this reprovision:
1) attach the hostname to the container app, 2) create the managed certificate, 3) bind TLS with SNI.

Azure validates ownership via the TXT record and issues the managed certificate automatically. The custom domain will serve HTTPS once the certificate is ready (usually within a few minutes).

> **Note:** The `dnsRecordCname` and `dnsRecordTxt` outputs always show placeholder values when `UMAMI_CUSTOM_DOMAIN` is not set. Once the param is set they show the actual hostname you configured.

## Cleaning up a deployment

### Remove Azure resources

`azd down` deletes all provisioned Azure resources for the selected environment, including the resource group and everything inside it:

```bash
azd down --environment dev
```

Because Key Vault is deployed with `enableSoftDelete: true` and a 7-day retention, the vault is soft-deleted rather than immediately purged. If you want to reuse the same name in a later deployment, purge it manually:

```bash
az keyvault purge --name <vault-name> --location <region>
```

The vault name is printed in `azd provision` output, or you can list soft-deleted vaults with `az keyvault list-deleted`.

### Remove the Entra ID admin group

The Microsoft Entra security group is created by the preprovision hook and is not tracked by the Bicep deployment, so `azd down` does not remove it. Delete it manually after tearing down:

```bash
GROUP_ID=$(az ad group show --group <group-display-name> --query id -o tsv)
az ad group delete --group "$GROUP_ID"
```

The group display name follows the pattern `grp-<short-name>-<suffix>-db-admins` and is stored in the azd environment as `ADMIN_GROUP_DISPLAY_NAME`:

```bash
azd env get-value ADMIN_GROUP_DISPLAY_NAME --environment dev
```

### Remove the local azd environment

Once Azure resources are gone, remove the local environment state:

```bash
rm -rf .azure/<environment>
```
