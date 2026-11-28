# Whole-house data use, read from the router's fibre counter, and the FUP (fair usage) cycle.
# Dot-sourced by worker.ps1 (which reads the router) and server.ps1 (which serves /api/house).
# Times are Unix milliseconds, days are local dates (yyyy-MM-dd), sizes are bytes, 1 GB = 1e9 bytes.

function ConvertTo-Ms([DateTime]$Local) { ([DateTimeOffset]$Local).ToUnixTimeMilliseconds() }
function ConvertTo-LocalTime([double]$Ms) { [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$Ms).LocalDateTime }

# "1.5 TB", "450 GB", "55.5 GB", "1.37 GB" - decimal units, the way the FUP is sold.
function Format-GB([double]$Bytes) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1e12) { return [string]::Format($inv, '{0:0.##} TB', $Bytes / 1e12) }
    $g = $Bytes / 1e9
    $f = if ($g -ge 100) { '{0:0} GB' } elseif ($g -ge 10) { '{0:0.#} GB' } else { '{0:0.##} GB' }
    [string]::Format($inv, $f, $g)
}

# Local midnight of the most recent cycle day on or before $Now.
function Get-CycleStart([DateTime]$Now, [int]$CycleDay) {
    $CycleDay = [math]::Max(1, [math]::Min(28, $CycleDay))
    $start = New-Object DateTime $Now.Year, $Now.Month, $CycleDay
    if ($Now -lt $start) { $start = $start.AddMonths(-1) }
    $start
}

# Which days an interval covers, and what share of its time falls on each (shares add up to 1).
function Split-IntervalByDay([DateTime]$From, [DateTime]$To) {
    if ($To -le $From) { return @{ day = $To.ToString('yyyy-MM-dd'); frac = 1.0 } }
    $total = ($To - $From).TotalMilliseconds
    $cur = $From
    while ($cur -lt $To) {
        $next = $cur.Date.AddDays(1)
        $end = if ($next -lt $To) { $next } else { $To }
        @{ day = $cur.ToString('yyyy-MM-dd'); frac = ($end - $cur).TotalMilliseconds / $total }
        $cur = $end
    }
}

# Adds bytes used between $From and $To to the per-day totals, shared out by time.
function Add-HouseUsage([hashtable]$Days, [DateTime]$From, [DateTime]$To, [double]$Rx, [double]$Tx, [double]$LaptopRx, [double]$LaptopTx) {
    foreach ($p in @(Split-IntervalByDay $From $To)) {
        $d = $Days[$p.day]
        if (-not $d) { $d = @{ rx = 0.0; tx = 0.0; lrx = 0.0; ltx = 0.0 }; $Days[$p.day] = $d }
        $d.rx = [double]$d.rx + $Rx * $p.frac
        $d.tx = [double]$d.tx + $Tx * $p.frac
        $d.lrx = [double]$d.lrx + $LaptopRx * $p.frac
        $d.ltx = [double]$d.ltx + $LaptopTx * $p.frac
    }
}

# Bytes used since the last reading. The router's counter restarts from zero when the router
# restarts; its uptime (boot time) is the reliable sign of that. A one-off drop or an impossible
# jump is a misread (the 64-bit counter is two halves that can be caught mid-update), so it is
# ignored - $Strikes says how many readings in a row have looked wrong; on the third, accept it.
# reset: the caller should take $Reading as its new starting point.
# lost:  usage between $Last and the restart was never seen.
function Step-HouseCounter($Last, $Reading, [int]$Strikes = 0) {
    $gap = [double]$Reading.time - [double]$Last.time
    $bootKnown = ($null -ne $Last.boot) -and ($null -ne $Reading.boot)
    $rebooted = $bootKnown -and [math]::Abs([double]$Reading.boot - [double]$Last.boot) -gt 120000
    $dropped = ([double]$Reading.rx -lt [double]$Last.rx) -or ([double]$Reading.tx -lt [double]$Last.tx)
    if ($rebooted -or ($dropped -and $Strikes -ge 2)) {
        $lost = if ($null -ne $Reading.boot) { ([double]$Reading.boot - [double]$Last.time) -gt 120000 } else { $gap -gt 120000 }
        return @{ rx = [double]$Reading.rx; tx = [double]$Reading.tx; reset = $true; lost = [bool]$lost; glitch = $false }
    }
    if ($dropped) { return @{ rx = 0.0; tx = 0.0; reset = $false; lost = $false; glitch = $true } }
    $rx = [double]$Reading.rx - [double]$Last.rx
    $tx = [double]$Reading.tx - [double]$Last.tx
    if (($rx + $tx) / [math]::Max(0.001, $gap / 1000) -gt 125e6) {
        # faster than a gigabit line: a misread. If it keeps showing up, start again from it without counting the jump.
        if ($Strikes -ge 2) { return @{ rx = 0.0; tx = 0.0; reset = $true; lost = $false; glitch = $false } }
        return @{ rx = 0.0; tx = 0.0; reset = $false; lost = $false; glitch = $true }
    }
    @{ rx = $rx; tx = $tx; reset = $false; lost = $false; glitch = $false }
}

# Applies one reading of the router's fibre counter. $House is what gets saved (days, last, since,
# lost); $Run is what only this run of the dashboard knows (strikes, lap, io, lastTry, lastGood,
# lastFail - the worker sets lastTry/lastFail when a reading fails). $Reading = @{ rx; tx; time; boot }.
# $FreshBoot: called when the count went down; returns the router's boot time read right now (or
# $null), because the uptime from the minute-by-minute health check can be a minute out of date.
# Returns what was counted, and a live-speed sample when the readings were 0.5-10 s apart.
function Update-HouseState([hashtable]$House, [hashtable]$Run, [hashtable]$Reading, $Lap, $Io, [scriptblock]$FreshBoot) {
    $prevTry = $Run.lastTry
    $Run.lastTry = $Reading.time
    $out = @{ counted = $false; rx = 0.0; tx = 0.0; lrx = 0.0; ltx = 0.0; reset = $false; lost = $false; sample = $null }
    $last = $House.last
    if (-not $last) {
        $House.since = $Reading.time
    } else {
        if ($FreshBoot -and ([double]$Reading.rx -lt [double]$last.rx -or [double]$Reading.tx -lt [double]$last.tx)) {
            $b = & $FreshBoot
            if ($null -ne $b) { $Reading.boot = [double]$b }
        }
        $d = Step-HouseCounter $last $Reading $Run.strikes
        if ($d.glitch) { $Run.strikes = [int]$Run.strikes + 1; return $out }   # keep the last good reading
        $Run.strikes = 0
        # This run tried a reading in the last 5 minutes, so it was watching: a restart then means the
        # router was down or rebooting, and nothing went uncounted beyond a few seconds.
        $watched = $prevTry -and ([double]$Reading.time - [double]$prevTry) -lt 300000
        if ($d.lost -and -not $watched) {
            $out.lost = $true
            $House.lost = @($House.lost) + @(@{ from = $last.time; to = $(if ($Reading.boot) { $Reading.boot } else { $Reading.time }) })
        }
        # A failed reading since the last good one: this laptop may have been on another network, so
        # its adapter's growth can't be counted as part of the house.
        $away = $Run.lastFail -and (-not $Run.lastGood -or [double]$Run.lastFail -gt [double]$Run.lastGood)
        $share = if ($away) { @{ rx = 0.0; tx = 0.0 } } else { Get-LaptopShare $Run.lap $Lap $Run.io $Io $d.rx $d.tx }
        Add-HouseUsage $House.days (ConvertTo-LocalTime $last.time) (ConvertTo-LocalTime $Reading.time) $d.rx $d.tx $share.rx $share.tx
        $gap = ([double]$Reading.time - [double]$last.time) / 1000
        if (-not $d.reset -and $gap -ge 0.5 -and $gap -le 10) {
            $out.sample = [ordered]@{ t = $Reading.time; down = $d.rx / $gap; up = $d.tx / $gap; ldown = $share.rx / $gap; lup = $share.tx / $gap }
        }
        $out.counted = $true; $out.rx = $d.rx; $out.tx = $d.tx; $out.lrx = $share.rx; $out.ltx = $share.tx; $out.reset = $d.reset
    }
    $House.last = $Reading; $Run.lap = $Lap; $Run.io = $Io; $Run.lastGood = $Reading.time
    $out
}

# Wi-Fi bytes the dashboard itself causes by reading router pages (they never reach the internet,
# so they must not count as this laptop's internet use). Estimated from what was fetched:
# payload plus TCP/IP/TLS framing, request headers and acknowledgements.
function Get-LanOverhead([double]$RespChars, [double]$ReqChars, [int]$Requests) {
    @{ rx = $RespChars * 1.06 + $Requests * 600; tx = $ReqChars * 1.06 + $Requests * 900 + $RespChars * 0.03 }
}

# This laptop's share of the house's traffic between two readings: its Wi-Fi adapter's growth,
# minus the dashboard's own router traffic, never below zero and never more than the house used.
function Get-LaptopShare($LapLast, $Lap, $IoLast, $Io, [double]$HouseRx, [double]$HouseTx) {
    if (-not $LapLast -or -not $Lap) { return @{ rx = 0.0; tx = 0.0 } }
    $drx = [double]$Lap.rx - [double]$LapLast.rx
    $dtx = [double]$Lap.tx - [double]$LapLast.tx
    if ($drx -lt 0 -or $dtx -lt 0) { return @{ rx = 0.0; tx = 0.0 } }   # the adapter's counter started again
    $o = Get-LanOverhead ([double]$Io.resp - [double]$IoLast.resp) ([double]$Io.req - [double]$IoLast.req) ([int]$Io.n - [int]$IoLast.n)
    @{ rx = [math]::Min($HouseRx, [math]::Max(0.0,$drx - $o.rx)); tx = [math]::Min($HouseTx, [math]::Max(0.0,$dtx - $o.tx)) }
}

# This laptop's Wi-Fi adapter byte counters (found by MAC address), or $null.
function Get-LaptopCounters([string]$Mac) {
    if (-not $Mac) { return $null }
    $want = ($Mac -replace '[^0-9A-Fa-f]', '').ToUpper()
    foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.GetPhysicalAddress().ToString().ToUpper() -eq $want) {
            $st = $nic.GetIPStatistics()
            return @{ rx = [double]$st.BytesReceived; tx = [double]$st.BytesSent }
        }
    }
    $null
}

# Everything the FUP board shows, for the cycle that contains $Now. $Since (ms) is when the
# dashboard started counting: the pace is measured from then - or over the whole cycle once
# Safaricom's figure is in - and the forecast waits until a full day has been counted.
function Get-FupSummary([hashtable]$Days, [hashtable]$Settings, [DateTime]$Now, [double]$Since = 0) {
    $limit = [double]$Settings.limitGB * 1e9
    $start = Get-CycleStart $Now ([int]$Settings.cycleDay)
    $end = $start.AddMonths(1)
    $up = $Settings.countUpload -ne $false
    $rx = 0.0; $tx = 0.0; $lrx = 0.0; $ltx = 0.0
    $list = New-Object System.Collections.Generic.List[object]
    for ($d = $start; $d -le $Now.Date; $d = $d.AddDays(1)) {
        $k = $d.ToString('yyyy-MM-dd'); $v = $Days[$k]
        $e = [ordered]@{ day = $k; rx = 0.0; tx = 0.0; lrx = 0.0; ltx = 0.0 }
        if ($v) { $e.rx = [double]$v.rx; $e.tx = [double]$v.tx; $e.lrx = [double]$v.lrx; $e.ltx = [double]$v.ltx }
        $rx += $e.rx; $tx += $e.tx; $lrx += $e.lrx; $ltx += $e.ltx
        $list.Add($e)
    }
    $counted = if ($up) { $rx + $tx } else { $rx }
    $laptop = if ($up) { $lrx + $ltx } else { $lrx }
    $key = $start.ToString('yyyy-MM-dd')
    $adjusted = [bool]($Settings.adjust -and $Settings.adjust.cycle -eq $key)
    $adjust = if ($adjusted) { [double]$Settings.adjust.bytes } else { 0.0 }
    $used = [math]::Max(0.0, $counted + $adjust)
    $remaining = [math]::Max(0.0, $limit - $used)
    $elapsed = ($Now - $start).TotalDays
    $left = [math]::Max(0.0, ($end - $Now).TotalDays)
    $from = $start
    if (-not $adjusted -and $Since -gt 0) { $t = ConvertTo-LocalTime $Since; if ($t -gt $from) { $from = $t } }
    $covered = ($Now - $from).TotalDays
    $avg = $used / [math]::Max(1.0, $covered)
    $ready = $covered -ge 1
    $projected = $null; $hitAt = $null
    if ($ready) {
        $projected = $used + $avg * $left
        if ($projected -gt $limit -and $avg -gt 0) { $hitAt = ConvertTo-Ms ($Now.AddDays($remaining / $avg)) }
    }
    [ordered]@{
        limit = $limit; counted = $counted; adjust = $adjust; used = $used; usedRx = $rx; usedTx = $tx
        laptop = $laptop; others = [math]::Max(0.0, $counted - $laptop)
        pct = if ($limit -gt 0) { $used / $limit * 100 } else { 0 }; remaining = $remaining
        cycleStart = $key; cycleEnd = $end.ToString('yyyy-MM-dd'); resetAt = (ConvertTo-Ms $end)
        daysTotal = [int][math]::Round(($end - $start).TotalDays); daysElapsed = $elapsed; daysLeft = $left
        avgPerDay = $avg; safePerDay = $remaining / [math]::Max($left, 1 / 24); projected = $projected; hitAt = $hitAt
        paceReady = $ready; coveredDays = $covered
        countUpload = $up; days = $list.ToArray()
    }
}

# FUP levels (75, 90, 100 %) crossed that haven't been announced yet this cycle.
function Get-FupAlertLevels([double]$Pct, [int[]]$Already) {
    foreach ($l in 75, 90, 100) { if ($Pct -ge $l -and @($Already) -notcontains $l) { $l } }
}

function Test-BodyField($Body, [string]$Name) {
    $Body -and ($Body.PSObject.Properties.Name -contains $Name) -and ($null -ne $Body.$Name) -and ("$($Body.$Name)" -ne '')
}

# New FUP settings from a request body (fields not sent keep their current value). Throws a
# plain-English message for bad input and never changes $Current.
# usedGB: "Safaricom says I've used this much" - stored as a correction for the current cycle.
function ConvertTo-FupSettings($Body, [hashtable]$Current, [double]$Counted, [string]$CycleKey) {
    $n = @{ limitGB = $Current.limitGB; cycleDay = $Current.cycleDay; countUpload = $Current.countUpload; adjust = $Current.adjust }
    $inv = [Globalization.CultureInfo]::InvariantCulture; $float = [Globalization.NumberStyles]::Float
    if (Test-BodyField $Body 'limitGB') {
        $v = 0.0
        if (-not [double]::TryParse([string]$Body.limitGB, $float, $inv, [ref]$v) -or $v -lt 1 -or $v -gt 100000) { throw 'FUP size must be a number of GB between 1 and 100000.' }
        $n.limitGB = $v
    }
    if (Test-BodyField $Body 'cycleDay') {
        $v = 0
        if (-not [int]::TryParse([string]$Body.cycleDay, [ref]$v) -or $v -lt 1 -or $v -gt 28) { throw 'The cycle must start on a day from 1 to 28.' }
        $n.cycleDay = $v
    }
    if (Test-BodyField $Body 'countUpload') { $n.countUpload = ($Body.countUpload -eq $true) -or ("$($Body.countUpload)" -eq 'true') }
    if ((Test-BodyField $Body 'clearAdjust') -and ($Body.clearAdjust -eq $true)) { $n.adjust = $null }
    if (Test-BodyField $Body 'usedGB') {
        $v = 0.0
        if (-not [double]::TryParse([string]$Body.usedGB, $float, $inv, [ref]$v) -or $v -lt 0 -or $v -gt 100000) { throw 'Used so far must be a number of GB, 0 or more.' }
        $n.adjust = @{ cycle = $CycleKey; bytes = $v * 1e9 - $Counted }
    }
    $n
}

function Read-FupSettings([string]$Path) {
    $s = @{ limitGB = 1500.0; cycleDay = 28; countUpload = $true; adjust = $null }
    $f = Read-JsonFile $Path
    if ($f) {
        try { $s = ConvertTo-FupSettings $f $s 0 '' } catch {}
        if ($f.adjust -and $f.adjust.cycle) { $s.adjust = @{ cycle = [string]$f.adjust.cycle; bytes = [double]$f.adjust.bytes } }
    }
    $s
}

# data/house.json: per-day totals, the last router reading, when counting started,
# periods that went uncounted, and which FUP alerts this cycle has already had.
function Read-HouseState([string]$Path) {
    $st = @{ days = @{}; last = $null; since = $null; lost = @(); alerted = $null }
    $f = Read-JsonFile $Path
    if (-not $f) { return $st }
    if ($f.days) {
        foreach ($p in $f.days.PSObject.Properties) {
            $v = $p.Value
            $st.days[$p.Name] = @{ rx = [double]$v.rx; tx = [double]$v.tx; lrx = [double]$v.lrx; ltx = [double]$v.ltx }
        }
    }
    if ($f.last) {
        $st.last = @{ rx = [double]$f.last.rx; tx = [double]$f.last.tx; time = [double]$f.last.time
                      boot = $(if ($null -ne $f.last.boot) { [double]$f.last.boot } else { $null }) }
    }
    if ($null -ne $f.since) { $st.since = [double]$f.since }
    $st.lost = @($f.lost | Where-Object { $_ } | ForEach-Object { @{ from = [double]$_.from; to = [double]$_.to } })
    if ($f.alerted) { $st.alerted = @{ cycle = [string]$f.alerted.cycle; levels = @($f.alerted.levels | ForEach-Object { [int]$_ }) } }
    $st
}

function Save-HouseState([string]$Path, [hashtable]$State) {
    $days = [ordered]@{}
    foreach ($k in (@($State.days.Keys) | Sort-Object -Descending | Select-Object -First 400 | Sort-Object)) { $days[$k] = $State.days[$k] }
    $lost = @($State.lost | Where-Object { $_ } | Select-Object -Last 50)
    Write-JsonFile $Path ([ordered]@{ days = $days; last = $State.last; since = $State.since; lost = $lost; alerted = $State.alerted })
}
