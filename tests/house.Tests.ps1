# Tests for house.ps1 - whole-house usage from the router's fibre counter, and the FUP cycle.
# Run: Invoke-Pester -Script .\tests\house.Tests.ps1   (Pester 3.4, Windows PowerShell 5.1)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
. (Join-Path $root 'common.ps1')
. (Join-Path $root 'house.ps1')

function Get-TestMs([string]$Local) { ([DateTimeOffset][datetime]::Parse($Local)).ToUnixTimeMilliseconds() }

Describe 'Get-CycleStart' {
    It 'starts today when today is the cycle day' {
        Get-CycleStart ([datetime]'2026-11-28 12:00') 28 | Should Be ([datetime]'2026-11-28')
    }
    It 'starts at midnight on the cycle day itself' {
        Get-CycleStart ([datetime]'2026-11-28 00:00') 28 | Should Be ([datetime]'2026-11-28')
    }
    It 'goes back to last month the day before the cycle day' {
        Get-CycleStart ([datetime]'2026-11-27 23:59') 28 | Should Be ([datetime]'2026-10-28')
    }
    It 'goes back across the new year' {
        Get-CycleStart ([datetime]'2026-01-05 08:00') 28 | Should Be ([datetime]'2025-12-28')
    }
}

Describe 'Split-IntervalByDay' {
    It 'splits an interval across midnight by time' {
        $s = @(Split-IntervalByDay ([datetime]'2026-11-27 23:00') ([datetime]'2026-11-28 01:00'))
        $s.Count | Should Be 2
        $s[0].day | Should Be '2026-11-27'; $s[0].frac | Should Be 0.5
        $s[1].day | Should Be '2026-11-28'; $s[1].frac | Should Be 0.5
    }
    It 'spreads a long gap over every day it covers' {
        $s = @(Split-IntervalByDay ([datetime]'2026-11-26 12:00') ([datetime]'2026-11-28 12:00'))
        ($s | ForEach-Object { "$($_.day)=$($_.frac)" }) -join ' ' | Should Be '2026-11-26=0.25 2026-11-27=0.5 2026-11-28=0.25'
    }
    It 'gives nothing to a day the interval only touches at midnight' {
        $s = @(Split-IntervalByDay ([datetime]'2026-11-27 18:00') ([datetime]'2026-11-28 00:00'))
        $s.Count | Should Be 1
        $s[0].day | Should Be '2026-11-27'; $s[0].frac | Should Be 1
    }
    It 'puts a zero or backwards interval on the end day' {
        $s = @(Split-IntervalByDay ([datetime]'2026-11-28 10:00') ([datetime]'2026-11-28 09:00'))
        $s.Count | Should Be 1
        $s[0].day | Should Be '2026-11-28'; $s[0].frac | Should Be 1
    }
}

Describe 'Add-HouseUsage' {
    It 'adds bytes to each day in proportion to time' {
        $d = @{}
        Add-HouseUsage $d ([datetime]'2026-11-27 23:00') ([datetime]'2026-11-28 01:00') 1000 500 100 50
        $d['2026-11-27'].rx | Should Be 500; $d['2026-11-27'].tx | Should Be 250
        $d['2026-11-28'].lrx | Should Be 50; $d['2026-11-28'].ltx | Should Be 25
    }
    It 'adds to what a day already has' {
        $d = @{ '2026-11-28' = @{ rx = 10.0; tx = 1.0; lrx = 0.0; ltx = 0.0 } }
        Add-HouseUsage $d ([datetime]'2026-11-28 10:00') ([datetime]'2026-11-28 10:00:02') 100 0 0 0
        $d['2026-11-28'].rx | Should Be 110
        $d['2026-11-28'].tx | Should Be 1
    }
}

Describe 'Step-HouseCounter' {
    $t0 = Get-TestMs '2026-11-28 12:00'
    $boot = Get-TestMs '2026-11-28 10:23'
    It 'returns the growth when the router has not restarted' {
        $d = Step-HouseCounter @{ rx = 1000; tx = 400; time = $t0; boot = $boot } @{ rx = 1600; tx = 500; time = $t0 + 2000; boot = $boot }
        $d.rx | Should Be 600; $d.tx | Should Be 100; $d.reset | Should Be $false
    }
    It 'ignores one reading where the counter went down without a restart (a misread)' {
        $d = Step-HouseCounter @{ rx = 9e9; tx = 900; time = $t0; boot = $boot } @{ rx = 9e9 - 4294967296; tx = 950; time = $t0 + 2000; boot = $boot } 0
        $d.glitch | Should Be $true; $d.reset | Should Be $false; $d.rx | Should Be 0; $d.tx | Should Be 0
    }
    It 'accepts a drop that keeps showing up as the counter starting again' {
        $d = Step-HouseCounter @{ rx = 5000; tx = 900; time = $t0; boot = $null } @{ rx = 200; tx = 50; time = $t0 + 6000; boot = $null } 2
        $d.rx | Should Be 200; $d.tx | Should Be 50; $d.reset | Should Be $true; $d.lost | Should Be $false
    }
    It 'counts from zero straight away when the router uptime shows a restart' {
        $d = Step-HouseCounter @{ rx = 5000; tx = 900; time = $t0; boot = $boot } @{ rx = 200; tx = 50; time = $t0 + 2000; boot = $t0 + 500 } 0
        $d.reset | Should Be $true; $d.rx | Should Be 200; $d.tx | Should Be 50
    }
    It 'treats a 30-minute silence with the same boot as plain growth' {
        $d = Step-HouseCounter @{ rx = 1e9; tx = 1e8; time = $t0; boot = $boot } @{ rx = 3e9; tx = 2e8; time = $t0 + 1800000; boot = $boot + 2000 }
        $d.rx | Should Be 2e9; $d.reset | Should Be $false; $d.lost | Should Be $false
    }
    It 'notices a restart while nobody was reading, even if the counter grew past the old value' {
        $d = Step-HouseCounter @{ rx = 9e9; tx = 1e9; time = $t0; boot = $boot } @{ rx = 12e9; tx = 2e9; time = $t0 + 10800000; boot = $t0 + 3600000 }
        $d.reset | Should Be $true; $d.lost | Should Be $true
        $d.rx | Should Be 12e9; $d.tx | Should Be 2e9
    }
    It 'does not call a restart lost when it was seen within two minutes' {
        $d = Step-HouseCounter @{ rx = 5000; tx = 900; time = $t0; boot = $boot } @{ rx = 100; tx = 10; time = $t0 + 4000; boot = $t0 + 1000 }
        $d.reset | Should Be $true; $d.lost | Should Be $false
    }
    It 'calls a restart lost when the boot time is unknown and the gap is long' {
        $d = Step-HouseCounter @{ rx = 5000; tx = 900; time = $t0; boot = $null } @{ rx = 100; tx = 10; time = $t0 + 3600000; boot = $null } 2
        $d.reset | Should Be $true; $d.lost | Should Be $true
    }
    It 'ignores an impossible jump' {
        $d = Step-HouseCounter @{ rx = 1000; tx = 0; time = $t0; boot = $boot } @{ rx = 1000 + 4294967296; tx = 0; time = $t0 + 2000; boot = $boot } 0
        $d.glitch | Should Be $true; $d.rx | Should Be 0; $d.tx | Should Be 0
    }
    It 'moves past a jump that keeps showing up without counting it' {
        $d = Step-HouseCounter @{ rx = 1000; tx = 0; time = $t0; boot = $boot } @{ rx = 1000 + 4294967296; tx = 0; time = $t0 + 6000; boot = $boot } 2
        $d.reset | Should Be $true; $d.glitch | Should Be $false; $d.rx | Should Be 0; $d.tx | Should Be 0
    }
}

Describe 'Update-HouseState' {
    $t = Get-TestMs '2026-11-28 14:00'
    $boot = Get-TestMs '2026-11-28 10:23'
    $io = @{ resp = 0.0; req = 0.0; n = 0 }
    function New-House { @{ days = @{}; last = @{ rx = 1e9; tx = 1e8; time = $t; boot = $boot }; since = $t - 3600000; lost = @() } }
    function New-Run { @{ strikes = 0; lap = @{ rx = 5e9; tx = 1e9 }; io = $io; lastTry = $t; lastGood = $t; lastFail = $null } }
    It "counts what the house used since the last reading, and this laptop's part" {
        $h = New-House; $r = New-Run
        $o = Update-HouseState $h $r @{ rx = 1.01e9; tx = 1.002e8; time = $t + 2000; boot = $boot } @{ rx = 5.002e9; tx = 1.0001e9 } $io $null
        $o.counted | Should Be $true; $o.rx | Should Be 1e7; $o.tx | Should Be 2e5; $o.lrx | Should Be 2e6; $o.ltx | Should Be 1e5
        $h.days['2026-11-28'].rx | Should Be 1e7; $h.days['2026-11-28'].lrx | Should Be 2e6
        $h.last.rx | Should Be 1.01e9
        $o.sample.down | Should Be 5e6
    }
    It "checks the router's uptime at once when the count drops, so a restart is counted only once" {
        $h = New-House; $r = New-Run; $newBoot = $t + 1000
        $o1 = Update-HouseState $h $r @{ rx = 1e6; tx = 1e5; time = $t + 2000; boot = $boot } $null $io { $newBoot }
        $o1.reset | Should Be $true; $o1.rx | Should Be 1e6
        $o2 = Update-HouseState $h $r @{ rx = 3e6; tx = 2e5; time = $t + 4000; boot = $newBoot } $null $io { $newBoot }
        $o2.reset | Should Be $false; $o2.rx | Should Be 2e6
        $h.days['2026-11-28'].rx | Should Be 3e6
    }
    It 'keeps the last good reading after a misread' {
        $h = New-House; $r = New-Run
        $o = Update-HouseState $h $r @{ rx = 5e8; tx = 1e8; time = $t + 2000; boot = $boot } $null $io { $boot }
        $o.counted | Should Be $false; $r.strikes | Should Be 1; $h.last.rx | Should Be 1e9
    }
    It 'does not report a restart as uncounted when the dashboard was watching the whole time' {
        $h = New-House; $r = New-Run; $r.lastTry = $t + 250000; $r.lastFail = $t + 250000
        $o = Update-HouseState $h $r @{ rx = 5e6; tx = 1e5; time = $t + 260000; boot = $t + 200000 } $null $io $null
        $o.reset | Should Be $true; $o.lost | Should Be $false; @($h.lost).Count | Should Be 0
    }
    It 'reports the gap as uncounted when the router restarted while the laptop was asleep' {
        $h = New-House; $r = New-Run
        $o = Update-HouseState $h $r @{ rx = 5e6; tx = 1e5; time = $t + 28800000; boot = $t + 7200000 } $null $io $null
        $o.lost | Should Be $true; @($h.lost).Count | Should Be 1
        $h.lost[0].from | Should Be $t; $h.lost[0].to | Should Be ($t + 7200000)
    }
    It "gives this laptop no share for a stretch when the router couldn't be reached (it may have been away)" {
        $h = New-House; $r = New-Run; $r.lastTry = $t + 50000; $r.lastFail = $t + 50000
        $o = Update-HouseState $h $r @{ rx = 2e9; tx = 1e8; time = $t + 60000; boot = $boot } @{ rx = 8e9; tx = 1e9 } $io $null
        $o.rx | Should Be 1e9; $o.lrx | Should Be 0
        $h.days['2026-11-28'].lrx | Should Be 0
    }
    It 'starts counting from the first reading ever' {
        $h = @{ days = @{}; last = $null; since = $null; lost = @() }; $r = New-Run
        $o = Update-HouseState $h $r @{ rx = 7e9; tx = 1e9; time = $t; boot = $boot } $null $io $null
        $o.counted | Should Be $false; $h.since | Should Be $t; $h.last.rx | Should Be 7e9
    }
}

Describe 'Get-LaptopShare' {
    $io0 = @{ resp = 0.0; req = 0.0; n = 0 }
    It 'is the adapter growth when the dashboard fetched nothing from the router' {
        $s = Get-LaptopShare @{ rx = 1000000; tx = 200000 } @{ rx = 1100000; tx = 210000 } $io0 $io0 500000 50000
        $s.rx | Should Be 100000; $s.tx | Should Be 10000
    }
    It "takes off at least the bytes of the dashboard's own router pages" {
        $s = Get-LaptopShare @{ rx = 1000000; tx = 200000 } @{ rx = 1100000; tx = 210000 } $io0 @{ resp = 31762.0; req = 400.0; n = 1 } 500000 50000
        $s.rx | Should BeLessThan (100000 - 31762)
        $s.rx | Should BeGreaterThan 0
    }
    It 'is never below zero' {
        $s = Get-LaptopShare @{ rx = 1000000; tx = 200000 } @{ rx = 1010000; tx = 200100 } $io0 @{ resp = 31762.0; req = 400.0; n = 1 } 500000 50000
        $s.rx | Should Be 0; $s.tx | Should Be 0
    }
    It 'is never more than the whole house' {
        $s = Get-LaptopShare @{ rx = 0; tx = 0 } @{ rx = 900000; tx = 90000 } $io0 $io0 500000 50000
        $s.rx | Should Be 500000; $s.tx | Should Be 50000
    }
    It 'is zero when the adapter counter restarted' {
        $s = Get-LaptopShare @{ rx = 9000000; tx = 900000 } @{ rx = 1000; tx = 100 } $io0 $io0 500000 50000
        $s.rx | Should Be 0; $s.tx | Should Be 0
    }
    It 'works with real-size counters past 4 GB' {
        $s = Get-LaptopShare @{ rx = 9e9; tx = 3e9 } @{ rx = 9e9 + 6e9; tx = 3e9 + 1e9 } $io0 $io0 8e9 2e9
        $s.rx | Should Be 6e9; $s.tx | Should Be 1e9
    }
    It 'is zero without an earlier adapter reading' {
        $s = Get-LaptopShare $null @{ rx = 1000; tx = 100 } $io0 $io0 500000 50000
        $s.rx | Should Be 0; $s.tx | Should Be 0
    }
}

Describe 'Get-FupSummary' {
    $set = @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = $null }
    $days = @{
        '2026-11-27' = @{ rx = 999e9; tx = 0.0; lrx = 0.0; ltx = 0.0 }        # previous cycle
        '2026-11-28' = @{ rx = 300e9; tx = 100e9; lrx = 50e9; ltx = 10e9 }
    }
    $now = [datetime]'2026-12-08 00:00'
    It 'adds up this cycle only and works out what is left' {
        $s = Get-FupSummary $days $set $now
        $s.counted | Should Be 400e9; $s.used | Should Be 400e9
        $s.usedRx | Should Be 300e9; $s.usedTx | Should Be 100e9
        $s.limit | Should Be 1500e9; $s.remaining | Should Be 1100e9
        [math]::Round($s.pct, 2) | Should Be 26.67
    }
    It 'splits this laptop from everyone else' {
        $s = Get-FupSummary $days $set $now
        $s.laptop | Should Be 60e9; $s.others | Should Be 340e9
    }
    It 'knows the cycle dates' {
        $s = Get-FupSummary $days $set $now
        $s.cycleStart | Should Be '2026-11-28'; $s.cycleEnd | Should Be '2026-12-28'
        $s.daysTotal | Should Be 30; $s.daysElapsed | Should Be 10; $s.daysLeft | Should Be 20
        $s.resetAt | Should Be (Get-TestMs '2026-12-28 00:00')
    }
    It 'works out the pace and a safe amount per day' {
        $s = Get-FupSummary $days $set $now
        $s.avgPerDay | Should Be 40e9; $s.safePerDay | Should Be 55e9
        $s.projected | Should Be 1200e9; $s.hitAt | Should BeNullOrEmpty
    }
    It 'says when the FUP will run out at this pace' {
        $s = Get-FupSummary @{ '2026-11-28' = @{ rx = 600e9; tx = 0.0; lrx = 0.0; ltx = 0.0 } } $set $now
        $s.projected | Should Be 1800e9
        $s.hitAt | Should Be (Get-TestMs '2026-12-23 00:00')
    }
    It 'counts part days when working out the pace' {
        $s = Get-FupSummary $days $set ([datetime]'2026-11-30 12:00')
        $s.avgPerDay | Should Be 160e9
    }
    It 'does not double the pace in the first hours of a cycle' {
        $s = Get-FupSummary $days $set ([datetime]'2026-11-28 12:00')
        $s.avgPerDay | Should Be 400e9
    }
    It 'measures the pace from when counting began, not from the start of the cycle' {
        $s = Get-FupSummary @{ '2026-12-01' = @{ rx = 30e9; tx = 0.0; lrx = 0.0; ltx = 0.0 } } $set ([datetime]'2026-12-03 00:00') (Get-TestMs '2026-12-01 00:00')
        $s.avgPerDay | Should Be 15e9
        $s.paceReady | Should Be $true
    }
    It "measures the pace over the whole cycle once Safaricom's figure is in" {
        $adj = @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = @{ cycle = '2026-11-28'; bytes = 20e9 } }
        $s = Get-FupSummary @{ '2026-12-01' = @{ rx = 30e9; tx = 0.0; lrx = 0.0; ltx = 0.0 } } $adj ([datetime]'2026-12-03 00:00') (Get-TestMs '2026-12-01 00:00')
        $s.avgPerDay | Should Be 10e9
    }
    It 'holds back the forecast until a full day has been counted' {
        $s = Get-FupSummary $days $set ([datetime]'2026-11-28 13:00') (Get-TestMs '2026-11-28 12:00')
        $s.paceReady | Should Be $false
        $s.hitAt | Should BeNullOrEmpty
        $s.projected | Should BeNullOrEmpty
    }
    It 'counts only downloads when uploads are switched off' {
        $s = Get-FupSummary $days @{ limitGB = 1500; cycleDay = 28; countUpload = $false; adjust = $null } $now
        $s.counted | Should Be 300e9; $s.laptop | Should Be 50e9; $s.others | Should Be 250e9
    }
    It 'applies a correction made in this cycle' {
        $s = Get-FupSummary $days @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = @{ cycle = '2026-11-28'; bytes = 50e9 } } $now
        $s.used | Should Be 450e9; $s.counted | Should Be 400e9; $s.adjust | Should Be 50e9
    }
    It 'ignores a correction from an earlier cycle' {
        $s = Get-FupSummary $days @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = @{ cycle = '2026-10-28'; bytes = 50e9 } } $now
        $s.used | Should Be 400e9; $s.adjust | Should Be 0
    }
    It 'never shows less than nothing used' {
        $s = Get-FupSummary $days @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = @{ cycle = '2026-11-28'; bytes = -1e15 } } $now
        $s.used | Should Be 0; $s.remaining | Should Be 1500e9
    }
    It 'lists every day of the cycle so far, with empty days as zero' {
        $s = Get-FupSummary $days $set $now
        @($s.days).Count | Should Be 11
        $s.days[0].day | Should Be '2026-11-28'; $s.days[0].rx | Should Be 300e9
        $s.days[10].day | Should Be '2026-12-08'; $s.days[10].rx | Should Be 0
    }
}

Describe 'Format-GB' {
    It 'writes sizes the way the FUP is sold (1 TB = 1000 GB)' {
        Format-GB 1.5e12 | Should Be '1.5 TB'
        Format-GB 450e9 | Should Be '450 GB'
        Format-GB 55.5e9 | Should Be '55.5 GB'
        Format-GB 1.37e9 | Should Be '1.37 GB'
        Format-GB 0 | Should Be '0 GB'
    }
}

Describe 'Get-FupAlertLevels' {
    It 'returns only levels not yet announced' {
        $a = @(Get-FupAlertLevels 92 @(75))
        $a.Count | Should Be 1; $a[0] | Should Be 90
    }
    It 'returns every level crossed at once' {
        (@(Get-FupAlertLevels 100 @()) -join ',') | Should Be '75,90,100'
    }
    It 'returns nothing below 75%' {
        @(Get-FupAlertLevels 50 @()).Count | Should Be 0
    }
}

Describe 'ConvertTo-FupSettings' {
    $cur = @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = $null }
    It 'refuses a cycle day after the 28th' {
        { ConvertTo-FupSettings ([pscustomobject]@{ cycleDay = 31 }) $cur 0 '2026-11-28' } | Should Throw '1 to 28'
    }
    It 'refuses a negative used amount' {
        { ConvertTo-FupSettings ([pscustomobject]@{ usedGB = -5 }) $cur 0 '2026-11-28' } | Should Throw 'Used so far'
    }
    It 'refuses a limit that is not a number' {
        { ConvertTo-FupSettings ([pscustomobject]@{ limitGB = 'abc' }) $cur 0 '2026-11-28' } | Should Throw 'FUP size'
    }
    It 'refuses a zero limit' {
        { ConvertTo-FupSettings ([pscustomobject]@{ limitGB = 0 }) $cur 0 '2026-11-28' } | Should Throw 'FUP size'
    }
    It "turns Safaricom's figure into a correction for this cycle" {
        $n = ConvertTo-FupSettings ([pscustomobject]@{ usedGB = 10 }) $cur 4e9 '2026-11-28'
        $n.adjust.cycle | Should Be '2026-11-28'; $n.adjust.bytes | Should Be 6e9
        $n.limitGB | Should Be 1500
    }
    It 'keeps settings that were not sent' {
        $n = ConvertTo-FupSettings ([pscustomobject]@{ countUpload = $false }) $cur 0 '2026-11-28'
        $n.countUpload | Should Be $false; $n.limitGB | Should Be 1500; $n.cycleDay | Should Be 28
    }
    It 'clears a correction' {
        $withAdj = @{ limitGB = 1500; cycleDay = 28; countUpload = $true; adjust = @{ cycle = '2026-11-28'; bytes = 5 } }
        $n = ConvertTo-FupSettings ([pscustomobject]@{ clearAdjust = $true }) $withAdj 0 '2026-11-28'
        $n.adjust | Should BeNullOrEmpty
    }
    It 'leaves the current settings untouched' {
        $null = ConvertTo-FupSettings ([pscustomobject]@{ limitGB = 2000 }) $cur 0 '2026-11-28'
        $cur.limitGB | Should Be 1500
    }
}

Describe 'Read-FupSettings' {
    It 'uses 1.5 TB from the 28th when nothing is saved' {
        $s = Read-FupSettings (Join-Path $TestDrive 'missing.json')
        $s.limitGB | Should Be 1500; $s.cycleDay | Should Be 28; $s.countUpload | Should Be $true; $s.adjust | Should BeNullOrEmpty
    }
    It 'reads saved settings' {
        $p = Join-Path $TestDrive 'fup.json'
        Set-Content -Path $p -Value '{"limitGB":2000,"cycleDay":5,"countUpload":false,"adjust":{"cycle":"2026-11-05","bytes":7}}'
        $s = Read-FupSettings $p
        $s.limitGB | Should Be 2000; $s.cycleDay | Should Be 5; $s.countUpload | Should Be $false
        $s.adjust.cycle | Should Be '2026-11-05'; $s.adjust.bytes | Should Be 7
    }
}

Describe 'Save-HouseState and Read-HouseState' {
    It 'brings back what was saved' {
        $p = Join-Path $TestDrive 'house.json'
        Save-HouseState $p @{
            days = @{ '2026-11-28' = @{ rx = 1.5e9; tx = 2.0; lrx = 3.0; ltx = 4.0 } }
            last = @{ rx = 123456789012; tx = 5; time = 1795600000000; boot = 1795590000000 }
            since = 1795590000000; lost = @(@{ from = 1; to = 2 }); alerted = @{ cycle = '2026-11-28'; levels = @(75) }
        }
        $s = Read-HouseState $p
        $s.last.rx | Should Be 123456789012; $s.last.boot | Should Be 1795590000000
        $s.days['2026-11-28'].lrx | Should Be 3; $s.days['2026-11-28'].rx | Should Be 1.5e9
        @($s.lost).Count | Should Be 1; $s.lost[0].to | Should Be 2
        $s.since | Should Be 1795590000000
        $s.alerted.cycle | Should Be '2026-11-28'; (@($s.alerted.levels) -join ',') | Should Be '75'
    }
    It 'starts empty when nothing was saved' {
        $s = Read-HouseState (Join-Path $TestDrive 'none.json')
        $s.days.Count | Should Be 0; $s.last | Should BeNullOrEmpty; @($s.lost).Count | Should Be 0
    }
    It 'keeps the newest 400 days' {
        $p = Join-Path $TestDrive 'many.json'
        $d = @{}; $start = [datetime]'2025-01-01'
        for ($i = 0; $i -lt 402; $i++) { $d[$start.AddDays($i).ToString('yyyy-MM-dd')] = @{ rx = 1.0; tx = 0.0; lrx = 0.0; ltx = 0.0 } }
        Save-HouseState $p @{ days = $d; last = $null; since = $null; lost = @(); alerted = $null }
        $s = Read-HouseState $p
        $s.days.Count | Should Be 400
        $s.days.ContainsKey('2025-01-01') | Should Be $false
        $s.days.ContainsKey('2026-02-06') | Should Be $true
    }
}
