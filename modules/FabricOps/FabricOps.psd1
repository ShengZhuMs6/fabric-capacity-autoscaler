@{
    RootModule        = 'FabricOps.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = 'a7c5b1e4-4d3b-4d7e-a9f2-0e2b9f6c3a11'
    Author            = 'Fabric Platform Team'
    Description       = 'Shared helpers for the Fabric Capacity Autoscaler.'
    PowerShellVersion = '7.2'
    RequiredModules   = @(
        'Az.Accounts',
        'Az.Resources',
        'Az.ResourceGraph',
        'Az.Monitor',
        'Az.Automation'
    )
    FunctionsToExport = @(
        'Get-EnrolledCapacity',
        'Get-CapacityMetric',
        'Get-CapacityActivity',
        'Get-SkuLadder',
        'Get-NextSku',
        'Get-SkuHourlyCost',
        'Set-CapacitySku',
        'Suspend-Capacity',
        'Resume-Capacity',
        'Test-Cooldown',
        'Set-Cooldown',
        'Get-DailyScaleUpCount',
        'Write-ScaleAction',
        'Send-TeamsAdaptiveCard',
        'Request-ScaleApproval',
        'Get-AutomationConfig'
    )
}
