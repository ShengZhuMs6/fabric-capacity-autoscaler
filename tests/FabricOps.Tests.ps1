#Requires -Modules Pester
<#
    Pester tests for pure logic in FabricOps — runs in CI without any Azure
    dependencies. Covers SKU math (the most bug-prone part).
#>
BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '../modules/FabricOps/FabricOps.psm1'
    Import-Module $modulePath -Force -DisableNameChecking
}

Describe 'Get-NextSku' {
    Context 'Scale up one step' {
        It 'F8 up 1 = F16'          { Get-NextSku -Current 'F8'   -Direction Up -Steps 1 | Should -Be 'F16' }
        It 'F64 up 2 = F256'        { Get-NextSku -Current 'F64'  -Direction Up -Steps 2 | Should -Be 'F256' }
        It 'clamps at default F128' { Get-NextSku -Current 'F64'  -Direction Up -Steps 2 -Ceiling 'F128' | Should -Be 'F128' }
        It 'respects custom ceiling'{ Get-NextSku -Current 'F32'  -Direction Up -Steps 5 -Ceiling 'F64'  | Should -Be 'F64' }
    }
    Context 'Scale down' {
        It 'F16 down 1 = F8'          { Get-NextSku -Current 'F16' -Direction Down -Steps 1 | Should -Be 'F8' }
        It 'clamps at default F4'     { Get-NextSku -Current 'F4'  -Direction Down -Steps 1 -Floor 'F4' | Should -Be 'F4' }
        It 'respects custom floor F8' { Get-NextSku -Current 'F16' -Direction Down -Steps 5 -Floor 'F8' | Should -Be 'F8' }
    }
    Context 'Error cases' {
        It 'throws on unknown SKU' { { Get-NextSku -Current 'F17' -Direction Up } | Should -Throw }
    }
}

Describe 'Get-SkuHourlyCost' {
    It 'F8  returns 1.51'   { Get-SkuHourlyCost 'F8'   | Should -Be 1.51 }
    It 'F64 returns 12.08'  { Get-SkuHourlyCost 'F64'  | Should -Be 12.08 }
    It 'unknown SKU returns 0' { Get-SkuHourlyCost 'Fxyz' | Should -Be 0 }
    It 'F128 is 2x F64' {
        (Get-SkuHourlyCost 'F128') | Should -BeGreaterThan (Get-SkuHourlyCost 'F64')
    }
}

Describe 'Get-SkuLadder' {
    It 'starts at F2' { (Get-SkuLadder)[0] | Should -Be 'F2' }
    It 'contains F128' { (Get-SkuLadder) -contains 'F128' | Should -Be $true }
    It 'is strictly doubling order' {
        $ladder = Get-SkuLadder
        for ($i = 1; $i -lt $ladder.Count; $i++) {
            $prev = [int]($ladder[$i-1] -replace 'F','')
            $curr = [int]($ladder[$i]   -replace 'F','')
            ($curr / $prev) | Should -Be 2
        }
    }
}

Describe 'Test-CapacityQuiet' {
    It 'returns false when signals null' {
        Test-CapacityQuiet -Signals $null -IdleMinutes 5 | Should -Be $false
    }
    It 'returns true when all signals idle' {
        $s = [pscustomobject]@{
            IdleLast5m                = $true
            InteractiveDelayLast2mMax = 0.0
            InteractiveRejLast2mMax   = 0.0
            BackgroundRejLast5mMax    = 0.0
        }
        Test-CapacityQuiet -Signals $s -IdleMinutes 5 | Should -Be $true
    }
    It 'returns false when rejection present' {
        $s = [pscustomobject]@{
            IdleLast5m                = $true
            InteractiveDelayLast2mMax = 0.0
            InteractiveRejLast2mMax   = 3.0
            BackgroundRejLast5mMax    = 0.0
        }
        Test-CapacityQuiet -Signals $s -IdleMinutes 5 | Should -Be $false
    }
    It 'returns false when CU not idle' {
        $s = [pscustomobject]@{
            IdleLast5m                = $false
            InteractiveDelayLast2mMax = 0.0
            InteractiveRejLast2mMax   = 0.0
            BackgroundRejLast5mMax    = 0.0
        }
        Test-CapacityQuiet -Signals $s -IdleMinutes 5 | Should -Be $false
    }
}
