# Wi-Fi Dashboard - local web server.
# Background workers collector.ps1, worker.ps1, apps.ps1) gather data; this thread only serves it,
# so the page never waits on netsh or the router.
param([int]$Port = 8765)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'common.ps1')
. (Join-Path $root 'house.ps1')
. (Join-Path $root 'phone.ps1')
$dataDir = Join-Path $root 'data'
$speedPath = Join-Path $dataDir 'speedtests.json'
$fupPath = Join-Path $dataDir 'fup-settings.json'
$phonesPath = Join-Path $dataDir 'phones.json'

$S = [hashtable]::Synchronized(@{})
$S.queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$S.results = [hashtable]::Synchronized(@{})
$S.events = @(); $S.eventSeq = 0
$S.outages = @(); $S.usage = @{}; $S.history = @()
$S.houseSettings = Read-FupSettings $fupPath; $S.houseDays = @{}; $S.houseLive = @(); $S.houseState = $null; $S.houseViewedAt = 0

function Start-Background([string]$File, [string]$Fn) {
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
        param($S, $root, $file, $fn)
        try {
            . (Join-Path $root 'common.ps1')
            . (Join-Path $root $file)
            & $fn $S $root
        } catch { $S["crash:$file"] = "$($_.Exception.Message) @ $($_.InvocationInfo.PositionMessage)" }
    }).AddArgument($S).AddArgument($root).AddArgument($File).AddArgument($Fn)
    [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); File = $File; Fn = $Fn }
}
$workers = @((Start-Background 'collector.ps1' 'Start-Collector'), (Start-Background 'worker.ps1' 'Start-RouterWorker'), (Start-Background 'apps.ps1' 'Start-AppMonitor'), (Start-Background 'apps.ps1' 'Start-AppHistory'), (Start-Background 'system.ps1' 'Start-SystemMonitor'))

# Programs the "End task" button refuses: Windows' own core processes, and the dashboard itself.
$Protected = @('system', 'idle', 'registry', 'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'lsaiso', 'svchost', 'dwm',
    'explorer', 'fontdrvhost', 'conhost', 'ctfmon', 'sihost', 'taskhostw', 'runtimebroker', 'shellexperiencehost', 'startmenuexperiencehost',
    'searchhost', 'memcompression', 'audiodg', 'spoolsv', 'wudfhost', 'dllhost', 'securityhealthservice', 'msmpeng', 'nissrv',
    'powershell', 'pwsh', 'wscript', 'textinputhost', 'applicationframehost', 'lockapp', 'useroobebroker', 'smartscreen')

function Send-Response($ctx, [string]$body, [string]$type = 'application/json', [int]$code = 200) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $ctx.Response.StatusCode = $code
    $ctx.Response.ContentType = $type
    $ctx.Response.Headers.Add('Cache-Control', 'no-store')
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}
function Send-Json($ctx, $obj, [int]$code = 200) { Send-Response $ctx (ConvertTo-Json -InputObject $obj -Depth 8 -Compress) 'application/json' $code }
function Send-Bytes($ctx, [byte[]]$Bytes, [string]$type) {
    $ctx.Response.StatusCode = 200
    $ctx.Response.ContentType = $type
    $ctx.Response.Headers.Add('Cache-Control', 'max-age=86400')
    $ctx.Response.ContentLength64 = $Bytes.Length
    $ctx.Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
    $ctx.Response.OutputStream.Close()
}

function Read-JsonBody($ctx) {
    $sr = New-Object IO.StreamReader($ctx.Request.InputStream, [Text.Encoding]::UTF8)
    $t = $sr.ReadToEnd(); $sr.Close()
    if ($t) { $t | ConvertFrom-Json } else { $null }
}

# Only our own page may change things: other websites open in the browser can't add this custom
# header to a cross-origin request, and the page must be talking to the address it came from
# (localhost on the laptop, the laptop's Wi-Fi address on a phone).
function Test-TrustedRequest($ctx) {
    $origin = $ctx.Request.Headers['Origin']
    $ctx.Request.HttpMethod -eq 'POST' -and $ctx.Request.Headers['X-Dashboard'] -eq '1' -and
        (-not $origin -or $origin -eq "http://$($ctx.Request.Headers['Host'])")
}

# The address a phone on the Wi-Fi uses to reach this laptop.
function Get-PhoneUrls { $ip = $S.status.ip; if ($ip) { , @("http://$($ip):$Port") } else { , @() } }

function Invoke-WorkerCommand($cmd, [int]$TimeoutSec = 120) {
    $id = [guid]::NewGuid().ToString('N')
    $c = @{}
    foreach ($p in $cmd.PSObject.Properties) { $c[$p.Name] = $p.Value }
    $c._rid = $id   # request id - separate from any "id" field the command itself carries
    $S.queue.Enqueue($c)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ($S.results.ContainsKey($id)) { $r = $S.results[$id]; $S.results.Remove($id); return $r }
        Start-Sleep -Milliseconds 150
    }
    @{ ok = $false; error = 'The router took too long to answer.' }
}

# Listens on the whole network once phone access is set up (setup-phone-access.ps1 reserves the
# address for this Windows user); otherwise only this laptop can connect.
function Open-Listener([int]$Port) {
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://+:$Port/")
    try { $l.Start(); return @{ listener = $l; lan = $true } } catch { try { $l.Close() } catch {} }
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://localhost:$Port/")
    $l.Start()
    @{ listener = $l; lan = $false }
}
$opened = Open-Listener $Port
$listener = $opened.listener; $lanAccess = $opened.lan; $rebind = $false
$phones = @(Read-Phones $phonesPath); $pairing = $null
# All an unpaired phone may load: the page (which shows the pairing screen), its icons, and pairing.
$openPaths = @('/', '/index.html', '/manifest.webmanifest', '/icon-192.png', '/icon-512.png', '/api/whoami', '/api/phone/pair')
$manifest = ConvertTo-Json -Compress ([ordered]@{
    name = 'Wi-Fi Dashboard'; short_name = 'Wi-Fi'; start_url = '/'; scope = '/'; display = 'standalone'
    background_color = '#04070f'; theme_color = '#04070f'
    icons = @([ordered]@{ src = '/icon-192.png'; sizes = '192x192'; type = 'image/png' }, [ordered]@{ src = '/icon-512.png'; sizes = '512x512'; type = 'image/png' })
})
Write-Host "Wi-Fi Dashboard running at http://localhost:$Port/$(if ($lanAccess) { ' - paired phones on the Wi-Fi can connect too' })  (Ctrl+C to stop)" -ForegroundColor Cyan

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        try {
            $path = $ctx.Request.Url.AbsolutePath
            if ($env:WIFIDASH_TRACE) { Write-Host "$(Get-Date -f HH:mm:ss.fff) -> $path" }
            # Who is asking: this laptop, a paired phone on the home network, or someone to turn away.
            $kind = Get-RequestOrigin "$($ctx.Request.RemoteEndPoint.Address)" $ctx.Request.Headers['Host']
            if ($kind -eq 'deny') { Send-Json $ctx @{ error = 'forbidden' } 403; continue }
            $isLocal = $kind -eq 'local'
            $phone = if ($isLocal) { $null } else { Find-Phone $phones ([string]$ctx.Request.Cookies['wd_token'].Value) }
            if (-not $isLocal -and -not $phone -and $openPaths -notcontains $path) { Send-Json $ctx @{ error = 'This phone is not paired yet.'; unpaired = $true } 401; continue }
            switch ($path) {
                '/api/whoami' {
                    Send-Json $ctx ([ordered]@{ local = $isLocal; paired = [bool]$phone; phone = $(if ($phone) { $phone.name }); lan = $lanAccess; urls = (Get-PhoneUrls) })
                }
                '/api/phone/list' {
                    if (-not $isLocal) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    Send-Json $ctx ([ordered]@{ lan = $lanAccess; urls = (Get-PhoneUrls); phones = @($phones | ForEach-Object { [ordered]@{ id = $_.id; name = $_.name; created = $_.created } }) })
                }
                '/api/phone/code' {
                    if (-not $isLocal -or -not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $pairing = New-PairingSession (Get-NowMs)
                    Send-Json $ctx ([ordered]@{ ok = $true; code = $pairing.code; expires = $pairing.expires; urls = (Get-PhoneUrls) })
                }
                '/api/phone/pair' {
                    if (-not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $b = Read-JsonBody $ctx
                    $res = Test-PairingCode $pairing ([string]$b.code) (Get-NowMs)
                    if ($res -ne 'ok') {
                        $msg = switch ($res) {
                            'wrong' { "That code isn't right. Check the code on the laptop." }
                            'locked' { 'Too many wrong codes. Make a new code on the laptop.' }
                            'expired' { 'That code has run out. Make a new one on the laptop.' }
                            default { "No code is waiting. On the laptop, open 'Open on your phone' first." }
                        }
                        Send-Json $ctx @{ ok = $false; error = $msg }; break
                    }
                    $tok = New-DeviceToken
                    $phones = @(Add-Phone $phones ([string]$b.name) $tok (Get-NowMs))
                    Save-Phones $phonesPath $phones
                    $ctx.Response.Headers.Add('Set-Cookie', "wd_token=$tok; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict")
                    Add-DashEvent $S 'phone' 'Phone paired' "$($phones[-1].name) can now open the dashboard on the Wi-Fi."
                    Send-Json $ctx @{ ok = $true; message = 'Paired.' }
                }
                '/api/phone/remove' {
                    if (-not $isLocal -or -not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $phones = @(Remove-Phone $phones ([string](Read-JsonBody $ctx).id))
                    Save-Phones $phonesPath $phones
                    Send-Json $ctx @{ ok = $true; message = 'Phone removed. It can no longer open the dashboard.' }
                }
                '/api/phone/setup' {
                    if (-not $isLocal -or -not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $nets = (@(@($S.wifi | ForEach-Object { $_.ssid }) + @($S.status.ssid)) | Where-Object { $_ } | Sort-Object -Unique) -join ','
                    try {
                        $p = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $root 'setup-phone-access.ps1')`"", '-Port', $Port, '-Networks', "`"$nets`"") -WindowStyle Hidden -Wait -PassThru
                        if ($p.ExitCode -eq 0) { $rebind = $true; Send-Json $ctx @{ ok = $true; message = 'Phone access is on.' } }
                        else { Send-Json $ctx @{ ok = $false; error = "Setup didn't finish (was the Windows prompt declined?) $(Get-Content (Join-Path $dataDir 'phone-access-setup.log') -Raw -ErrorAction SilentlyContinue)" } }
                    } catch { Send-Json $ctx @{ ok = $false; error = "Setup was cancelled: $($_.Exception.Message)" } }
                }
                '/manifest.webmanifest' { Send-Response $ctx $manifest 'application/manifest+json' }
                '/icon-192.png' { Send-Bytes $ctx ([IO.File]::ReadAllBytes((Join-Path $root 'icon-192.png'))) 'image/png' }
                '/icon-512.png' { Send-Bytes $ctx ([IO.File]::ReadAllBytes((Join-Path $root 'icon-512.png'))) 'image/png' }
                '/api/status' {
                    $st = $S.status
                    Send-Json $ctx ([ordered]@{ status = $st; currentOutage = $S.currentOutage; error = $S.collectorError })
                }
                '/api/history' { Send-Json $ctx @($S.history) }
                '/api/networks' { Send-Json $ctx @($S.networks) }
                '/api/devices' {
                    $sch = @($S.schedules)
                    Send-Json $ctx ([ordered]@{
                        configured = [bool]$S.routerConfigured; error = $S.routerError
                        data = $S.devices; schedules = $sch; wifi = @($S.wifi)
                    })
                }
                '/api/internet' {
                    Send-Json $ctx ([ordered]@{
                        health = $S.health; publicIp = $S.publicIp; currentOutage = $S.currentOutage
                        outages = @(@($S.outages) | Select-Object -First 200)
                        speedtests = @(@(Read-JsonFile $speedPath @()) | Select-Object -First 20)
                        routerError = $S.routerError
                    })
                }
                '/api/apps' { Send-Json $ctx ([ordered]@{ data = $S.apps; error = $S.appsError; usageError = $S.appLiveError }) }
                '/api/appusage' {
                    # ?range=today|yesterday|7|30|60 or a yyyy-MM-dd date; &app=<key> adds that app's day-by-day series
                    $days = $S.appUsageDays; $names = $S.appNames
                    if (-not $days) { $days = @{} }; if (-not $names) { $names = @{} }
                    $range = [string]$ctx.Request.QueryString['range']; if (-not $range) { $range = 'today' }
                    $today = (Get-Date).Date
                    $since = Get-DataSince $dataDir; $sinceKey = $since.ToString('yyyy-MM-dd')
                    $keys = switch -Regex ($range) {
                        '^today$' { @($today.ToString('yyyy-MM-dd')) }
                        '^yesterday$' { @($today.AddDays(-1).ToString('yyyy-MM-dd')) }
                        '^\d{1,2}$' { @(0..([int]$range - 1) | ForEach-Object { $today.AddDays(-$_).ToString('yyyy-MM-dd') }) }
                        '^\d{4}-\d{2}-\d{2}$' { @($range) }
                        default { @($today.ToString('yyyy-MM-dd')) }
                    }
                    $keys = @($keys | Where-Object { $_ -ge $sinceKey })   # nothing from before the data was reset
                    # how many days of history there should be: today plus up to 60 past days, none before the reset
                    $expectDays = [int][math]::Min(60, $(if ($since -gt [DateTime]::MinValue) { ($today - $since).TotalDays + 1 } else { 60 }))
                    $sum = @{}
                    foreach ($k in $keys) {
                        $d = $days[$k]; if (-not $d) { continue }
                        foreach ($a in $d.Keys) {
                            if (-not $sum.ContainsKey($a)) { $sum[$a] = @{ rx = 0.0; tx = 0.0 } }
                            $sum[$a].rx += $d[$a].rx; $sum[$a].tx += $d[$a].tx
                        }
                    }
                    $apps = @($sum.Keys | Sort-Object { $sum[$_].rx + $sum[$_].tx } -Descending | ForEach-Object {
                        $n = if ($names[$_]) { $names[$_] } else { $_ }
                        [ordered]@{ key = $_; name = $n; rx = $sum[$_].rx; tx = $sum[$_].tx }
                    })
                    $series = $null
                    $app = [string]$ctx.Request.QueryString['app']
                    if ($app) {
                        $series = @(59..0 | ForEach-Object {
                            $k = $today.AddDays(-$_).ToString('yyyy-MM-dd'); $v = if ($k -ge $sinceKey -and $days[$k]) { $days[$k][$app] }
                            [ordered]@{ day = $k; rx = if ($v) { $v.rx } else { 0 }; tx = if ($v) { $v.tx } else { 0 } }
                        })
                    }
                    Send-Json $ctx ([ordered]@{ range = $range; days = @($keys); loadedDays = $days.Count; expectDays = $expectDays; total = [ordered]@{ rx = [double]($sum.Values | ForEach-Object { $_.rx } | Measure-Object -Sum).Sum; tx = [double]($sum.Values | ForEach-Object { $_.tx } | Measure-Object -Sum).Sum }; apps = $apps; app = $app; series = $series; error = $S.appUsageError })
                }
                '/api/system' { Send-Json $ctx ([ordered]@{ data = $S.system; error = $S.systemError }) }
                '/api/house' {
                    # ?live=1 while the FUP tab is on screen: the router worker then reads the fibre counter every 2 s
                    if ([string]$ctx.Request.QueryString['live'] -eq '1') { $S.houseViewedAt = Get-NowMs }
                    $set = $S.houseSettings; $days = $S.houseDays; if (-not $days) { $days = @{} }
                    $st = $S.houseState
                    $sum = Get-FupSummary $days $set (Get-Date) ([double]$st.since)
                    Send-Json $ctx ([ordered]@{
                        fup = $sum; live = @($S.houseLive)
                        since = $st.since; last = $st.last; error = $st.error; lost = @($st.lost | Where-Object { $_ })
                        settings = [ordered]@{ limitGB = $set.limitGB; cycleDay = $set.cycleDay; countUpload = [bool]$set.countUpload
                                               adjusted = [bool]($set.adjust -and $set.adjust.cycle -eq $sum.cycleStart) }
                    })
                }
                '/api/house/settings' {
                    if (-not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $b = Read-JsonBody $ctx
                    try {
                        $days = $S.houseDays; if (-not $days) { $days = @{} }
                        $since = [double]$S.houseState.since
                        # the cycle and the counted total under the new settings, so a "used so far" figure lands on the right cycle
                        $sum = Get-FupSummary $days (ConvertTo-FupSettings $b $S.houseSettings 0 '') (Get-Date) $since
                        $new = ConvertTo-FupSettings $b $S.houseSettings $sum.counted $sum.cycleStart
                        Write-JsonFile $fupPath $new
                        $S.houseSettings = $new
                        Send-Json $ctx @{ ok = $true; message = 'FUP settings saved.'; fup = (Get-FupSummary $days $new (Get-Date) $since) }
                    } catch { Send-Json $ctx @{ ok = $false; error = "$($_.Exception.Message)" } }
                }
                '/api/endtask' {
                    if (-not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $exe = [string](Read-JsonBody $ctx).exe
                    if ($exe -notmatch '^[\w .\-]{1,100}$') { Send-Json $ctx @{ ok = $false; error = 'Unknown program.' }; break }
                    if ($Protected -contains $exe.ToLower()) { Send-Json $ctx @{ ok = $false; error = "$exe is part of Windows or the dashboard itself - ending it could crash the laptop or the dashboard." }; break }
                    $procs = @(Get-Process -Name $exe -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID })
                    if (-not $procs.Count) { Send-Json $ctx @{ ok = $true; message = "$exe isn't running any more." }; break }
                    $failed = 0
                    foreach ($p in $procs) { try { $p.Kill() } catch { $failed++ } }
                    Start-Sleep -Milliseconds 500
                    $left = @(Get-Process -Name $exe -ErrorAction SilentlyContinue).Count
                    if ($left -and $failed) { Send-Json $ctx @{ ok = $false; error = "Windows didn't let the dashboard end $failed of $($procs.Count) $exe processes (they probably run as administrator). Use Task Manager for those." } }
                    else { Send-Json $ctx @{ ok = $true; message = "Ended $exe ($($procs.Count) process$(if ($procs.Count -gt 1) { 'es' }))." } }
                }
                '/api/usage' { Send-Json $ctx ([ordered]@{ days = $S.usage; now = (Get-NowMs) }) }
                '/api/events' {
                    $since = 0; [void][int]::TryParse($ctx.Request.QueryString['since'], [ref]$since)
                    Send-Json $ctx ([ordered]@{ latest = [int]$S.eventSeq; events = @(@($S.events) | Where-Object { $_.id -gt $since }) })
                }
                '/api/cmd' {
                    if (-not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $r = Invoke-WorkerCommand (Read-JsonBody $ctx)
                    if ($r.ok) { Write-Host "Done: $($r.message)" -ForegroundColor Green }
                    Send-Json $ctx $r
                }
                '/api/speedtest' {
                    if (-not (Test-TrustedRequest $ctx)) { Send-Json $ctx @{ error = 'forbidden' } 403; break }
                    $b = Read-JsonBody $ctx
                    $rec = [ordered]@{ time = (Get-NowMs); down = [double]$b.down; up = [double]$b.up; ping = [double]$b.ping; jitter = [double]$b.jitter; colo = [string]$b.colo }
                    $list = @($rec) + @(Read-JsonFile $speedPath @())
                    if ($list.Count -gt 200) { $list = $list[0..199] }
                    Write-JsonFile $speedPath $list
                    Send-Json $ctx @{ ok = $true }
                }
                '/api/health' {
                    Send-Json $ctx @($workers | ForEach-Object { @{ file = $_.File; running = -not $_.Handle.IsCompleted; crash = $S["crash:$($_.File)"] } })
                }
                default { Send-Response $ctx ([IO.File]::ReadAllText((Join-Path $root 'index.html'))) 'text/html; charset=utf-8' }
            }
        } catch {
            try { Send-Json $ctx @{ error = $_.Exception.Message } 500 } catch {}
        }
        if ($rebind) {
            # phone access was just switched on: start listening on the network too
            $rebind = $false
            $listener.Stop(); $listener.Close()
            $opened = Open-Listener $Port; $listener = $opened.listener; $lanAccess = $opened.lan
        }
    }
} finally {
    $listener.Stop()
    foreach ($w in $workers) { $w.PS.Stop() }
}
