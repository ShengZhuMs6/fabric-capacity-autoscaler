#Requires -Version 7.2
#Requires -Modules Az.Accounts, Az.Resources, Az.Automation
<#
.SYNOPSIS
    One-shot deployment for the Fabric Capacity Autoscaler.

.DESCRIPTION
    1. Deploys the resource-group-scoped template (main.bicep)
    2. Packages and uploads the FabricOps PowerShell module
    3. Uploads the three runbook scripts and publishes them
    4. Creates a webhook on the autoscale runbook and injects the URL into the Logic App
    5. Creates a webhook on the approval callback runbook and stores it as an Automation Variable
    6. Deploys the Management-Group-scoped RBAC (rbac-mg.bicep)

.PARAMETER SubscriptionId
    Subscription that will host the Automation Account + LAW.

.PARAMETER ResourceGroupName
    Resource group for the hub. Created if missing.

.PARAMETER ManagementGroupId
    Management group whose child subscriptions host Fabric capacities.

.PARAMETER ParametersFile
    Path to the bicep parameters file (defaults to ../bicep/parameters.example.json).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$ManagementGroupId,
    [Parameter(Mandatory)][string]$CapacityMetricsWorkspaceId,
    [Parameter(Mandatory)][string]$CapacityMetricsDatasetId,
    [string]$Location = 'westeurope',
    [string]$ParametersFile = "$PSScriptRoot/../bicep/parameters.example.json"
)

$ErrorActionPreference = 'Stop'
$repo = Resolve-Path "$PSScriptRoot/.."

Write-Host "==> Setting subscription $SubscriptionId" -ForegroundColor Cyan
Set-AzContext -SubscriptionId $SubscriptionId | Out-Null

if (-not (Get-AzResourceGroup -Name $ResourceGroupName -ErrorAction SilentlyContinue)) {
    Write-Host "==> Creating resource group $ResourceGroupName in $Location" -ForegroundColor Cyan
    New-AzResourceGroup -Name $ResourceGroupName -Location $Location | Out-Null
}

Write-Host "==> Deploying infrastructure (main.bicep)" -ForegroundColor Cyan
$infra = New-AzResourceGroupDeployment `
    -ResourceGroupName $ResourceGroupName `
    -TemplateFile "$repo/bicep/main.bicep" `
    -TemplateParameterFile $ParametersFile `
    -capacityMetricsWorkspaceId $CapacityMetricsWorkspaceId `
    -capacityMetricsDatasetId   $CapacityMetricsDatasetId `
    -Name "fabric-autoscaler-$(Get-Date -Format yyyyMMddHHmm)"

$aaName   = $infra.Outputs.automationAccountName.Value
$miObjId  = $infra.Outputs.automationPrincipalId.Value
$logicApp = $infra.Outputs.logicAppName.Value

Write-Host "==> Packaging and uploading FabricOps module" -ForegroundColor Cyan
$pkgDir = Join-Path $env:TEMP "FabricOps-$(Get-Random)"
New-Item -ItemType Directory -Path $pkgDir | Out-Null
Copy-Item -Recurse "$repo/modules/FabricOps/*" $pkgDir
$zipPath = "$pkgDir.zip"
Compress-Archive -Path $pkgDir -DestinationPath $zipPath -Force

# Modules must be uploaded from a public HTTPS URL. Use a temporary blob.
$storageAccount = "fabauto$([guid]::NewGuid().ToString('N').Substring(0,8))"
New-AzStorageAccount -ResourceGroupName $ResourceGroupName -Name $storageAccount -Location $Location `
    -SkuName Standard_LRS -AllowBlobPublicAccess $true | Out-Null
$ctx = (Get-AzStorageAccount -ResourceGroupName $ResourceGroupName -Name $storageAccount).Context
New-AzStorageContainer -Name 'modules' -Permission Blob -Context $ctx -ErrorAction SilentlyContinue | Out-Null
$blobUri = (Set-AzStorageBlobContent -File $zipPath -Container 'modules' -Blob 'FabricOps.zip' -Context $ctx -Force).ICloudBlob.Uri.AbsoluteUri
New-AzAutomationModule -ResourceGroupName $ResourceGroupName -AutomationAccountName $aaName `
    -Name 'FabricOps' -ContentLinkUri $blobUri | Out-Null

Write-Host "==> Uploading runbook content" -ForegroundColor Cyan
foreach ($rb in @('Invoke-FabricAutoscale', 'Invoke-FabricSchedule', 'Invoke-FabricApprovalCallback')) {
    Import-AzAutomationRunbook -ResourceGroupName $ResourceGroupName -AutomationAccountName $aaName `
        -Path "$repo/runbooks/$rb.ps1" -Name $rb -Type PowerShell72 -Force | Out-Null
    Publish-AzAutomationRunbook -ResourceGroupName $ResourceGroupName -AutomationAccountName $aaName -Name $rb | Out-Null
}

Write-Host "==> Creating webhooks" -ForegroundColor Cyan
$expiry = (Get-Date).AddYears(3)
$autoscaleHook = New-AzAutomationWebhook -ResourceGroupName $ResourceGroupName -AutomationAccountName $aaName `
    -RunbookName 'Invoke-FabricAutoscale' -Name 'AutoscaleTrigger' -ExpiryTime $expiry -IsEnabled $true -Force
$approvalHook  = New-AzAutomationWebhook -ResourceGroupName $ResourceGroupName -AutomationAccountName $aaName `
    -RunbookName 'Invoke-FabricApprovalCallback' -Name 'ApprovalCallback' -ExpiryTime $expiry -IsEnabled $true -Force

# The URL is ONLY visible at creation time — persist to Automation Variable + Logic App.
New-AzAutomationVariable -ResourceGroupName $ResourceGroupName -AutomationAccountName $aaName `
    -Name 'ApprovalWebhookUrl' -Value $approvalHook.WebhookURI -Encrypted $true | Out-Null

Write-Host "==> Injecting autoscale webhook URL into Logic App" -ForegroundColor Cyan
$la = Get-AzLogicApp -ResourceGroupName $ResourceGroupName -Name $logicApp
$def = $la.Definition | ConvertFrom-Json -Depth 20
$def.parameters.runbookWebhookUrl.defaultValue = $autoscaleHook.WebhookURI
Set-AzLogicApp -ResourceGroupName $ResourceGroupName -Name $logicApp -Definition ($def | ConvertTo-Json -Depth 20) -Force | Out-Null

Write-Host "==> Deploying MG-scoped RBAC" -ForegroundColor Cyan
New-AzManagementGroupDeployment `
    -ManagementGroupId $ManagementGroupId `
    -Location $Location `
    -TemplateFile "$repo/bicep/rbac-mg.bicep" `
    -automationPrincipalId $miObjId `
    -managementGroupId $ManagementGroupId `
    -Name "fabric-autoscaler-rbac-$(Get-Date -Format yyyyMMddHHmm)" | Out-Null

Write-Host ""
Write-Host "✅ Deployment complete." -ForegroundColor Green
Write-Host "   Automation Account : $aaName"
Write-Host "   Logic App trigger  : $logicApp (runs every 1 min)"
Write-Host "   Approval webhook   : stored as Automation Variable 'ApprovalWebhookUrl'"
Write-Host ""
Write-Host "Next: tag capacities with FabricAutoScale=disabled where you need to opt out."
