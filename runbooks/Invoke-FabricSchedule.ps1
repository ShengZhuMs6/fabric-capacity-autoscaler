#Requires -Version 7.2
#Requires -Modules FabricOps
<#
.SYNOPSIS
    Business-hours pause/resume for Fabric capacities based on per-capacity tags.

.DESCRIPTION
    Runs every 15 minutes (looped internally for sub-hour granularity).
    Reads FabricBusinessHours (e.g. "07-19") and FabricTimeZone (IANA) tags
    on each enrolled capacity; pauses outside the window, resumes inside it.

    Pause during business hours is NEVER done here — that logic lives in the
    autoscale runbook's idle-pause rule.
#>
[CmdletBinding()] param()

$ErrorActionPreference = 'Stop'
$VerbosePreference     = 'Continue'
Import-Module FabricOps -Force

Disable-AzContextAutosave -Scope Process | Out-Null
Connect-AzAccount -Identity | Out-Null

$cfg = Get-AutomationConfig
$capacities = Get-EnrolledCapacity

# Loop for ~55 minutes so we evaluate every 15 min (Automation min schedule = 1h)
$endBy = (Get-Date).AddMinutes(55)
do {
    foreach ($cap in $capacities) {
        try {
            if (-not $cap.businessHours -or $cap.businessHours -eq '24x7') { continue }
            if ($cap.businessHours -notmatch '^\s*(\d{1,2})\s*-\s*(\d{1,2})\s*$') {
                Write-Warning "[$($cap.name)] invalid FabricBusinessHours '$($cap.businessHours)'"; continue
            }
            $startHr = [int]$Matches[1]
            $endHr   = [int]$Matches[2]
            $tz      = if ($cap.timeZone) { $cap.timeZone } else { 'UTC' }

            try {
                $tzi = [System.TimeZoneInfo]::FindSystemTimeZoneById($tz)
            } catch {
                Write-Warning "[$($cap.name)] unknown FabricTimeZone '$tz' — defaulting to UTC"
                $tzi = [System.TimeZoneInfo]::Utc
            }
            $localNow = [System.TimeZoneInfo]::ConvertTimeFromUtc((Get-Date).ToUniversalTime(), $tzi)
            $inHours  = ($localNow.Hour -ge $startHr -and $localNow.Hour -lt $endHr -and $localNow.DayOfWeek -notin @('Saturday','Sunday'))

            if ($inHours -and $cap.state -eq 'Paused') {
                Write-Output "[$($cap.name)] scheduled resume (local $($localNow.ToString('HH:mm')) within $($cap.businessHours))"
                Resume-Capacity -CapacityId $cap.id
                Write-ScaleAction -Row @{
                    CapacityId=$cap.id; CapacityName=$cap.name; SubscriptionId=$cap.subscriptionId; Region=$cap.location
                    Action='Resume'; FromSku=$cap.skuName; ToSku=$cap.skuName
                    Reason="Scheduled business-hours start ($($cap.businessHours) $tz)"
                    CpuPercent=0; HourlyCostDeltaEUR=(Get-SkuHourlyCost $cap.skuName)
                    BaselineSku=$cfg.GlobalMaxSku; ApprovalRequired=$false; Actor='Schedule'
                    CorrelationId=[guid]::NewGuid().ToString()
                } -Config $cfg
            }
            elseif (-not $inHours -and $cap.state -ne 'Paused' -and -not $cap.autoPauseDisabled) {
                Write-Output "[$($cap.name)] scheduled pause (local $($localNow.ToString('HH:mm')) outside $($cap.businessHours))"
                Suspend-Capacity -CapacityId $cap.id
                Write-ScaleAction -Row @{
                    CapacityId=$cap.id; CapacityName=$cap.name; SubscriptionId=$cap.subscriptionId; Region=$cap.location
                    Action='Pause'; FromSku=$cap.skuName; ToSku='Paused'
                    Reason="Scheduled business-hours end ($($cap.businessHours) $tz)"
                    CpuPercent=0; HourlyCostDeltaEUR=-([double](Get-SkuHourlyCost $cap.skuName))
                    BaselineSku=$cfg.GlobalMaxSku; ApprovalRequired=$false; Actor='Schedule'
                    CorrelationId=[guid]::NewGuid().ToString()
                } -Config $cfg
            }
        } catch {
            Write-Warning "[$($cap.name)] schedule error: $_"
        }
    }
    # Re-fetch before next iteration so tag changes take effect within the hour
    Start-Sleep -Seconds (15 * 60)
    if ((Get-Date) -lt $endBy) { $capacities = Get-EnrolledCapacity }
} while ((Get-Date) -lt $endBy)
