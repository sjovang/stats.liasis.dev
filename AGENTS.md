# Repository instructions for AI agents

## Purpose

This repository is for deploying a self-hosted Umami Analytics service in Azure.

## Deployment architecture

Use a Bicep deployment stack as the primary infrastructure definition and deployment approach.

The intended Azure design is:

- **Compute/runtime:** Azure Container Apps for the Umami service.
- **Database:** Azure Database for PostgreSQL.
- **Database administration:** An Azure Entra ID group with administrator permissions on the PostgreSQL database/server.

## Required deployment input

The deployment stack must accept a list of user principal names (UPNs) as input.

Those users must be added to the Entra ID admin group that receives PostgreSQL administrative permissions.

## Guidance for future changes

When proposing or implementing changes in this repository:

- Preserve the assumption that **Azure Container Apps** is the default container hosting platform.
- Do **not** introduce a full Kubernetes/AKS design unless requirements explicitly change.
- Keep the **PostgreSQL + Entra ID admin group** model as the default database administration approach.
- Ensure any infrastructure code, parameters, and documentation stay aligned with the need to provide **UPNs as deployment input** for admin-group membership.
- Use **Conventional Commits** format for all commit messages (for example: `feat: ...`, `fix: ...`, `docs: ...`).
