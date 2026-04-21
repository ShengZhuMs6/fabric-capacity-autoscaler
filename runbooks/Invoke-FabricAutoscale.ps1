#Requires -Version 7.2
#Requires -Modules FabricOps
<#
.SYNOPSIS
    Fabric Capacity Autoscale — decision engine (throttling-signal edition).

.DESCRIPTION
    Iterates every enrolled capacity and applies the scale/pause rules using
    signals from the Fabric Capacity Metrics semantic model (via Power BI REST
    executeQueries):

      URGENT — Interactive Rejection > 0 for 2 min  →  scale up +2 tiers
      URGENT — Background  Rejection > 0 for 5 min  →  scale up +1 tier
      SUSTAINED — Interactive Delay > 10% for 10 min → scale up +1 tier
      SUSTAINED — CU% > 85% for 10 min              →  scale up +1 tier  (belt & braces)
      RELAX    — CU% < 20% for 10 min AND quiet     →  scale down -1 tier
      IDLE     — CU% < 5% for 12 h at floor         →  pause (approval if ops present)

    Quiet-window guard: scale-DOWN and PAUSE only fire when there is no measurable
    delay/rejection in the short window AND CU% is low. Scale-UP fires immediately —
    users are already being throttled, so a < 10-second PATCH blip is net positive.

    Graceful scale: after PATCH we poll capacity state until Active (timeout 180s)
    and log the duration.

.NOTES
    Triggered every 1 minute by the companion Logic App (webhook). An hourly
    Automation schedule provides a fallback if the Logic App is paused.
#>
[CmdletBinding()]
param([object]$WebhookData = $null)

$ErrorActionPreference = 'Stop'
$VerbosePreference     = 'Continue'
Import-Module FabricOps -Force

Disable-AzContextAutosave -Scope Process | Out-Null
Connect-AzAccount -Identity | Out-Null

$cfg                 = Get-AutomationConfig
$approvalWebhookUrl  = Get-AutomationVariable -Name 'ApprovalWebhookUrl' -ErrorAction SilentlyContinue
$ladder              = Get-SkuLadder
$f32Idx              = $ladder.IndexOf('F32')

$capacities = Get-EnrolledCapacity
Write-Output "Evaluating $($capacities.Count) enrolled capacities…"

foreach ($cap in $capacities) {
    try {
        # Skip paused capacities — handled by schedule runbook or manual resume
        if ($cap.state -eq 'Paused') { Write-Verbose "[$($cap.name)] paused — skip"; continue }

        if (Test-Cooldown -CapacityId $cap.id -CooldownMinutes $cfg.CooldownMinutes) {
            Write-Verbose "[$($cap.name)] in cooldown — skip"
            continue
        }

        # ---- Pull signals from the Capacity Metrics semantic model ----
        $s = Get-CapacitySignals -CapacityName $cap.name -Config $cfg
        if (-not $s) { Write-Verbose "[$($cap.name)] no signals yet — skip"; continue }

        $currentSku = $cap.skuName
        $floor      = if ($cap.minSku) { $cap.minSku } else { $cfg.GlobalMinSku }
        $ceiling    = if ($cap.maxSku) { $cap.maxSku } else { $cfg.GlobalMaxSku }

        $action = $null   # hashtable: Kind, Target, Reason

        # ---- Rule 1 (URGENT): Interactive Rejection → +2 tiers ----
        if ($s.InteractiveRejLast2mMax -gt 0 -and $currentSku -ne $ceiling) {
            $target = Get-NextSku -Current $currentSku -Direction Up -Steps 2 -Floor $floor -Ceiling $ceiling
            if ($target -ne $currentSku) {
                $action = @{ Kind='ScaleUp'; Target=$target
                             Reason="Interactive Rejection $([math]::Round($s.InteractiveRejLast2mMax,1))% in last 2m" }
            }
        }
        # ---- Rule 2 (URGENT): Background Rejection → +1 tier ----
        elseif ($s.BackgroundRejLast5mMax -gt 0 -and $currentSku -ne $ceiling) {
            $target = Get-NextSku -Current $currentSku -Direction Up -Steps 1 -Floor $floor -Ceiling $ceiling
            if ($target -ne $currentSku) {
                $action = @{ Kind='ScaleUp'; Target=$target
                             Reason="Background Rejection $([math]::Round($s.BackgroundRejLast5mMax,1))% in last 5m" }
            }
        }
        # ---- Rule 3 (SUSTAINED): Interactive Delay > 10% ----
        elseif ($s.InteractiveDelayLast2mMax -gt 10 -and $currentSku -ne $ceiling) {
            $target = Get-NextSku -Current $currentSku -Direction Up -Steps 1 -Floor $floor -Ceiling $ceiling
            if ($target -ne $currentSku) {
                $action = @{ Kind='ScaleUp'; Target=$target
                             Reason="Interactive Delay $([math]::Round($s.InteractiveDelayLast2mMax,1))% in last 2m" }
            }
        }
        # ---- Rule 4 (SUSTAINED): CU > 85% (safety net) ----
        elseif ($s.CuLast10mAvg -gt 85 -and $currentSku -ne $ceiling) {
            $target = Get-NextSku -Current $currentSku -Direction Up -Steps 1 -Floor $floor -Ceiling $ceiling
            if ($target -ne $currentSku) {
                $action = @{ Kind='ScaleUp'; Target=$target
                             Reason="CU $([math]::Round($s.CuLast10mAvg))% for 10m" }
            }
        }
        # ---- Rule 5: scale down (quiet window required) ----
        elseif ($s.CuLast10mAvg -lt 20 -and $currentSku -ne $floor) {
            if (-not (Test-CapacityQuiet -Signals $s -IdleMinutes $cfg.ScaleDownRequiresIdleMin)) {
                Write-Verbose "[$($cap.name)] low CU but not quiet — deferring scale-down"
            } else {
                $target = Get-NextSku -Current $currentSku -Direction Down -Steps 1 -Floor $floor -Ceiling $ceiling
                if ($target -ne $currentSku) {
                    $action = @{ Kind='ScaleDown'; Target=$target
                                 Reason="CU $([math]::Round($s.CuLast10mAvg))% for 10m, quiet" }
                }
            }
        }
        # ---- Rule 6: pause at floor when sustained idle ----
        elseif ($currentSku -eq $floor -and -not $cap.autoPauseDisabled) {
            if ($s.CuLast12hMax -lt 5 -and (Test-CapacityQuiet -Signals $s -IdleMinutes 5)) {
                $action = @{ Kind='Pause'; Target='Paused'
                             Reason="Idle $($cfg.IdlePauseHours)h (12h peak CU $([math]::Round($s.CuLast12hMax,1))%)" }
            }
        }

        if (-not $action) { continue }

        # ---- Approval gating ----
        $requiresApproval = $false
        if ($action.Kind -eq 'ScaleUp') {
            $targetIdx = $ladder.IndexOf($action.Target)
            if ($targetIdx -gt $f32Idx) { $requiresApproval = $true }
            $used = Get-DailyScaleUpCount -CapacityId $cap.id
            if ($used -ge $cfg.DailyScaleUpBudget) { $requiresApproval = $true }
        }
        elseif ($action.Kind -eq 'Pause') {
            # Re-check activity at pause moment using the same signals — if any delay/rej present, ask
            if (-not (Test-CapacityQuiet -Signals $s -IdleMinutes 5)) { $requiresApproval = $true }
        }

        $baseLog = @{
            CapacityId          = $cap.id
            CapacityName        = $cap.name
            SubscriptionId      = $cap.subscriptionId
            Region              = $cap.location
            FromSku             = $currentSku
            ToSku               = $action.Target
            Reason              = $action.Reason
            CpuPercent          = [math]::Round($s.CuLast10mAvg, 2)
            InteractiveDelay    = [math]::Round($s.InteractiveDelayLast2mMax, 2)
            InteractiveRejection= [math]::Round($s.InteractiveRejLast2mMax, 2)
            BackgroundRejection = [math]::Round($s.BackgroundRejLast5mMax, 2)
            HourlyCostDeltaEUR  = [math]::Round((Get-SkuHourlyCost $action.Target) - (Get-SkuHourlyCost $currentSku), 2)
            BaselineSku         = $ceiling
            ApprovalRequired    = $requiresApproval
            Actor               = 'Autoscale'
            CorrelationId       = [guid]::NewGuid().ToString()
        }

        if ($requiresApproval) {
            Write-Output "[$($cap.name)] $($action.Kind) $currentSku→$($action.Target) requires approval."
            $cid = Request-ScaleApproval -Capacity $cap -FromSku $currentSku -ToSku $action.Target `
                   -Reason $action.Reason -ApprovalWebhookUrl $approvalWebhookUrl -WebhookUrl $cfg.TeamsWebhookUrl
            $baseLog.Action        = 'ApprovalRequested'
            $baseLog.CorrelationId = $cid
            Write-ScaleAction -Row $baseLog -Config $cfg
            continue
        }

        # ---- Execute (graceful for scale; pause uses Suspend endpoint) ----
        switch ($action.Kind) {
            'ScaleUp' {
                $r = Invoke-GracefulScale -Capacity $cap -TargetSku $action.Target -Direction Up -NotifyUrl $cfg.TeamsWebhookUrl
                _IncrementDailyScaleUpCount -CapacityId $cap.id | Out-Null
                $baseLog.TransitionSeconds = $r.DurationSeconds
                $baseLog.TransitionHealthy = $r.Success
            }
            'ScaleDown' {
                $r = Invoke-GracefulScale -Capacity $cap -TargetSku $action.Target -Direction Down
                $baseLog.TransitionSeconds = $r.DurationSeconds
                $baseLog.TransitionHealthy = $r.Success
            }
            'Pause' {
                Suspend-Capacity -CapacityId $cap.id
            }
        }
        Set-Cooldown -CapacityId $cap.id
        $baseLog.Action = $action.Kind
        Write-ScaleAction -Row $baseLog -Config $cfg
        Write-Output "[$($cap.name)] $($action.Kind) $currentSku → $($action.Target)  ($($action.Reason))"

    } catch {
        Write-Warning "[$($cap.name)] error: $_"
    }
}

Write-Output 'Autoscale pass complete.'
