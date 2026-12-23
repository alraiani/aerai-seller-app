# Azure infrastructure — seller.aeraigroup.com

Bicep for the AERai web app's Azure environment. Nothing here contains secrets: the web app reaches
Azure SQL, Blob Storage, and Key Vault through its **system-assigned managed identity**, and CI authenticates with
**OIDC federated credentials**.

| Module | Provisions |
|---|---|
| `modules/monitoring.bicep` | Log Analytics workspace + Application Insights |
| `modules/sql.bicep` | Azure SQL server (Entra-only auth) + `AERaiSeller` database (Standard S0) |
| `modules/appService.bicep` | Linux App Service plan + .NET 10 web app (HTTPS-only, `/healthz` health check, basic-auth publishing off) |
| `modules/storage.bicep` | Storage account (Entra-only, no shared keys) + private `raw` container: the landing zone for source files, with soft delete, versioning, and Cool/Archive tiering |
| `modules/keyVault.bicep` | Key Vault (RBAC) + *Key Vault Secrets User* for the web app identity |
| `modules/customDomain.bicep` | `seller.aeraigroup.com` binding + free managed certificate (opt-in) |

## First-time setup

1. **Entra ID admin group for SQL.** Create a group (e.g. *AERai SQL Admins*), add the people who
   administer the database and the CI deployment identity, and put its name/object id in `main.bicepparam`.
2. **Deploy.**
   ```bash
   az group create -n rg-aerai-seller-prod -l eastus2
   az deployment group create -g rg-aerai-seller-prod -f main.bicep -p main.bicepparam
   ```
3. **Grant the app identity database access.** Connected to `AERaiSeller` as an admin-group member,
   run `sql/grant-app-identity.sql` (replace the name with the `webAppName` output).
4. **DNS for aeraigroup.com** (at whichever provider hosts the zone):

   | Type | Name | Value |
   |---|---|---|
   | CNAME | `seller` | `<defaultHostname output>` (e.g. `app-aerai-seller-prod.azurewebsites.net`) |
   | TXT | `asuid.seller` | `<customDomainVerificationId output>` |

5. **Bind the domain.** Once DNS resolves, set `bindCustomDomain = true` and redeploy. The managed
   certificate is issued and renewed automatically by App Service.
6. **Connect Amazon SP-API.** Add three Key Vault secrets — the app reads them through its managed
   identity (`--` maps to `:` in configuration):

   | Secret | Value |
   |---|---|
   | `SpApi--ClientId` | LWA client id of the SP-API app |
   | `SpApi--ClientSecret` | LWA client secret |
   | `SpApi--RefreshToken` | Seller authorization refresh token for North America (US, Canada) |
   | `SpApi--Europe--RefreshToken` | Refresh token for the Europe region (UK). The UK marketplace is active, so its runs fail without it |

   Restart the app. The **Amazon sync** page shows "Live" with no warning once the first three are present;
   then switch on the schedules you want. Secret rotation = update the secret and restart.

   For the **Advertising** page (Sponsored Products spend per SKU), also add the Amazon Ads API secrets.
   The Ads API is authorized separately from SP-API (an advertising-scoped grant, usually for the same LWA app):

   | Secret | Value |
   |---|---|
   | `AmazonAds--ClientId` | LWA client id of the app authorized for Amazon Ads |
   | `AmazonAds--ClientSecret` | Its client secret |
   | `AmazonAds--RefreshToken` | Advertising refresh token (covers every advertising account the login can reach) |

   No profile id is needed: each marketplace's advertising profile is found automatically. Then switch on the
   "Ads spend" schedules.
7. **Email (password resets, sign-in codes).** The default provider is **Resend**
   (`emailProvider = 'Resend'`): verify the `aeraigroup.com` domain in Resend (Domains → add the DNS
   records it lists), create an API key with *Sending access*, and add it as the Key Vault secret
   `Email--ResendApiKey`; `emailFromAddress` must be on the verified domain. Restart the app after adding
   the secret. To use an SMTP provider instead, set `emailProvider = 'Smtp'`, `emailHost`,
   `emailUserName`, and add the SMTP password as `Email--Password`. Emailed links use `App__PublicBaseUrl` (the custom domain once
   `bindCustomDomain = true`), never the request's Host header.
8. **Seed the first administrator** (optional): add Key Vault secrets `Seed--AdminEmail` and
   `Seed--AdminPassword`, restart the app, sign in, then **delete both secrets**.

## CI/CD

`.github/workflows/web-ci.yml` builds, tests (including SQL integration tests against a SQL Server
service container), and validates this Bicep on every change. Pushes to `main` deploy
through the `production` environment (configure required reviewers on it in GitHub):

1. Apply EF Core migrations with a self-contained migrations bundle, authenticating as the CI identity.
2. Deploy the published app to App Service.

Required GitHub configuration (no secrets — these are identifiers):

| Kind | Name | Value |
|---|---|---|
| Variable | `AZURE_CLIENT_ID` | App registration / user-assigned identity with a federated credential for this repo's `production` environment |
| Variable | `AZURE_TENANT_ID` | Entra tenant id |
| Variable | `AZURE_SUBSCRIPTION_ID` | Subscription id |
| Variable | `AZURE_RESOURCE_GROUP` | e.g. `rg-aerai-seller-prod` |
| Variable | `AZURE_WEBAPP_NAME` | `webAppName` output |
| Variable | `AZURE_SQL_SERVER` | `sqlServerName` (without `.database.windows.net`) |

The CI identity needs *Website Contributor* on the web app, *SQL Server Contributor* on the server
(to open a temporary firewall rule for the runner), and membership in the SQL admin group.

## Region and schema grants

The subscription cannot create new SQL servers in eastus or eastus2, so the resource group lives in `southcentralus` (where SQL Multicast runs); all resources inherit it. The `core`/`stg` schema EXECUTE grants in `sql/grant-app-identity.sql` can only succeed after the first migration run creates those schemas, so run them once after the first deploy.

## Pipeline order

On every push to `main`, `web-ci.yml` runs: build/test → **deploy-infra** (applies
`main.bicep` + `main.bicepparam` to `AZURE_RESOURCE_GROUP`) → **deploy** (EF migrations bundle, then App
Service). Because the Bicep is re-applied each time, `main.bicepparam` is the source of truth: after DNS
exists, commit `bindCustomDomain = true` rather than deploying by hand. The CI identity therefore needs
*Contributor* on the resource group (and rights to create role assignments, e.g. *Role Based Access
Control Administrator*, because the template assigns roles to the web app).

DNS records for the web app (`seller`, `asuid.seller`) are described in the first-time setup above.

## Backups & a local copy of production

**Inside Azure (free, nothing to set up):** the database keeps automatic backups with 7 days of
point-in-time restore. To go back to a moment in that window, restore to a **new** database
(Portal → SQL database → *Restore*, or `az sql db restore --dest-name AERaiSeller-restored --time <UTC>`)
and copy back what you need. Don't overwrite the live one. Amazon data can also be rebuilt from
the raw blobs (Tools → Refresh from blobs); what exists only in the database is what people typed in
(COGS, home-stock ledger, families, lead times, bookkeeping mappings and exports, rate adjustments,
users).

**Outside Azure (free):** `scripts/backup-db.sh` exports the database to a BACPAC on your Mac with
SqlPackage (not the portal's *Export*, which writes to a paid storage account). It signs in through
your `az login` (you must be in *AERai SQL Admins*), keeps the newest 14 exports plus one per month for
a year in `~/AERaiBackups`, and can copy each one to a second folder (`AERAI_BACKUP_MIRROR`).
`scripts/install-backup-schedule.sh` makes it a nightly launchd job at 02:30 (`--with-restore` also
refreshes the local copy, `--mirror DIR` adds the second copy, `--uninstall` removes it).

- One-time: `dotnet tool install -g microsoft.sqlpackage` (if it says a newer .NET is needed, pick a
  version that matches your runtime: `dotnet tool update -g microsoft.sqlpackage --version 170.5.96 --allow-downgrade`)
  and `az login`.
- **Firewall:** the resource group's `CanNotDelete` lock blocks deleting rules, so the script keeps
  one permanent rule, `backup-<your Mac user>`, and updates its IP when yours changes. That needs
  *SQL Server Contributor* on the server; removing the rule later needs an Owner to lift the lock.
- A live export isn't transactionally consistent (rows written during it may be partly included),
  which is why it runs at a quiet hour. S0 has only 10 DTUs, so avoid running it during busy hours.
- Exports hold order data and Identity password hashes: keep them on the FileVault disk, mirror
  only to a private or encrypted place, and never commit them (`*.bacpac` is gitignored).

**Local copy for query testing:** `scripts/restore-local-db.sh [file]` imports the newest export
into the Docker SQL Server as **`AERaiSeller_Prod`**, leaving the dev database alone. Entra users
can't exist outside Azure, so `scripts/bacpac-strip-users.py` removes them from a temporary copy first.
Amazon sync is paused in the copy, so a local app pointed at it never runs scheduled pulls. Query
plans match production, but Docker on a Mac is much faster than S0, so judge queries by
logical reads (`SET STATISTICS IO ON`) and their plans, not by elapsed time.
`scripts/sql/diagnose-slow-queries.sql` works there too.
