# Background worker: per-app internet activity on this laptop. No admin rights needed.
#  - Data per app: Windows' own network usage records (the ones behind Settings >
#    Network > Data usage), read through the WinRT GetAttributedNetworkUsageAsync API.
#    Windows updates the totals about once a minute and keeps about 60 days of history
#    (the dashboard ignores days from before its data was reset - see Get-DataSince).
#  - Connections per app: netstat -ano (who each app is talking to right now).
#  - Time online per app: added up from the netstat samples.

function Get-OpenConnections {
    $list = New-Object System.Collections.ArrayList
    foreach ($line in (netstat -ano -p tcp) + (netstat -ano -p tcpv6)) {
        if ($line -notmatch '^\s*TCP\s+\S+\s+(\S+)\s+ESTABLISHED\s+(\d+)\s*$') { continue }
        $remote = $matches[1]; $procId = [int]$matches[2]
        $i = $remote.LastIndexOf(':')
        if ($i -lt 1) { continue }
        $ip = $remote.Substring(0, $i).Trim('[', ']'); $port = $remote.Substring($i + 1)
        if ($ip -match '^(127\.|0\.0\.0\.0$|::1$|::$|::ffff:127\.)') { continue }   # talking to itself
        if ($ip -like '::ffff:*') { $ip = $ip.Substring(7) }
        [void]$list.Add([pscustomobject]@{ ip = $ip; port = $port; procId = $procId })
    }
    , $list
}

function Initialize-UsageApi {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $null = [Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    if (-not ('WifiDash.Dos' -as [type])) {
        Add-Type -Namespace WifiDash -Name Dos -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern uint QueryDosDevice(string name, System.Text.StringBuilder target, int max);
'@
    }
    $listType = [System.Collections.Generic.IReadOnlyList[Windows.Networking.Connectivity.AttributedNetworkUsage]]
    $asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
    # "\device\harddiskvolume3" -> "c:"
    $vol = @{}
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        $sb = New-Object Text.StringBuilder 512
        $l = $d.Name.Substring(0, 2)
        if ([WifiDash.Dos]::QueryDosDevice($l, $sb, 512)) { $vol[$sb.ToString().ToLower()] = $l.ToLower() }
    }
    @{ await = $asTask.MakeGenericMethod($listType); states = (New-Object Windows.Networking.Connectivity.NetworkUsageStates); volumes = $vol }
}

# Per-app bytes for one time range, summed over the given connection profiles.
# Returns key -> @{ rx; tx } where key is a lower-case exe path, a Store app id, or 'system'.
function Get-AppUsage($Api, $Profiles, [DateTimeOffset]$From, [DateTimeOffset]$To) {
    $out = @{}
    foreach ($p in $Profiles) {
        $task = $Api.await.Invoke($null, @($p.GetAttributedNetworkUsageAsync($From, $To, $Api.states)))
        if (-not $task.Wait(20000)) { throw 'Windows took too long to report app data usage.' }
        foreach ($u in $task.Result) {
            $k = Convert-UsageId $Api $u.AttributionId
            if (-not $out.ContainsKey($k)) { $out[$k] = @{ rx = 0.0; tx = 0.0 } }
            $out[$k].rx += $u.BytesReceived; $out[$k].tx += $u.BytesSent
        }
    }
    $out
}

function Convert-UsageId($Api, [string]$Id) {
    if (-not $Id -or $Id -eq 'System') { return 'system' }
    $lc = $Id.ToLower()
    if ($lc -match '^(\\device\\harddiskvolume\d+)(\\.*)$' -and $Api.volumes[$matches[1]]) { return $Api.volumes[$matches[1]] + $matches[2] }
    $lc
}

# The same key for a running process, so live connections and data usage line up.
function Get-ProcessKey([string]$Path) {
    if (-not $Path) { return $null }
    $p = $Path.ToLower()
    # Store apps: ...\windowsapps\Name_Version_Arch_Res_PublisherId\... -> Name_PublisherId
    if ($p -match '\\windowsapps\\([^\\_]+)_[^\\_]*_[^\\_]*_[^\\_]*_([^\\_]+)\\') { return "$($matches[1])_$($matches[2])" }
    $p
}

# Friendly name for an app key (exe description, or a Store app's display name);
# remembered in $Names (key -> name).
function Resolve-AppName([hashtable]$Names, [hashtable]$DescCache, [string]$Key, [string]$Path) {
    if ($Names[$Key]) { return $Names[$Key] }
    if ($Key -eq 'system') { $n = 'Windows (system)' }
    elseif ($Key -match '^[a-z]:\\') {
        $real = if ($Path) { $Path } else { $Key }
        if (-not $DescCache.ContainsKey($real)) {
            $desc = ''
            try { if (Test-Path -LiteralPath $real) { $desc = [Diagnostics.FileVersionInfo]::GetVersionInfo($real).FileDescription } } catch {}
            $DescCache[$real] = "$desc".Trim()
        }
        $n = if ($DescCache[$real]) { $DescCache[$real] } else { [IO.Path]::GetFileNameWithoutExtension($Key) }
    } else {
        # Store app id like spotifyab.spotifymusic_zpdnekdrzrea0 -> "Spotify Music"
        $n = (($Key -split '_')[0] -split '\.')[-1]
        $pkg = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.PackageFamilyName -eq $Key } | Select-Object -First 1
        if ($pkg) {
            $n = ($pkg.Name -split '\.')[-1]
            try {
                $dn = ([xml](Get-Content -LiteralPath (Join-Path $pkg.InstallLocation 'AppxManifest.xml') -Raw)).Package.Properties.DisplayName
                if ($dn -and $dn -notlike 'ms-resource:*') { $n = $dn }
            } catch {}
        }
        $n = (Get-Culture).TextInfo.ToTitleCase(($n -creplace '([a-z])([A-Z])', '$1 $2'))
    }
    $Names[$Key] = $n
    $n
}

# Past days of Windows' per-app records to load, newest first: yesterday back to $Max days ago,
# but none from before the day the data was reset.
function Get-HistoryDaysToFill([DateTime]$Today, [DateTime]$Since, [int]$Max = 60) {
    for ($i = 1; $i -le $Max; $i++) {
        $d = $Today.Date.AddDays(-$i)
        if ($d -lt $Since.Date) { break }
        $d.ToString('yyyy-MM-dd')
    }
}

# Time online for one update: each app NAME gets the update's seconds once, even when several
# programs share the name (two WebView2 versions, or the same program seen with and without its
# path), and never more than the day has had so far. Most connections = the name's total.
function Add-AppTimeOnline([hashtable]$Today, $Apps, [double]$Dt, [double]$NowMs, [double]$DaySoFarSec) {
    $byName = @{}
    foreach ($a in $Apps) {
        if (-not $byName.ContainsKey($a.name)) { $byName[$a.name] = @{ conns = 0; exe = $a.exe } }
        $byName[$a.name].conns += [int]$a.conns
    }
    foreach ($n in $byName.Keys) {
        if (-not $Today.ContainsKey($n)) { $Today[$n] = @{ seconds = 0.0; firstSeen = $NowMs; lastSeen = $NowMs; peakConns = 0; exe = $byName[$n].exe } }
        $d = $Today[$n]
        $d.seconds = [math]::Min([double]$d.seconds + $Dt, $DaySoFarSec)
        $d.lastSeen = $NowMs
        if ($byName[$n].conns -gt [int]$d.peakConns) { $d.peakConns = $byName[$n].conns }
    }
}

# Times counted before Add-AppTimeOnline existed could be double: no app can have been online
# longer than from midnight to when it was last seen.
function Repair-AppTimeOnline([hashtable]$Daily) {
    foreach ($day in $Daily.Keys) {
        $start = ([DateTimeOffset][datetime]::ParseExact($day, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).ToUnixTimeMilliseconds()
        foreach ($d in $Daily[$day].Values) {
            if (-not $d.lastSeen) { continue }
            $cap = [math]::Min(86400.0, [math]::Max(0.0, ([double]$d.lastSeen - $start) / 1000))
            if ([double]$d.seconds -gt $cap) { $d.seconds = $cap }
        }
    }
}

function Read-AppUsageFile([string]$Path) {
    $saved = Read-JsonFile $Path
    $days = @{}
    foreach ($p in @(if ($saved.days) { $saved.days.PSObject.Properties })) {
        $h = @{}; foreach ($a in $p.Value.PSObject.Properties) { $h[$a.Name] = @{ rx = [double]$a.Value.rx; tx = [double]$a.Value.tx } }
        $days[$p.Name] = $h
    }
    @{ names = (ConvertTo-Hashtable $saved.names); days = $days }
}

# ---------------------------------------------------------------------------------
# Live worker (every 5 s): connections and today's data per app, biggest data user first.
# ---------------------------------------------------------------------------------
function Start-AppMonitor($S, [string]$Root) {
    $dataDir = Join-Path $Root 'data'
    $appsPath = Join-Path $dataDir 'apps.json'          # time online per app per day
    $sinceKey = (Get-DataSince $dataDir).ToString('yyyy-MM-dd')
    $daily = ConvertTo-Hashtable (Read-JsonFile $appsPath)
    foreach ($d in @($daily.Keys)) {
        if ($d -lt $sinceKey) { $daily.Remove($d); continue }   # from before the data was reset
        $day = ConvertTo-Hashtable $daily[$d]
        foreach ($a in @($day.Keys)) { $day[$a] = ConvertTo-Hashtable $day[$a] }
        $daily[$d] = $day
    }
    Repair-AppTimeOnline $daily
    $names = (Read-AppUsageFile (Join-Path $dataDir 'app-usage.json')).names

    $api = $null
    try { $api = Initialize-UsageApi } catch { $S.appLiveError = "Windows' per-app data counters aren't available: $($_.Exception.Message)" }

    $procCache = @{}; $descCache = @{}; $dnsCache = @{}; $dnsPending = @{}
    $lastTick = $null; $nextSave = (Get-Date).AddMinutes(1); $dirty = $false
    # Windows refreshes per-app counters only about once a minute, so per-second speed per
    # app isn't knowable; instead keep 5 minutes of snapshots and report "data in the last 5 min".
    $snaps = New-Object System.Collections.Generic.List[object]
    $RecentWindowSec = 300

    $describe = {
        param([int]$procId)
        $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
        $c = $procCache[$procId]
        if ($c -and $p -and $c.started -eq "$($p.StartTime)") { return $c }
        if (-not $p) { return @{ name = "Process $procId"; exe = ''; key = "pid:$procId"; started = '' } }
        $exe = $p.ProcessName; $path = $null
        try { $path = $p.Path } catch {}
        $key = Get-ProcessKey $path
        if ($procId -eq 4) { $key = 'system'; $name = 'Windows (system)' }
        elseif ($exe -eq 'svchost') {
            # many Windows services share svchost.exe; name the service so it's recognisable
            try {
                $svc = @(Get-CimInstance Win32_Service -Filter "ProcessId=$procId" -ErrorAction Stop | ForEach-Object { $_.DisplayName -replace '_[0-9a-f]{4,}$', '' })
                $name = if ($svc.Count) { "Windows service: $($svc[0])" + $(if ($svc.Count -gt 1) { " (+$($svc.Count - 1))" }) } else { 'Windows service' }
            } catch { $name = 'Windows service' }
            $key = "svc:$name"
        } elseif ($key) { $name = Resolve-AppName $names $descCache $key $path }
        else { $name = $exe; $key = "exe:$exe" }
        $c = @{ name = $name; exe = $exe; key = $key; started = "$($p.StartTime)" }
        $procCache[$procId] = $c
        $c
    }

    $hostName = {
        param([string]$ip)
        if ($dnsCache.ContainsKey($ip)) { return $dnsCache[$ip] }
        $t = $dnsPending[$ip]
        if ($t) {
            if ($t.IsCompleted) {
                $h = ''
                if (-not $t.IsFaulted -and $t.Result.HostName -ne $ip) { $h = $t.Result.HostName }
                $dnsCache[$ip] = $h; $dnsPending.Remove($ip)
                return $h
            }
        } elseif ($dnsPending.Count -lt 40) {
            try { $dnsPending[$ip] = [Net.Dns]::GetHostEntryAsync($ip) } catch { $dnsCache[$ip] = '' }
        }
        ''
    }

    while ($true) {
        $t0 = Get-Date
        try {
            $now = Get-Date; $nowMs = Get-NowMs
            $dayKey = $now.ToString('yyyy-MM-dd')

            # ---------- data per app on the current network: since midnight, and in the last 5 minutes ----------
            $live = @{}; $recent = @{}; $recentSec = 0; $profName = $null
            if ($api) {
                try {
                    $prof = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
                    if ($prof) {
                        $live = Get-AppUsage $api @($prof) ([DateTimeOffset]$now.Date) ([DateTimeOffset]$now)
                        $profName = $prof.ProfileName
                        # start over at midnight, on a network change, or after sleep (gap > 30 s)
                        if ($snaps.Count -and ($snaps[$snaps.Count - 1].day -ne $dayKey -or $snaps[$snaps.Count - 1].net -ne $profName -or
                                ($now - $snaps[$snaps.Count - 1].at).TotalSeconds -gt 30)) { $snaps.Clear() }
                        $snaps.Add(@{ at = $now; day = $dayKey; net = $profName; data = $live })
                        while ($snaps.Count -gt 1 -and ($now - $snaps[0].at).TotalSeconds -gt $RecentWindowSec) { $snaps.RemoveAt(0) }
                        $old = $snaps[0]; $recentSec = ($now - $old.at).TotalSeconds
                        foreach ($k in $live.Keys) {
                            $p = $old.data[$k]
                            $rx = $live[$k].rx - $(if ($p) { $p.rx } else { 0 }); $tx = $live[$k].tx - $(if ($p) { $p.tx } else { 0 })
                            if ($rx -gt 0 -or $tx -gt 0) { $recent[$k] = @{ rx = [math]::Max(0, $rx); tx = [math]::Max(0, $tx) } }
                        }
                    }
                    $S.appLiveError = $null
                } catch { $S.appLiveError = "Couldn't read app data usage: $($_.Exception.Message)" }
            }

            # ---------- connections per app ----------
            $conns = Get-OpenConnections
            $apps = @{}
            $getApp = {
                param($key, $name, $exe)
                if (-not $apps.ContainsKey($key)) { $apps[$key] = @{ key = $key; name = $name; exe = $exe; pids = @{}; conns = 0; remotes = @{} } }
                $apps[$key]
            }
            foreach ($c in $conns) {
                $info = & $describe $c.procId
                $a = & $getApp $info.key $info.name $info.exe
                $a.pids[$c.procId] = $true; $a.conns++
                if (-not $a.remotes.ContainsKey($c.ip)) { $a.remotes[$c.ip] = @{ ip = $c.ip; ports = @{}; count = 0 } }
                $a.remotes[$c.ip].ports[$c.port] = $true; $a.remotes[$c.ip].count++
            }
            # apps moving data right now without a TCP connection (games / calls often use UDP)
            foreach ($k in $recent.Keys) {
                if (-not $apps.ContainsKey($k)) { $null = & $getApp $k (Resolve-AppName $names $descCache $k $null) ([IO.Path]::GetFileNameWithoutExtension($k)) }
            }

            # ---------- time online per app per day (ignores gaps such as sleep) ----------
            $dt = if ($lastTick) { [math]::Min(15, ($now - $lastTick).TotalSeconds) } else { 0 }
            $lastTick = $now
            if (-not $daily.ContainsKey($dayKey)) { $daily[$dayKey] = @{} }
            $today = $daily[$dayKey]
            if ($apps.Count) { Add-AppTimeOnline $today @($apps.Values) $dt $nowMs ($now - $now.Date).TotalSeconds; $dirty = $true }

            $list = foreach ($a in $apps.Values) {
                $rem = foreach ($r in ($a.remotes.Values | Sort-Object { $_.count } -Descending)) {
                    [ordered]@{ ip = $r.ip; host = (& $hostName $r.ip); ports = @($r.ports.Keys | Sort-Object); count = $r.count }
                }
                $u = $live[$a.key]; $rc = $recent[$a.key]
                [ordered]@{
                    name = $a.name; exe = $a.exe; key = $a.key; pids = @($a.pids.Keys); conns = $a.conns
                    remotes = @($rem | Select-Object -First 12); remoteCount = $a.remotes.Count
                    todaySec = [math]::Round($today[$a.name].seconds)
                    rxRecent = if ($rc) { $rc.rx } else { 0 }; txRecent = if ($rc) { $rc.tx } else { 0 }
                    rxToday = if ($u) { $u.rx } else { $null }; txToday = if ($u) { $u.tx } else { $null }
                }
            }
            # biggest data user today first
            $list = @($list | Sort-Object { [double]$_.rxToday + [double]$_.txToday }, { $_.conns } -Descending)
            $days = [ordered]@{}
            foreach ($k in ($daily.Keys | Sort-Object -Descending | Select-Object -First 14)) { $days[$k] = $daily[$k] }
            $S.apps = [ordered]@{ updated = $nowMs; now = $list; days = $days; totalConns = $conns.Count; usageApi = [bool]$api; recentSec = [math]::Round($recentSec); network = $profName }
            $S.appsError = $null

            if ($procCache.Count -gt 500) { $procCache.Clear() }
            if ($dirty -and $now -ge $nextSave) {
                $keep = @{}; foreach ($k in ($daily.Keys | Sort-Object -Descending | Select-Object -First 60)) { $keep[$k] = $daily[$k] }
                $daily = $keep; Write-JsonFile $appsPath $daily; $dirty = $false; $nextSave = $now.AddMinutes(1)
            }
        } catch {
            $S.appsError = "$($_.Exception.Message)"
        }
        $wait = 5000 - ((Get-Date) - $t0).TotalMilliseconds
        if ($wait -gt 50) { Start-Sleep -Milliseconds $wait }
    }
}

# ---------------------------------------------------------------------------------
# History worker: data per app per day over all saved Wi-Fi networks. Re-reads today
# every minute and fills in the past ~60 days that Windows keeps, one day at a time.
# Finished days are cached in data/app-usage.json so restarts are instant.
# ---------------------------------------------------------------------------------
function Start-AppHistory($S, [string]$Root) {
    $usagePath = Join-Path (Join-Path $Root 'data') 'app-usage.json'
    $file = Read-AppUsageFile $usagePath
    $names = $file.names; $usageDays = $file.days
    $dataDir = Join-Path $Root 'data'
    $sinceKey = (Get-DataSince $dataDir).ToString('yyyy-MM-dd')
    foreach ($k in @($usageDays.Keys)) { if ($k -lt $sinceKey) { $usageDays.Remove($k) } }   # from before the data was reset
    $descCache = @{}
    $S.appUsageDays = $usageDays.Clone(); $S.appNames = $names.Clone()
    try { $api = Initialize-UsageApi } catch { $S.appUsageError = "Windows' per-app data counters aren't available: $($_.Exception.Message)"; return }

    $nextToday = [DateTime]::MinValue; $lastDay = ''; $dirty = $false; $nextSave = (Get-Date).AddMinutes(1)
    while ($true) {
        try {
            $now = Get-Date; $dayKey = $now.ToString('yyyy-MM-dd')
            if ($lastDay -and $lastDay -ne $dayKey) { $usageDays.Remove($lastDay); $nextToday = [DateTime]::MinValue }  # re-read yesterday in full after midnight
            $lastDay = $dayKey
            $wifi = @([Windows.Networking.Connectivity.NetworkInformation]::GetConnectionProfiles() | Where-Object { $_.IsWlanConnectionProfile })
            $worked = $false
            if ($now -ge $nextToday) {
                $usageDays[$dayKey] = Get-AppUsage $api $wifi ([DateTimeOffset]$now.Date) ([DateTimeOffset]$now)
                $nextToday = $now.AddMinutes(1); $worked = $true
            } else {
                foreach ($k in @(Get-HistoryDaysToFill $now (Get-DataSince $dataDir))) {
                    if ($usageDays.ContainsKey($k)) { continue }
                    $d = [datetime]::ParseExact($k, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                    $usageDays[$k] = Get-AppUsage $api $wifi ([DateTimeOffset]$d) ([DateTimeOffset]$d.AddDays(1))
                    $dirty = $true; $worked = $true
                    break
                }
            }
            if ($worked) {
                foreach ($day in $usageDays.Values) { foreach ($key in $day.Keys) { if (-not $names[$key]) { $null = Resolve-AppName $names $descCache $key $null; $dirty = $true } } }
                $S.appUsageDays = $usageDays.Clone(); $S.appNames = $names.Clone()
                $S.appHistoryProgress = @($usageDays.Keys).Count
            }
            if ($dirty -and $now -ge $nextSave) {
                $past = @{}; foreach ($k in ($usageDays.Keys | Where-Object { $_ -ne $dayKey } | Sort-Object -Descending | Select-Object -First 90)) { $past[$k] = $usageDays[$k] }
                Write-JsonFile $usagePath ([ordered]@{ names = $names; days = $past }); $dirty = $false; $nextSave = $now.AddMinutes(1)
            }
            $S.appUsageError = $null
            if ($worked) { Start-Sleep -Milliseconds 500 } else { Start-Sleep -Seconds 5 }
        } catch {
            $S.appUsageError = "Couldn't read app data history: $($_.Exception.Message)"
            Start-Sleep -Seconds 30
        }
    }
}

