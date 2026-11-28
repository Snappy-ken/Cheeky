# Tests for the "start counting from" date and which past days of Windows' per-app records to load.
# Run: Invoke-Pester -Script .\tests\apps.Tests.ps1   (Pester 3.4, Windows PowerShell 5.1)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
. (Join-Path $root 'common.ps1')
. (Join-Path $root 'apps.ps1')

Describe 'Get-DataSince' {
    It 'is the earliest possible date when the data was never reset' {
        Get-DataSince (Join-Path $TestDrive 'none') | Should Be ([DateTime]::MinValue)
    }
    It 'reads the reset date' {
        $d = Join-Path $TestDrive 'a'; $null = New-Item -ItemType Directory $d
        Set-Content (Join-Path $d 'reset.json') '{"since":"2026-11-28"}'
        Get-DataSince $d | Should Be ([datetime]'2026-11-28')
    }
    It 'ignores a damaged reset file' {
        $d = Join-Path $TestDrive 'b'; $null = New-Item -ItemType Directory $d
        Set-Content (Join-Path $d 'reset.json') '{"since":"soon"}'
        Get-DataSince $d | Should Be ([DateTime]::MinValue)
    }
}

Describe 'Get-HistoryDaysToFill' {
    $today = [datetime]'2026-11-28'
    It 'loads the 60 days Windows keeps when there was no reset' {
        $d = @(Get-HistoryDaysToFill $today ([DateTime]::MinValue))
        $d.Count | Should Be 60
        $d[0] | Should Be '2026-11-27'; $d[59] | Should Be '2026-09-29'
    }
    It 'loads nothing from before a reset made today' {
        @(Get-HistoryDaysToFill $today $today).Count | Should Be 0
    }
    It 'loads only the days since the reset' {
        (@(Get-HistoryDaysToFill $today ([datetime]'2026-11-25')) -join ',') | Should Be '2026-11-27,2026-11-26,2026-11-25'
    }
}
