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

Describe 'Add-AppTimeOnline' {
    $t = 1795864800000
    It 'counts an app once per update even when two programs share its name' {
        $today = @{}
        $apps = @(@{ name = 'Microsoft Edge WebView2'; exe = 'msedgewebview2'; conns = 2 }, @{ name = 'Microsoft Edge WebView2'; exe = 'msedgewebview2'; conns = 3 })
        Add-AppTimeOnline $today $apps 5 $t 50000
        $today['Microsoft Edge WebView2'].seconds | Should Be 5
        $today['Microsoft Edge WebView2'].peakConns | Should Be 5
    }
    It 'adds to the time already counted today' {
        $today = @{ 'Spotify' = @{ seconds = 100.0; firstSeen = 1; lastSeen = 2; peakConns = 1; exe = 'Spotify' } }
        Add-AppTimeOnline $today @(@{ name = 'Spotify'; exe = 'Spotify'; conns = 1 }) 5 $t 50000
        $today['Spotify'].seconds | Should Be 105; $today['Spotify'].firstSeen | Should Be 1; $today['Spotify'].lastSeen | Should Be $t
    }
    It 'never counts more time than the day has had' {
        $today = @{ 'Spotify' = @{ seconds = 49998.0; firstSeen = 1; lastSeen = 2; peakConns = 1; exe = 'Spotify' } }
        Add-AppTimeOnline $today @(@{ name = 'Spotify'; exe = 'Spotify'; conns = 1 }) 5 $t 50000
        $today['Spotify'].seconds | Should Be 50000
    }
}

Describe 'Repair-AppTimeOnline' {
    $noon = ([DateTimeOffset][datetime]'2026-11-28 12:01').ToUnixTimeMilliseconds()
    It 'cuts a time that is longer than midnight-to-last-seen' {
        $daily = @{ '2026-11-28' = @{ 'loggy3-gui' = @{ seconds = 84600.0; firstSeen = 0; lastSeen = $noon; peakConns = 3; exe = 'loggy3-gui' } } }
        Repair-AppTimeOnline $daily
        $daily['2026-11-28']['loggy3-gui'].seconds | Should Be 43260
    }
    It 'leaves believable times alone' {
        $daily = @{ '2026-11-28' = @{ 'Spotify' = @{ seconds = 3600.0; firstSeen = 0; lastSeen = $noon; peakConns = 1; exe = 'Spotify' } } }
        Repair-AppTimeOnline $daily
        $daily['2026-11-28']['Spotify'].seconds | Should Be 3600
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
