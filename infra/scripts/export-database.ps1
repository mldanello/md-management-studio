<#
.SYNOPSIS
  Exports the live MDMS database to a .bacpac file on this machine, so the data
  survives deleting the resource group.

.DESCRIPTION
  The server uses Entra-only auth, so this signs in with your Azure CLI account
  (an access token), not a SQL password. It opens the server firewall for your
  current public IP while it runs and removes that rule afterwards.

  Keep the .bacpac out of git: it holds user rows, including password hashes.

  Requires: Azure CLI (logged in), SqlPackage
    dotnet tool install -g microsoft.sqlpackage

.EXAMPLE
  ./export-database.ps1 -ResourceGroup MD-ManagementStudio-2 -SqlServerName mdms-sql-westus-001
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'MD-ManagementStudio-2',
    [string]$SqlServerName = 'mdms-sql-westus-001',
    [string]$DatabaseName = 'MDMS',
    [string]$OutputPath = (Join-Path $HOME "mdms-backup-$(Get-Date -Format yyyyMMdd-HHmm).bacpac")
)

$ErrorActionPreference = 'Stop'

function Assert-LastExit([string]$Message) {
    if ($LASTEXITCODE -ne 0) { throw $Message }
}

if (-not (Get-Command sqlpackage -ErrorAction SilentlyContinue)) {
    throw "SqlPackage not found. Install it with: dotnet tool install -g microsoft.sqlpackage"
}

$null = az account show --output none 2>$null
Assert-LastExit "Not logged in. Run 'az login' first."

$myIp = (Invoke-RestMethod -Uri 'https://api.ipify.org')
$ruleName = "export-$($env:COMPUTERNAME)-temp"
Write-Host "Opening firewall on '$SqlServerName' for $myIp ..."
az sql server firewall-rule create -g $ResourceGroup -s $SqlServerName -n $ruleName --start-ip-address $myIp --end-ip-address $myIp --output none
Assert-LastExit "Could not add firewall rule."

try {
    $token = az account get-access-token --resource https://database.windows.net/ --query accessToken -o tsv
    Assert-LastExit "Could not get a database access token."

    Write-Host "Exporting $DatabaseName to $OutputPath ..."
    sqlpackage /Action:Export `
        /SourceServerName:"$SqlServerName.database.windows.net" `
        /SourceDatabaseName:$DatabaseName `
        /AccessToken:$token `
        /TargetFile:"$OutputPath"
    Assert-LastExit "Export failed."
    Write-Host "Saved $OutputPath ($([math]::Round((Get-Item $OutputPath).Length / 1KB)) KB)."
}
finally {
    Write-Host "Removing temporary firewall rule ..."
    az sql server firewall-rule delete -g $ResourceGroup -s $SqlServerName -n $ruleName --output none
}
