<#
.SYNOPSIS
  Recreates the MD Management Studio demo in a resource group: infrastructure,
  database, API and UI.

.DESCRIPTION
  1. Creates the resource group and deploys infra/main.bicep.
  2. Loads the database from a .bacpac (export-database.ps1), or, without one,
     from the scripts in Database/ (schema and sample data).
  3. Grants the API's managed identity read/write on the database.
  4. Publishes the API and deploys it.
  5. Builds the UI against the new API URL and deploys it.
  6. Smoke-tests /version on the API and /__version on the UI.

  Run from the repository root, in PowerShell 7, logged in with 'az login'.
  Requires: Azure CLI, .NET 10 SDK, Node 24, SqlPackage (only with -BacpacPath).

.EXAMPLE
  # Test copy next to the live one
  ./infra/scripts/deploy.ps1 -ResourceGroup MD-ManagementStudio-test -NameSuffix -test -BacpacPath ~/mdms-backup.bacpac

.EXAMPLE
  # Bring the demo back later under the original names
  ./infra/scripts/deploy.ps1 -ResourceGroup MD-ManagementStudio-2 -BacpacPath ~/mdms-backup.bacpac
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [string]$Location = 'eastus',
    [string]$NameSuffix = '',
    [string]$BacpacPath,
    [string]$Subscription,
    [string]$ApiPlanSku = 'S1',
    [switch]$InfraOnly
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

function Assert-LastExit([string]$Message) {
    if ($LASTEXITCODE -ne 0) { throw $Message }
}

function Invoke-Sql([string]$Server, [string]$Database, [string]$Sql) {
    # Entra-only server: authenticate with an access token from the Azure CLI.
    $token = az account get-access-token --resource https://database.windows.net/ --query accessToken -o tsv
    Assert-LastExit "Could not get a database access token."
    $conn = New-Object System.Data.SqlClient.SqlConnection("Server=tcp:$Server,1433;Initial Catalog=$Database;Encrypt=True;Connection Timeout=60;")
    $conn.AccessToken = $token
    $conn.Open()
    try {
        foreach ($batch in ($Sql -split '(?im)^\s*GO\s*$')) {
            if ($batch.Trim()) {
                $cmd = $conn.CreateCommand()
                $cmd.CommandText = $batch
                $cmd.CommandTimeout = 300
                [void]$cmd.ExecuteNonQuery()
            }
        }
    }
    finally { $conn.Close() }
}

# ---------- 0. Login and parameters ----------

$null = az account show --output none 2>$null
Assert-LastExit "Not logged in. Run 'az login' first."
if ($Subscription) { az account set --subscription $Subscription; Assert-LastExit "Could not select subscription." }

$me = az ad signed-in-user show --query '{id:id, upn:userPrincipalName}' -o json | ConvertFrom-Json
Assert-LastExit "Could not read the signed-in user (needed as the SQL Entra admin)."

$bytes = New-Object byte[] 48
[System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
$jwtKey = [Convert]::ToBase64String($bytes)

# ---------- 1. Infrastructure ----------

Write-Host "Creating resource group '$ResourceGroup' in $Location ..."
az group create --name $ResourceGroup --location $Location --tags app=md-management-studio --output none
Assert-LastExit "Could not create resource group."

Write-Host "Deploying infra/main.bicep (takes a few minutes) ..."
$deployment = az deployment group create `
    --resource-group $ResourceGroup `
    --name "mdms-$(Get-Date -Format yyyyMMddHHmmss)" `
    --template-file (Join-Path $repoRoot 'infra/main.bicep') `
    --parameters nameSuffix=$NameSuffix sqlEntraAdminLogin=$($me.upn) sqlEntraAdminObjectId=$($me.id) jwtKey=$jwtKey apiPlanSku=$ApiPlanSku `
    --query properties.outputs -o json | ConvertFrom-Json
Assert-LastExit "Bicep deployment failed."

$out = @{}
$deployment.PSObject.Properties | ForEach-Object { $out[$_.Name] = $_.Value.value }
Write-Host "API: $($out.apiUrl)"
Write-Host "UI : $($out.uiUrl)"
Write-Host "SQL: $($out.sqlServerFqdn)/$($out.databaseName)"

if ($InfraOnly) { return }

# ---------- 2. Database ----------

$myIp = Invoke-RestMethod -Uri 'https://api.ipify.org'
$ruleName = 'deploy-temp'
az sql server firewall-rule create -g $ResourceGroup -s $out.sqlServerName -n $ruleName --start-ip-address $myIp --end-ip-address $myIp --output none
Assert-LastExit "Could not open the SQL firewall for $myIp."

try {
    if ($BacpacPath) {
        Write-Host "Importing $BacpacPath into the empty database ..."
        $token = az account get-access-token --resource https://database.windows.net/ --query accessToken -o tsv
        sqlpackage /Action:Import `
            /TargetServerName:$($out.sqlServerFqdn) `
            /TargetDatabaseName:$($out.databaseName) `
            /AccessToken:$token `
            /SourceFile:"$BacpacPath"
        Assert-LastExit "Import failed."
    }
    else {
        Write-Host "No .bacpac given: creating the schema and sample data from Database/ ..."
        foreach ($file in @('Database/1-Drop-Create-Tables.sql', 'Database/CreateUsersTable.sql', 'API/MDMSApi2/scripts/SampleData.sql')) {
            Write-Host "  $file"
            Invoke-Sql $out.sqlServerFqdn $out.databaseName (Get-Content (Join-Path $repoRoot $file) -Raw)
        }
    }

    # The imported database still has a user for the OLD app's identity. Replace it
    # with one for the new app's identity (same name when redeploying under the
    # original names, different SID either way).
    Write-Host "Granting the API's managed identity access to the database ..."
    $app = $out.apiAppName
    Invoke-Sql $out.sqlServerFqdn $out.databaseName @"
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'mdms-api-app' AND N'$app' <> N'mdms-api-app')
    DROP USER [mdms-api-app];
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'$app')
    DROP USER [$app];
CREATE USER [$app] FROM EXTERNAL PROVIDER;
ALTER ROLE db_datareader ADD MEMBER [$app];
ALTER ROLE db_datawriter ADD MEMBER [$app];
"@
}
finally {
    az sql server firewall-rule delete -g $ResourceGroup -s $out.sqlServerName -n $ruleName --output none
}

# ---------- 3. API ----------

$work = Join-Path ([System.IO.Path]::GetTempPath()) "mdms-deploy-$(Get-Random)"
New-Item -ItemType Directory -Path $work | Out-Null

Write-Host "Publishing the API ..."
dotnet publish (Join-Path $repoRoot 'API/MDMSApi2/MDMSApi2.csproj') -c Release -o (Join-Path $work 'api')
Assert-LastExit "dotnet publish failed."
Compress-Archive -Path (Join-Path $work 'api/*') -DestinationPath (Join-Path $work 'api.zip')
az webapp deploy -g $ResourceGroup -n $out.apiAppName --src-path (Join-Path $work 'api.zip') --type zip --output none
Assert-LastExit "API deploy failed."

# ---------- 4. UI ----------

# environment.prod.ts holds the API URL at build time. Point it at the new API for
# this build only, then put the file back.
$envFile = Join-Path $repoRoot 'client/src/environments/environment.prod.ts'
$original = Get-Content $envFile -Raw
try {
    ($original -replace "apiBaseUrl:\s*'[^']*'", "apiBaseUrl: '$($out.apiUrl)'") | Set-Content $envFile -NoNewline
    Push-Location (Join-Path $repoRoot 'client')
    try {
        npm ci; Assert-LastExit "npm ci failed."
        npm run build:prod; Assert-LastExit "UI build failed."
        & ./scripts/prepare-ui-package.ps1
    }
    finally { Pop-Location }
}
finally {
    Set-Content $envFile $original -NoNewline
}

$uiZip = Join-Path $work 'ui.zip'
# tar writes forward-slash paths, which the Linux App Service needs (same as npm run zip:ui).
tar -a -c -f $uiZip -C (Join-Path $repoRoot 'client/dist/md-management-studio/browser') .
Assert-LastExit "Could not zip the UI build."
az webapp deploy -g $ResourceGroup -n $out.uiAppName --src-path $uiZip --type zip --output none
Assert-LastExit "UI deploy failed."

# ---------- 5. Smoke test ----------

Write-Host "Waiting for the apps to start ..."
Start-Sleep -Seconds 30
foreach ($url in @("$($out.apiUrl)/version", "$($out.uiUrl)/__version")) {
    try {
        $r = Invoke-WebRequest -Uri $url -TimeoutSec 120
        Write-Host "OK  $url -> $($r.StatusCode) $($r.Content)"
    }
    catch {
        Write-Warning "FAIL $url -> $($_.Exception.Message)"
    }
}

Write-Host ""
Write-Host "Done. Open $($out.uiUrl) and click Demo."
Write-Host "Run the E2E suite against it:  cd e2e; `$env:E2E_BASE_URL='$($out.uiUrl)'; npx playwright test --project=chromium"
