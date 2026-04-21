#Requires -Version 7.2
#Requires -Modules FabricOps
<#
.SYNOPSIS
    Webhook receiver for Teams adaptive-card Approve/Deny actions.

.DESCRIPTION
    The autoscale runbook posts adaptive cards whose Action.Http buttons call
    this runbook's webhook URL. The webhook body carries the decision, target
    SKU, and capacity ID. We apply the decision (or log the denial) and
    write an audit row to Log Analytics.
#>
[CmdletBinding()]
param([object]$WebhookData)

$ErrorActionPreference = 'Stop'
$VerbosePreference     = 'Continue'
Import-Module FabricOps -Force

if (-not $WebhookData) {
    Write-Warning 'No webhook data — exiting.'
    return
}

$body = $WebhookData.RequestBody | ConvertFrom-Json
Write-Output "Approval callback: $($body.decision) for $($body.capacityId) → $($body.targetSku)"

Disable-AzContextAutosave -Scope Process | Out-Null
Connect-AzAccount -Identity | Out-Null

$cfg = Get-AutomationConfig
$cap = Get-AzResource -ResourceId $body.capacityId -ErrorAction Stop
$fromSku = $cap.Sku.Name

$logRow = @{
    CapacityId=$cap.ResourceId; CapacityName=$cap.Name; SubscriptionId=$cap.SubscriptionId; Region=$cap.Location
    FromSku=$fromSku; ToSku=$body.targetSku
    CpuPercent=0; BaselineSku=$cfg.GlobalMaxSku
    ApprovalRequired=$true; Actor='Approval'
    CorrelationId=$body.correlationId
    HourlyCostDeltaEUR=[math]::Round((Get-SkuHourlyCost $body.targetSku) - (Get-SkuHourlyCost $fromSku), 2)
}

if ($body.decision -eq 'approve') {
    if ($body.targetSku -eq 'Paused') {
        Suspend-Capacity -CapacityId $cap.ResourceId
        $logRow.Action = 'Pause'
    } else {
        Set-CapacitySku -CapacityId $cap.ResourceId -TargetSku $body.targetSku
        $logRow.Action = 'ScaleUp'
    }
    Set-Cooldown -CapacityId $cap.ResourceId
    $logRow.Reason = "Approved by admin via Teams"
} else {
    $logRow.Action = 'Skipped'
    $logRow.Reason = "Denied by admin via Teams"
}

Write-ScaleAction -Row $logRow -Config $cfg
Write-Output "Decision applied and logged."
