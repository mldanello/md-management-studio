# Infrastructure: tear down and redeploy the demo

Everything the live demo runs on, as code, so the Azure resource group can be deleted
to save money and recreated later with one script.

| File | What it does |
|---|---|
| `main.bicep` | The resources: UI App Service (Linux, Node), API App Service (Windows, .NET 10, managed identity), Azure SQL (Entra-only), Log Analytics and Application Insights. |
| `scripts/capture-environment.sh` | Reads what is running now (names, SKUs, runtimes, CORS, settings by name only) so `main.bicep` can be checked against it. Run once, before deleting anything. |
| `scripts/export-database.ps1` | Saves the database to a `.bacpac` on your machine. Deleting the SQL server deletes its backups too, so this file is the only copy afterwards. |
| `scripts/deploy.ps1` | Creates a resource group, deploys `main.bicep`, loads the database, grants the API's identity access, builds and deploys the API and UI, and smoke-tests both. |

## The plan

### 1. Capture what is running (Cloud Shell, about 2 minutes)

Open [Azure Cloud Shell](https://shell.azure.com) in Bash, upload `scripts/capture-environment.sh`, and run:

```bash
bash capture-environment.sh MD-ManagementStudio-2
```

Download the `mdms-capture-*.zip` it makes. It contains setting **names** only, never
values; the script also warns if anything secret-looking slipped through. Use it to
check the values marked `VERIFY` in `main.bicep`, and look at
`subscription-resources.txt` for anything outside this resource group that also costs money.

### 2. Back up the database (your PC)

```powershell
dotnet tool install -g microsoft.sqlpackage   # once
az login
./infra/scripts/export-database.ps1
```

This writes `~/mdms-backup-<date>.bacpac`. Keep it somewhere safe outside the repo,
such as OneDrive. Don't commit it: it contains the Users table with password hashes.

### 3. Test the redeploy in a new resource group

```powershell
./infra/scripts/deploy.ps1 -ResourceGroup MD-ManagementStudio-test -NameSuffix -test -BacpacPath ~/mdms-backup-<date>.bacpac
```

The `-test` suffix keeps the names from colliding with the live apps. When it finishes,
open the UI URL it prints, click **Demo**, and run the E2E suite against it:

```powershell
cd e2e
$env:E2E_BASE_URL = '<UI URL from the deploy output>'
npx playwright test --project=chromium
```

### 4. Tear down both

```powershell
az group delete --name MD-ManagementStudio-test --yes
az group delete --name MD-ManagementStudio-2 --yes
```

Also:
- Turn off the daily E2E schedule (GitHub, Actions, **E2E (live smoke)**, **Disable workflow**), or it fails every morning.
- Update the "Try the live demo" link in the main README to say the demo is offline.
- Check Cost Management a few days later to confirm the spend dropped.

### 5. Bring it back

```powershell
./infra/scripts/deploy.ps1 -ResourceGroup MD-ManagementStudio-2 -BacpacPath ~/mdms-backup-<date>.bacpac
```

Without `-BacpacPath` it builds the schema and sample data from `Database/` instead,
and the API recreates the demo user on startup.

## Things to know

- **Hostnames.** The UI keeps the legacy hostname `mdmanagementstudio-ng-gui.azurewebsites.net`, as long as nobody else claims the name while it is deleted. The API uses a hostname with a hash (`mdms-api-app-<hash>.eastus-01.azurewebsites.net`). With `TenantReuse`, the same name in the same tenant should get the same hash back. Either way, `deploy.ps1` builds the UI against whatever API URL the deployment returns, so the demo works even if it changes; only `environment.prod.ts` in the repo would be stale.
- **New secrets.** Each deploy generates a new JWT signing key. That only logs out sessions from the old deployment.
- **SQL region.** The original server is in West US while the apps are in East US. The template puts SQL in the same region as the apps unless you pass `sqlLocation`.
- **SQL admin.** The account that runs `deploy.ps1` becomes the server's Entra admin.
- **Cost.** The template defaults to the original sizes (API plan S1). For a demo, B1 for the API plan and Basic for the database are the cheapest always-on options: pass `-ApiPlanSku B1` to `deploy.ps1`.
