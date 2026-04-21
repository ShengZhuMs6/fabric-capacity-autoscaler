#Requires -Version 7.2
<#
.SYNOPSIS
    Uploads the FabricOps module and runbook scripts to an existing Automation
    Account. Used by the CI pipeline to ship code-only updates without
    re-running the full infrastructure Bicep.

.PARAMETER SubscriptionId
    Subscription that hosts the Automation Account.

.PARAMETER ResourceGroupName
    Resource group of the Automation Account.

.PARAMETER SourceRoot
    Path to the repository root (contains /modules, /runbooks).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$SourceRoot
)
$ErrorActionPreference = 'Stop'
Set-AzContext -SubscriptionId $SubscriptionId | Out-Null

$aa = Get-AzAutomationAccount -ResourceGroupName $ResourceGroupName | Select-Object -First 1
if (-not $aa) { throw "No Automation Account in $ResourceGroupName" }
Write-Host "Target: $($aa.AutomationAccountName)"

# -- Module -------------------------------------------------------------------
$modDir = Join-Path $SourceRoot 'modules/FabricOps'
$pkg    = "$env:TEMP/FabricOps-$(Get-Random).zip"
Compress-Archive -Path "$modDir/*" -DestinationPath $pkg -Force

# Upload to a temp storage account for the Automation API to pull
$sa = Get-AzStorageAccount -ResourceGroupName $ResourceGroupName | Select-Object -First 1
if (-not $sa) { throw "No storage account in $ResourceGroupName to stage the module." }
$ctx = $sa.Context
$container = 'runbook-artifacts'
if (-not (Get-AzStorageContainer -Context $ctx -Name $container -ErrorAction SilentlyContinue)) {
    New-AzStorageContainer -Context $ctx -Name $container -Permission Off | Out-Null
}
$blobName = "FabricOps-$(Get-Date -Format yyyyMMddHHmmss).zip"
Set-AzStorageBlobContent -File $pkg -Container $container -Blob $blobName -Context $ctx -Force | Out-Null
$sas = New-AzStorageBlobSASToken -Container $container -Blob $blobName -Permission r `
        -ExpiryTime (Get-Date).AddHours(2) -Context $ctx -FullUri

Write-Host "Uploading FabricOps module..."
New-AzAutomationModule `
    -ResourceGroupName $ResourceGroupName `
    -AutomationAccountName $aa.AutomationAccountName `
    -Name 'FabricOps' -ContentLinkUri $sas | Out-Null

# Wait for module to become Available
for ($i = 0; $i -lt 30; $i++) {
    $state = (Get-AzAutomationModule -ResourceGroupName $ResourceGroupName `
              -AutomationAccountName $aa.AutomationAccountName -Name FabricOps).ProvisioningState
    Write-Host "  module state: $state"
    if ($state -eq 'Succeeded') { break }
    if ($state -eq 'Failed')    { throw "Module import failed" }
    Start-Sleep 10
}

# -- Runbooks -----------------------------------------------------------------
$runbooks = @(
    'Invoke-FabricAutoscale',
    'Invoke-FabricSchedule',
    'Invoke-FabricApprovalCallback'
)
foreach ($rb in $runbooks) {
    $file = Join-Path $SourceRoot "runbooks/$rb.ps1"
    Write-Host "Importing runbook $rb from $file"
    Import-AzAutomationRunbook `
        -ResourceGroupName $ResourceGroupName `
        -AutomationAccountName $aa.AutomationAccountName `
        -Name $rb -Path $file -Type PowerShell72 -Force | Out-Null
    Publish-AzAutomationRunbook `
        -ResourceGroupName $ResourceGroupName `
        -AutomationAccountName $aa.AutomationAccountName `
        -Name $rb | Out-Null
}

Write-Host "✅ Runbook artifacts published."
