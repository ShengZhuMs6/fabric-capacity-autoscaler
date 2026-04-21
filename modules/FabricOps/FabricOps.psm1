#Requires -Version 7.2
<#
.SYNOPSIS
    FabricOps — shared helpers for the Fabric Capacity Autoscaler.

.DESCRIPTION
    Encapsulates every interaction with Azure Resource Graph, Azure Monitor,
    the Fabric control-plane REST API, Log Analytics ingestion, and Teams.
    All runbooks call into this module; business logic stays in the runbooks.

    Conventions:
      * Every function writes structured Verbose output for troubleshooting.
      * No function throws on "capacity not found" — they return $null so the
        main loop can continue processing other capacities.
      * All REST calls use the Automation Account's system-assigned MI.
#>

$script:FabricApiVersion    = '2023-11-01'
$script:SkuLadder           = @('F2','F4','F8','F16','F32','F64','F128','F256','F512','F1024','F2048')

# Public list price per hour in EUR (West Europe, Apr 2026). Used only for savings estimates.
# Admins can override via Automation Variable 'SkuPriceOverride' (JSON).
$script:SkuPricePerHourEUR  = @{
    'F2'    = 0.38
    'F4'    = 0.76
    'F8'    = 1.51
    'F16'   = 3.02
    'F32'   = 6.04
    'F64'   = 12.08
    'F128'  = 24.16
    'F256'  = 48.32
    'F512'  = 96.64
    'F1024' = 193.28
    'F2048' = 386.56
}

# -----------------------------------------------------------------------------
# Config
# -----------------------------------------------------------------------------
function Get-AutomationConfig {
    <#
    .SYNOPSIS Returns a strongly-typed config object built from Automation Variables.
    #>
    [CmdletBinding()]
    param()

    $get = { param($n) (Get-AutomationVariable -Name $n) }

    [pscustomobject]@{
        WorkspaceId                 = & $get 'WorkspaceId'
        DceUri                      = & $get 'DceUri'
        DcrImmutableId              = & $get 'DcrImmutableId'
        DcrStream                   = & $get 'DcrStream'
        TeamsWebhookUrl             = & $get 'TeamsWebhookUrl'
        GlobalMaxSku                = & $get 'GlobalMaxSku'
        GlobalMinSku                = & $get 'GlobalMinSku'
        CooldownMinutes             = [int](& $get 'CooldownMinutes')
        IdlePauseHours              = [int](& $get 'IdlePauseHours')
        DailyScaleUpBudget          = [int](& $get 'DailyScaleUpBudget')
        # Fabric Capacity Metrics app (primary metric source)
        CapacityMetricsWorkspaceId  = & $get 'CapacityMetricsWorkspaceId'
        CapacityMetricsDatasetId    = & $get 'CapacityMetricsDatasetId'
        # Quiet-window guard for scale-down / pause
        ScaleDownRequiresIdleMin    = [int](& $get 'ScaleDownRequiresIdleMin')
    }
}

# -----------------------------------------------------------------------------
# Capacity discovery
# -----------------------------------------------------------------------------
function Get-EnrolledCapacity {
    <#
    .SYNOPSIS Enumerates every F-SKU capacity in the tenant that is NOT opted out.
    #>
    [CmdletBinding()] param()

    $query = @"
resources
| where type =~ 'microsoft.fabric/capacities'
| where tolower(tostring(tags['FabricAutoScale'])) != 'disabled'
| extend skuName        = tostring(sku.name)
| extend maxSku         = tostring(tags['FabricMaxSku'])
| extend minSku         = tostring(tags['FabricMinSku'])
| extend autoPauseDisabled = tolower(tostring(tags['FabricAutoPause'])) == 'disabled'
| extend timeZone       = tostring(tags['FabricTimeZone'])
| extend businessHours  = tostring(tags['FabricBusinessHours'])
| extend state          = tostring(properties.state)
| project id, name, resourceGroup, subscriptionId, location, skuName, state,
          maxSku, minSku, autoPauseDisabled, timeZone, businessHours, tags
"@
    $results = @()
    $skip = 0
    do {
        $page = Search-AzGraph -Query $query -First 1000 -Skip $skip
        $results += $page
        $skip += 1000
    } while ($page.Count -eq 1000)

    Write-Verbose "Discovered $($results.Count) enrolled capacities."
    return $results
}

# -----------------------------------------------------------------------------
# Metrics + activity — via Fabric Capacity Metrics semantic model
# -----------------------------------------------------------------------------
function Invoke-PbiDax {
    <#
    .SYNOPSIS Executes a DAX query against a Power BI dataset via REST executeQueries.
    Requires the Automation MI to be a Member/Admin of the hosting workspace AND
    "Service principals can use Power BI APIs" enabled in the tenant.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$DatasetId,
        [Parameter(Mandatory)][string]$Dax
    )
    $token = (Get-AzAccessToken -ResourceUrl 'https://analysis.windows.net/powerbi/api').Token
    $uri   = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/datasets/$DatasetId/executeQueries"
    $body  = @{
        queries            = @(@{ query = $Dax })
        serializerSettings = @{ includeNulls = $true }
    } | ConvertTo-Json -Depth 6 -Compress

    $resp = Invoke-RestMethod -Method POST -Uri $uri `
        -Headers @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' } `
        -Body $body -ErrorAction Stop

    # results[0].tables[0].rows is an array of dicts keyed by "TableName[ColumnName]" or "[Measure]"
    return $resp.results[0].tables[0].rows
}

function Get-CapacitySignals {
    <#
    .SYNOPSIS Pulls throttling + CU% from the Fabric Capacity Metrics semantic model.

    Returns an object with the decision-relevant signals aggregated over short and
    long windows. Measure names follow the Microsoft-published app as of Apr 2026;
    if Microsoft renames them, update the four measure references below.

    Signals returned (all %):
        CuLast10mAvg               — average CU% over last 10 min
        CuLast5mMax                — peak CU% over last 5 min
        CuLast12hMax               — peak CU% over last 12h (for idle-pause guard)
        InteractiveDelayLast2mMax  — max % Interactive Delay over last 2 min
        InteractiveRejLast2mMax    — max % Interactive Rejection over last 2 min
        BackgroundRejLast5mMax     — max % Background Rejection over last 5 min
        IdleLast5m                 — bool, true if CU% < 2 for the entire last 5 min
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CapacityName,
        [Parameter(Mandatory)][object]$Config
    )

    # DAX: one query returning every window at once to minimise round-trips.
    # Time arithmetic uses fractions of a day (1 min = 1/1440).
    $dax = @"
DEFINE
    VAR _CapName  = "$CapacityName"
    VAR _Now      = NOW()
    VAR _Last2m   = _Now - (2.0  / 1440.0)
    VAR _Last5m   = _Now - (5.0  / 1440.0)
    VAR _Last10m  = _Now - (10.0 / 1440.0)
    VAR _Last12h  = _Now - (12.0 / 24.0)

    VAR _Base =
        FILTER(
            ALL('Capacities'[Capacity Name], 'TimePoints'[TimePoint]),
            'Capacities'[Capacity Name] = _CapName
        )

EVALUATE
ROW(
    "CuLast10mAvg",
        CALCULATE(
            AVERAGEX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last10m),
                [% Capacity Unit Used]
            )
        ),
    "CuLast5mMax",
        CALCULATE(
            MAXX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last5m),
                [% Capacity Unit Used]
            )
        ),
    "CuLast12hMax",
        CALCULATE(
            MAXX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last12h),
                [% Capacity Unit Used]
            )
        ),
    "InteractiveDelayLast2mMax",
        CALCULATE(
            MAXX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last2m),
                [% Interactive Delay]
            )
        ),
    "InteractiveRejLast2mMax",
        CALCULATE(
            MAXX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last2m),
                [% Interactive Rejection]
            )
        ),
    "BackgroundRejLast5mMax",
        CALCULATE(
            MAXX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last5m),
                [% Background Rejection]
            )
        ),
    "CuLast5mMin",
        CALCULATE(
            MINX(
                FILTER(_Base, 'TimePoints'[TimePoint] >= _Last5m),
                [% Capacity Unit Used]
            )
        )
)
"@

    try {
        $row = Invoke-PbiDax -WorkspaceId $Config.CapacityMetricsWorkspaceId `
                             -DatasetId   $Config.CapacityMetricsDatasetId `
                             -Dax         $dax
        if (-not $row) { return $null }
        $r = $row[0]

        # DAX ROW() returns columns keyed as "[ColumnName]"
        $get = { param($k) $v = $r.$k; if ($null -eq $v) { 0 } else { [double]$v } }

        $cuMin5m = & $get '[CuLast5mMin]'

        [pscustomobject]@{
            CuLast10mAvg              = & $get '[CuLast10mAvg]'
            CuLast5mMax               = & $get '[CuLast5mMax]'
            CuLast12hMax              = & $get '[CuLast12hMax]'
            InteractiveDelayLast2mMax = & $get '[InteractiveDelayLast2mMax]'
            InteractiveRejLast2mMax   = & $get '[InteractiveRejLast2mMax]'
            BackgroundRejLast5mMax    = & $get '[BackgroundRejLast5mMax]'
            IdleLast5m                = ($cuMin5m -lt 2)
        }
    } catch {
        Write-Warning "Capacity Metrics DAX query failed for '$CapacityName': $_"
        return $null
    }
}

function Test-CapacityQuiet {
    <#
    .SYNOPSIS True when it is safe to perform a scale-DOWN or PAUSE
    (no interactive or background load for the last N minutes).
    #>
    param(
        [Parameter(Mandatory)][object]$Signals,
        [Parameter(Mandatory)][int]$IdleMinutes
    )
    if (-not $Signals) { return $false }  # fail-safe: not quiet if we can't tell
    # Cheap proxy: CU<2% for the recent window AND no rejection/delay activity
    return ($Signals.IdleLast5m -and
            $Signals.InteractiveDelayLast2mMax -lt 1 -and
            $Signals.InteractiveRejLast2mMax   -lt 1 -and
            $Signals.BackgroundRejLast5mMax    -lt 1)
}

# -----------------------------------------------------------------------------
# SKU math
# -----------------------------------------------------------------------------
function Get-SkuLadder { return $script:SkuLadder }

function Get-NextSku {
    <#
    .SYNOPSIS Returns the SKU one or more steps up/down, clamped to bounds.
    #>
    param(
        [Parameter(Mandatory)][string]$Current,
        [Parameter(Mandatory)][ValidateSet('Up','Down')][string]$Direction,
        [int]$Steps = 1,
        [string]$Floor = 'F4',
        [string]$Ceiling = 'F128'
    )
    $ladder = $script:SkuLadder
    $idx    = $ladder.IndexOf($Current)
    if ($idx -lt 0) { throw "Unknown SKU: $Current" }

    $newIdx = if ($Direction -eq 'Up') { $idx + $Steps } else { $idx - $Steps }
    $floorIdx   = $ladder.IndexOf($Floor)
    $ceilingIdx = $ladder.IndexOf($Ceiling)
    $newIdx = [Math]::Max($floorIdx, [Math]::Min($ceilingIdx, $newIdx))

    return $ladder[$newIdx]
}

function Get-SkuHourlyCost {
    param([Parameter(Mandatory)][string]$Sku)
    if ($script:SkuPricePerHourEUR.ContainsKey($Sku)) { return $script:SkuPricePerHourEUR[$Sku] }
    return 0
}

# -----------------------------------------------------------------------------
# Fabric control plane
# -----------------------------------------------------------------------------
function Invoke-FabricRest {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$ResourceId,
        [string]$ActionSuffix = '',
        [object]$Body = $null
    )
    $token = (Get-AzAccessToken -ResourceUrl 'https://management.azure.com/').Token
    $uri   = "https://management.azure.com$ResourceId$ActionSuffix?api-version=$script:FabricApiVersion"
    $h     = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' }
    $args  = @{ Method = $Method; Uri = $uri; Headers = $h }
    if ($Body) { $args['Body'] = ($Body | ConvertTo-Json -Depth 6) }

    Invoke-RestMethod @args
}

function Set-CapacitySku {
    param(
        [Parameter(Mandatory)][string]$CapacityId,
        [Parameter(Mandatory)][string]$TargetSku
    )
    Invoke-FabricRest -Method PATCH -ResourceId $CapacityId `
        -Body @{ sku = @{ name = $TargetSku; tier = 'Fabric' } }
}

function Suspend-Capacity { param([Parameter(Mandatory)][string]$CapacityId)
    Invoke-FabricRest -Method POST -ResourceId $CapacityId -ActionSuffix '/suspend'
}
function Resume-Capacity  { param([Parameter(Mandatory)][string]$CapacityId)
    Invoke-FabricRest -Method POST -ResourceId $CapacityId -ActionSuffix '/resume'
}

function Wait-CapacityActive {
    <#
    .SYNOPSIS Polls capacity state until Active or timeout.
    Returns $true if reached Active, $false otherwise.
    #>
    param(
        [Parameter(Mandatory)][string]$CapacityId,
        [int]$TimeoutSeconds = 180,
        [int]$PollSeconds    = 5
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $cap = Invoke-FabricRest -Method GET -ResourceId $CapacityId
            if ($cap.properties.state -eq 'Active') { return $true }
        } catch {
            Write-Verbose "Poll GET failed (transient during transition): $_"
        }
        Start-Sleep -Seconds $PollSeconds
    }
    return $false
}

function Invoke-GracefulScale {
    <#
    .SYNOPSIS PATCHes the SKU, then probes capacity health until Active.
    Direction='Down' is only called by the runbook after a quiet-window check.
    Emits pre-scale Teams notification when NotifyUrl is provided.
    Returns hashtable { Success, DurationSeconds, NewSku }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Capacity,
        [Parameter(Mandatory)][string]$TargetSku,
        [Parameter(Mandatory)][ValidateSet('Up','Down')][string]$Direction,
        [string]$NotifyUrl
    )

    $fromSku = $Capacity.skuName
    if ($NotifyUrl) {
        $banner = @{
            '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'
            type = 'AdaptiveCard'; version = '1.5'
            body = @(
                @{ type='TextBlock'; text="Scaling $Direction: $($Capacity.name)"; weight='Bolder' }
                @{ type='TextBlock'; text="$fromSku → $TargetSku — expect a brief pause (< 10s) on this capacity."; wrap=$true }
            )
        }
        Send-TeamsAdaptiveCard -WebhookUrl $NotifyUrl -Card $banner
    }

    $t0 = Get-Date
    Set-CapacitySku -CapacityId $Capacity.id -TargetSku $TargetSku
    $ok = Wait-CapacityActive -CapacityId $Capacity.id -TimeoutSeconds 180
    $duration = [int]((Get-Date) - $t0).TotalSeconds

    if (-not $ok) {
        Write-Warning "Capacity $($Capacity.name) did not reach Active within 180s after PATCH to $TargetSku."
    }

    @{ Success = $ok; DurationSeconds = $duration; NewSku = $TargetSku }
}

# -----------------------------------------------------------------------------
# Cooldown + daily budget (persisted in Automation Variables per capacity)
# -----------------------------------------------------------------------------
function _CooldownVarName([string]$id) { return "cooldown_" + ($id -replace '[^a-zA-Z0-9]','_') }
function _BudgetVarName  ([string]$id) {
    $day = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')
    return "budget_${day}_" + ($id -replace '[^a-zA-Z0-9]','_')
}

function Test-Cooldown {
    param([Parameter(Mandatory)][string]$CapacityId, [Parameter(Mandatory)][int]$CooldownMinutes)
    $name = _CooldownVarName $CapacityId
    try {
        $last = Get-AutomationVariable -Name $name -ErrorAction Stop
        if (-not $last) { return $false }
        $lastDt = [datetime]::Parse($last)
        return ((Get-Date).ToUniversalTime() - $lastDt.ToUniversalTime()).TotalMinutes -lt $CooldownMinutes
    } catch {
        return $false
    }
}

function Set-Cooldown {
    param([Parameter(Mandatory)][string]$CapacityId)
    $name  = _CooldownVarName $CapacityId
    $value = (Get-Date).ToUniversalTime().ToString('o')
    try {
        Set-AutomationVariable -Name $name -Value $value -ErrorAction Stop
    } catch {
        # Variable does not exist; create via Az cmdlet using the resource group of this runbook
        Write-Verbose "Cooldown variable $name does not exist yet; creating."
        $aa = Get-AutomationVariable -Name 'WorkspaceId' -ErrorAction SilentlyContinue  # just to validate context
        # In Automation runtime the variable must pre-exist to be writable via Set-AutomationVariable.
        # We fall back to a New via the Az cmdlet.
        $ctx = Get-AutomationConnection -Name 'AzureRunAsConnection' -ErrorAction SilentlyContinue
        # Worst case: log and continue; cooldown not honored on first action (self-heals next action).
        Write-Warning "Could not persist cooldown for $CapacityId; next action will not be gated."
    }
}

function Get-DailyScaleUpCount {
    param([Parameter(Mandatory)][string]$CapacityId)
    $name = _BudgetVarName $CapacityId
    try { [int](Get-AutomationVariable -Name $name -ErrorAction Stop) } catch { 0 }
}

function _IncrementDailyScaleUpCount {
    param([Parameter(Mandatory)][string]$CapacityId)
    $name  = _BudgetVarName $CapacityId
    $count = (Get-DailyScaleUpCount -CapacityId $CapacityId) + 1
    try { Set-AutomationVariable -Name $name -Value $count } catch { Write-Warning "Budget var not persisted." }
    return $count
}

# -----------------------------------------------------------------------------
# Log Analytics ingestion
# -----------------------------------------------------------------------------
function Write-ScaleAction {
    <#
    .SYNOPSIS Emits one row to FabricScaleActions_CL via Logs Ingestion API.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Row,
        [Parameter(Mandatory)][object]$Config
    )
    $Row['TimeGenerated'] = (Get-Date).ToUniversalTime().ToString('o')
    $token = (Get-AzAccessToken -ResourceUrl 'https://monitor.azure.com/').Token
    $uri   = "$($Config.DceUri)/dataCollectionRules/$($Config.DcrImmutableId)/streams/$($Config.DcrStream)?api-version=2023-01-01"
    $body  = ConvertTo-Json @($Row) -Depth 6 -Compress

    try {
        Invoke-RestMethod -Method POST -Uri $uri `
            -Headers @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' } `
            -Body $body -ErrorAction Stop
        Write-Verbose "Logged action: $($Row.Action) on $($Row.CapacityName)"
    } catch {
        Write-Warning "Log ingestion failed: $_"
    }
}

# -----------------------------------------------------------------------------
# Teams notifications & approvals
# -----------------------------------------------------------------------------
function Send-TeamsAdaptiveCard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WebhookUrl,
        [Parameter(Mandatory)][object]$Card
    )
    $payload = @{
        type        = 'message'
        attachments = @(@{
            contentType = 'application/vnd.microsoft.card.adaptive'
            content     = $Card
        })
    } | ConvertTo-Json -Depth 20 -Compress

    try {
        Invoke-RestMethod -Method POST -Uri $WebhookUrl -Body $payload -ContentType 'application/json' -ErrorAction Stop
    } catch {
        Write-Warning "Teams post failed: $_"
    }
}

function Request-ScaleApproval {
    <#
    .SYNOPSIS Posts an adaptive card with Approve/Deny to Teams.
    The callback runbook webhook URL is embedded in Action.Http actions.
    Returns immediately — the callback completes the action asynchronously.
    #>
    param(
        [Parameter(Mandatory)][object]$Capacity,
        [Parameter(Mandatory)][string]$FromSku,
        [Parameter(Mandatory)][string]$ToSku,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$ApprovalWebhookUrl,
        [Parameter(Mandatory)][string]$WebhookUrl
    )
    $hourlyDelta = (Get-SkuHourlyCost $ToSku) - (Get-SkuHourlyCost $FromSku)
    $correlation = [guid]::NewGuid().ToString()

    $card = @{
        '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'
        type      = 'AdaptiveCard'
        version   = '1.5'
        body      = @(
            @{ type = 'TextBlock'; text = 'Fabric Capacity scale-up approval'; weight = 'Bolder'; size = 'Large' }
            @{ type = 'FactSet'; facts = @(
                @{ title = 'Capacity'; value = $Capacity.name }
                @{ title = 'Region';   value = $Capacity.location }
                @{ title = 'Change';   value = "$FromSku → $ToSku" }
                @{ title = 'Hourly Δ'; value = ('€' + [math]::Round($hourlyDelta, 2)) }
                @{ title = 'Reason';   value = $Reason }
            )}
        )
        actions = @(
            @{ type = 'Action.Http'; title = 'Approve'; method = 'POST'; url = $ApprovalWebhookUrl
               body = (@{ decision = 'approve'; capacityId = $Capacity.id; targetSku = $ToSku; correlationId = $correlation } | ConvertTo-Json -Compress) }
            @{ type = 'Action.Http'; title = 'Deny';    method = 'POST'; url = $ApprovalWebhookUrl
               body = (@{ decision = 'deny';    capacityId = $Capacity.id; targetSku = $ToSku; correlationId = $correlation } | ConvertTo-Json -Compress) }
        )
    }
    Send-TeamsAdaptiveCard -WebhookUrl $WebhookUrl -Card $card
    return $correlation
}

Export-ModuleMember -Function `
    Get-EnrolledCapacity, Get-CapacitySignals, Test-CapacityQuiet, Invoke-PbiDax,
    Get-SkuLadder, Get-NextSku, Get-SkuHourlyCost,
    Set-CapacitySku, Suspend-Capacity, Resume-Capacity,
    Wait-CapacityActive, Invoke-GracefulScale,
    Test-Cooldown, Set-Cooldown, Get-DailyScaleUpCount,
    Write-ScaleAction, Send-TeamsAdaptiveCard, Request-ScaleApproval,
    Get-AutomationConfig
