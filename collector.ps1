# Background worker: samples this laptop's Wi-Fi every 2 seconds, logs internet
# outages, counts data usage per day and scans nearby networks.

function Get-KV($line) {
    if ($line -match '^\s*([^:]+?)\s*:\s*(.*?)\s*$') { return @($matches[1], $matches[2]) }
    $null
}

function Get-PingMs($Pinger, $Target) {
    try {
        $r = $Pinger.Send($Target, 1000)
        if ($r.Status -eq 'Success') { return [int]$r.RoundtripTime }
    } catch {}
    $null
}

function Get-WifiStatus($Pinger, [string]$PingTarget) {
    $info = [ordered]@{}
    foreach ($line in (netsh wlan show interfaces)) {
        $kv = Get-KV $line
        if ($kv -and -not $info.Contains($kv[0])) { $info[$kv[0]] = $kv[1] }
    }
    $adapterName = if ($info['Name']) { $info['Name'] } else { 'Wi-Fi' }
    $rx = $null; $tx = $null; $ip = $null; $gw = $null; $dns = @()
    try { $s = Get-NetAdapterStatistics -Name $adapterName -ErrorAction Stop; $rx = [int64]$s.ReceivedBytes; $tx = [int64]$s.SentBytes } catch {}
    try {
        $cfg = Get-NetIPConfiguration -InterfaceAlias $adapterName -ErrorAction Stop
        $ip = ($cfg.IPv4Address | Select-Object -First 1).IPAddress
        $gw = ($cfg.IPv4DefaultGateway | Select-Object -First 1).NextHop
        $dns = @($cfg.DNSServer | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses })
    } catch {}
    $num = { param($v) if ($v) { [double]($v -replace '[^\d.\-]', '') } else { $null } }
    [ordered]@{
        time = (Get-NowMs); state = $info['State']; ssid = $info['SSID']; bssid = $info['AP BSSID']
        band = $info['Band']; channel = $info['Channel']; radio = $info['Radio type']
        auth = $info['Authentication']; cipher = $info['Cipher']; profile = $info['Profile']
        signal = (& $num $info['Signal']); rssi = (& $num $info['Rssi'])
        rxRate = (& $num $info['Receive rate (Mbps)']); txRate = (& $num $info['Transmit rate (Mbps)'])
        adapter = $info['Description']; mac = $info['Physical address']
        ip = $ip; gateway = $gw; dns = $dns; rxBytes = $rx; txBytes = $tx
        pingNet = (Get-PingMs $Pinger $PingTarget)
        pingGateway = if ($gw) { Get-PingMs $Pinger $gw } else { $null }
        pingTarget = $PingTarget
    }
}

function Get-NearbyNetworks {
    $nets = New-Object System.Collections.ArrayList
    $net = $null; $bss = $null
    foreach ($line in (netsh wlan show networks mode=bssid)) {
        if ($line -match '^SSID \d+\s*:\s*(.*)$') {
            $net = [ordered]@{ ssid = $matches[1].Trim(); auth = $null; bssids = (New-Object System.Collections.ArrayList) }
            [void]$nets.Add($net); $bss = $null; continue
        }
        if (-not $net) { continue }
        if ($line -match '^\s+BSSID \d+\s*:\s*(.*)$') {
            $bss = [ordered]@{ bssid = $matches[1].Trim(); signal = $null; band = $null; channel = $null; radio = $null; stations = $null; utilization = $null }
            [void]$net.bssids.Add($bss); continue
        }
        $kv = Get-KV $line
        if (-not $kv) { continue }
        switch ($kv[0]) {
            'Authentication' { $net.auth = $kv[1] }
            'Signal' { if ($bss) { $bss.signal = [int]($kv[1] -replace '[^\d]', '') } }
            'Band' { if ($bss) { $bss.band = $kv[1] } }
            'Channel' { if ($bss) { $bss.channel = [int]($kv[1] -replace '[^\d]', '') } }
            'Radio type' { if ($bss) { $bss.radio = $kv[1] } }
            'Connected Stations' { if ($bss) { $bss.stations = [int]$kv[1] } }
            'Channel Utilization' { if ($bss -and $kv[1] -match '\((\d+)\s*%\)') { $bss.utilization = [int]$matches[1] } }
        }
    }
    , $nets
}

function Get-PublicIpInfo {
    $t = (Invoke-WebRequest 'https://1.1.1.1/cdn-cgi/trace' -UseBasicParsing -TimeoutSec 5).Content
    $h = @{}
    foreach ($l in ($t -split "`n")) { if ($l -match '^(\w+)=(.*)$') { $h[$matches[1]] = $matches[2].Trim() } }
    [ordered]@{ ip = $h.ip; colo = $h.colo; loc = $h.loc; time = (Get-NowMs) }
}

function Start-Collector($S, [string]$Root) {
    $dataDir = Join-Path $Root 'data'
    $usagePath = Join-Path $dataDir 'usage.json'
    $outagePath = Join-Path $dataDir 'outages.json'
    $pinger = New-Object System.Net.NetworkInformation.Ping

    $usage = ConvertTo-Hashtable (Read-JsonFile $usagePath)
    foreach ($k in @($usage.Keys)) { $usage[$k] = @{ rx = [double]$usage[$k].rx; tx = [double]$usage[$k].tx } }
    $S.usage = $usage.Clone()
    $S.outages = @(Read-JsonFile $outagePath @())

    $hist = New-Object System.Collections.Generic.List[object]
    $last = $null; $failStart = $null; $failCause = $null; $fails = 0
    $nextNet = [DateTime]::MinValue; $nextIp = [DateTime]::MinValue; $nextSave = (Get-Date).AddMinutes(1)
    $usageDirty = $false

    while ($true) {
        $t0 = Get-Date
        try {
            $cur = Get-WifiStatus $pinger '1.1.1.1'
            $gapSec = if ($last) { ($cur.time - $last.time) / 1000 } else { 0 }

            # --- throughput + daily usage ---
            $p = [ordered]@{ t = $cur.time; rssi = $cur.rssi; pingNet = $cur.pingNet; pingGw = $cur.pingGateway; down = $null; up = $null }
            if ($last -and $null -ne $cur.rxBytes -and $null -ne $last.rxBytes) {
                $dRx = $cur.rxBytes - $last.rxBytes; $dTx = $cur.txBytes - $last.txBytes
                if ($dRx -ge 0 -and $dTx -ge 0) {
                    $day = (Get-Date).ToString('yyyy-MM-dd')
                    if (-not $usage.ContainsKey($day)) { $usage[$day] = @{ rx = 0.0; tx = 0.0 } }
                    $usage[$day].rx += $dRx; $usage[$day].tx += $dTx
                    $usageDirty = $true
                    if ($gapSec -gt 0 -and $gapSec -lt 30) { $p.down = $dRx / $gapSec; $p.up = $dTx / $gapSec }
                }
            }
            $hist.Add($p)
            while ($hist.Count -gt 160) { $hist.RemoveAt(0) }
            $S.history = $hist.ToArray()

            # --- outage detection (ignores time the laptop was asleep) ---
            if ($gapSec -gt 30) { $failStart = $null; $fails = 0; $S.currentOutage = $null }
            $online = ($null -ne $cur.pingNet) -or ($null -ne (Get-PingMs $pinger '8.8.8.8'))
            if (-not $online) {
                $cause = if ($cur.state -ne 'connected') { 'Wi-Fi disconnected' } elseif ($null -eq $cur.pingGateway) { 'Router not responding' } else { 'Internet down (router OK)' }
                if (-not $failStart) { $failStart = $cur.time; $failCause = $cause }
                elseif ($cause -eq 'Internet down (router OK)') { $failCause = $cause }   # the most informative cause wins
                $fails++
                if ($fails -ge 2) { $S.currentOutage = [ordered]@{ start = $failStart; cause = $failCause } }
            } else {
                if ($S.currentOutage) {
                    $o = [ordered]@{ start = $failStart; end = $cur.time; durationSec = [math]::Round(($cur.time - $failStart) / 1000); cause = $failCause }
                    $list = @($o) + @($S.outages)
                    if ($list.Count -gt 1000) { $list = $list[0..999] }
                    $S.outages = $list
                    Write-JsonFile $outagePath $list
                    Add-DashEvent $S 'outage' 'Internet is back' "It was down for $(Format-Duration $o.durationSec) ($failCause)."
                }
                $failStart = $null; $fails = 0; $S.currentOutage = $null
            }

            $S.status = $cur
            $last = $cur

            if ((Get-Date) -ge $nextNet) { $S.networks = Get-NearbyNetworks; $nextNet = (Get-Date).AddSeconds(10) }
            if ((Get-Date) -ge $nextIp -and $online) {
                try { $S.publicIp = Get-PublicIpInfo; $nextIp = (Get-Date).AddMinutes(10) } catch { $nextIp = (Get-Date).AddMinutes(1) }
            }
            $S.usage = $usage.Clone()
            if ($usageDirty -and (Get-Date) -ge $nextSave) {
                $keep = @{}; foreach ($k in ($usage.Keys | Sort-Object -Descending | Select-Object -First 400)) { $keep[$k] = $usage[$k] }
                Write-JsonFile $usagePath $keep
                $usageDirty = $false; $nextSave = (Get-Date).AddMinutes(1)
            }
            $S.collectorError = $null
        } catch {
            $S.collectorError = "$($_.Exception.Message)"
        }
        $wait = 2000 - ((Get-Date) - $t0).TotalMilliseconds
        if ($wait -gt 50) { Start-Sleep -Milliseconds $wait }
    }
}
