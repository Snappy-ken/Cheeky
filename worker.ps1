# Background worker: owns the router login. Polls devices / router health, spots new
# devices, runs block schedules, and carries out commands queued by the web server.

function Test-RuleActive($Rule, [DateTime]$Now) {
    $from = [TimeSpan]::Parse($Rule.from); $to = [TimeSpan]::Parse($Rule.to); $t = $Now.TimeOfDay
    $days = @($Rule.days | ForEach-Object { [int]$_ })
    $today = [int]$Now.DayOfWeek; $yesterday = ($today + 6) % 7
    if ($from -lt $to) { return ($days -contains $today) -and $t -ge $from -and $t -lt $to }
    # overnight window, e.g. 22:00 -> 06:00: belongs to the day it starts on
    (($days -contains $today) -and $t -ge $from) -or (($days -contains $yesterday) -and $t -lt $to)
}

function Start-RouterWorker($S, [string]$Root) {
    . (Join-Path $Root 'router.ps1')
    . (Join-Path $Root 'house.ps1')
    $dataDir = Join-Path $Root 'data'
    $knownPath = Join-Path $dataDir 'devices.json'
    $schedPath = Join-Path $dataDir 'schedules.json'
    $statePath = Join-Path $dataDir 'schedule-state.json'
    $housePath = Join-Path $dataDir 'house.json'

    # On the very first start, quietly learn every device seen during the first minute
    # (the router's first list is sometimes incomplete) instead of alerting about them.
    $W = @{ firstRun = -not (Test-Path $knownPath); knownDirty = $false }
    $W.seedUntil = if ($W.firstRun) { (Get-Date).AddMinutes(1) } else { [DateTime]::MinValue }
    $known = ConvertTo-Hashtable (Read-JsonFile $knownPath)
    foreach ($k in @($known.Keys)) { $known[$k] = ConvertTo-Hashtable $known[$k] }
    $W.schedules = @(Read-JsonFile $schedPath @())
    $st = Read-JsonFile $statePath
    $ruleState = ConvertTo-Hashtable $st.rules
    $W.schedBlocked = @($st.blocked | Where-Object { $_ })
    $S.schedules = $W.schedules

    $ownMac = Get-OwnWifiMac
    $next = @{ devices = [DateTime]::MinValue; health = [DateTime]::MinValue; sched = [DateTime]::MinValue; wifi = [DateTime]::MinValue; saveKnown = (Get-Date).AddMinutes(5)
               house = [DateTime]::MinValue; saveHouse = (Get-Date).AddMinutes(1) }

    # Whole-house usage for the FUP board (house.ps1). $houseRun holds what only this run knows: the
    # laptop's adapter counters and the dashboard's own router traffic at the last reading.
    # (Not "$H": PowerShell names ignore case, and the health check below uses $h.)
    $house = Read-HouseState $housePath
    if (-not $S.houseSettings) { $S.houseSettings = Read-FupSettings (Join-Path $dataDir 'fup-settings.json') }
    $S.houseDays = $house.days.Clone()
    $S.houseState = [ordered]@{ since = $house.since; last = $(if ($house.last) { $house.last.time }); error = $null; lost = @($house.lost) }
    $houseRun = @{ strikes = 0; lap = $null; io = $null; lastTry = $null; lastGood = $null; lastFail = $null; slow = $true; dirty = $false }


    $saveSchedState = { Write-JsonFile $statePath ([ordered]@{ rules = $ruleState; blocked = @($W.schedBlocked) }) }
    $displayName = { param($mac) $k = $known[$mac]; if ($k -and $k.nickname) { $k.nickname } elseif ($k -and $k.name) { $k.name } else { $mac } }

    $refreshDevices = {
        $d = Get-RouterDevices
        $now = Get-NowMs
        $list = @()
        $seen = @{}
        foreach ($r in $d.devices) {
            $mac = $r.mac; $seen[$mac] = $true
            $k = $known[$mac]
            if (-not $k -and $r.status -eq 'Online') {
                $k = @{ nickname = ''; name = $r.name; ip = $r.ip; firstSeen = $now; lastSeen = $now; seeded = $W.firstRun }
                $known[$mac] = $k; $W.knownDirty = $true
                Write-JsonFile $knownPath $known
                if (-not $W.firstRun -and $mac -ne $ownMac) {
                    $nm = if ($r.name) { $r.name } else { 'Unknown device' }
                    Add-DashEvent $S 'newdevice' 'New device on your Wi-Fi' "$nm ($($r.ip)) just joined. Open the dashboard to block it if you don't know it." $mac
                }
            }
            if ($k -and $r.status -eq 'Online') {
                $k.lastSeen = $now; $W.knownDirty = $true
                if ($r.name) { $k.name = $r.name }
                if ($r.ip) { $k.ip = $r.ip }
            }
            $list += [ordered]@{
                mac = $mac; ip = $r.ip; name = $r.name; nickname = if ($k) { $k.nickname } else { '' }
                status = $r.status; port = $r.port; conn = $r.conn; online = $r.online; blocked = $r.blocked
                firstSeen = if ($k) { $k.firstSeen } else { $null }; lastSeen = if ($k) { $k.lastSeen } else { $null }
                isNew = [bool]($k -and -not $k.seeded -and ($now - $k.firstSeen) -lt 86400000)
                own = ($mac -eq $ownMac)
            }
        }
        foreach ($mac in $known.Keys) {
            if ($seen[$mac]) { continue }
            $k = $known[$mac]
            $list += [ordered]@{
                mac = $mac; ip = $k.ip; name = $k.name; nickname = $k.nickname; status = 'Offline'; port = ''; conn = ''; online = ''
                blocked = $false; firstSeen = $k.firstSeen; lastSeen = $k.lastSeen; isNew = $false; own = ($mac -eq $ownMac)
            }
        }
        $S.devices = [ordered]@{ devices = $list; filterEnabled = $d.filterEnabled; ownMac = $ownMac; updated = $now }
        $W.firstRun = (Get-Date) -lt $W.seedUntil
    }

    $runSchedules = {
        $now = Get-Date
        $changed = $false
        $activeMacs = @{}
        foreach ($r in $W.schedules) { if ($r.enabled -ne $false -and (Test-RuleActive $r $now)) { $activeMacs[$r.mac] = $true } }
        foreach ($r in $W.schedules) {
            if ($r.enabled -eq $false) { continue }
            $active = Test-RuleActive $r $now
            $prev = $ruleState[$r.id]
            if ($active -and $prev -ne $true) {
                Block-RouterDevice $r.mac (& $displayName $r.mac) $ownMac
                if ($W.schedBlocked -notcontains $r.mac) { $W.schedBlocked = @($W.schedBlocked) + $r.mac }
                Add-DashEvent $S 'schedule' "Blocked $(& $displayName $r.mac)" "Scheduled block ($($r.from)-$($r.to)) started." $r.mac
            } elseif (-not $active -and $prev -eq $true -and -not $activeMacs[$r.mac] -and $W.schedBlocked -contains $r.mac) {
                Unblock-RouterDevice $r.mac
                $W.schedBlocked = @($W.schedBlocked | Where-Object { $_ -ne $r.mac })
                Add-DashEvent $S 'schedule' "Unblocked $(& $displayName $r.mac)" "Scheduled block ($($r.from)-$($r.to)) ended." $r.mac
            }
            if ($prev -ne $active) { $ruleState[$r.id] = $active; $changed = $true }
        }
        if ($changed) { & $saveSchedState }
    }

    $runCommand = {
        param($c)
        switch ($c.op) {
            'block' { Block-RouterDevice $c.mac (& $displayName $c.mac.ToUpper()) $ownMac }
            'unblock' {
                Unblock-RouterDevice $c.mac
                $W.schedBlocked = @($W.schedBlocked | Where-Object { $_ -ne $c.mac.ToUpper() }); & $saveSchedState
            }
            'rename' {
                $mac = $c.mac.ToUpper()
                if (-not $known[$mac]) { $known[$mac] = @{ nickname = ''; name = ''; ip = ''; firstSeen = (Get-NowMs); lastSeen = $null; seeded = $true } }
                $nick = ([string]$c.nickname).Trim()
                if ($nick.Length -gt 40) { $nick = $nick.Substring(0, 40) }
                $known[$mac].nickname = $nick
                Write-JsonFile $knownPath $known
            }
            'forget' { $known.Remove($c.mac.ToUpper()); Write-JsonFile $knownPath $known }
            'addSchedule' {
                $mac = $c.mac.ToUpper()
                if ($mac -eq $ownMac) { throw "Can't schedule this laptop - it would cut off the dashboard." }
                if ($c.from -notmatch '^\d{2}:\d{2}$' -or $c.to -notmatch '^\d{2}:\d{2}$' -or $c.from -eq $c.to) { throw 'Pick a start and end time.' }
                $days = @($c.days | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 0 -and $_ -le 6 } | Sort-Object -Unique)
                if (-not $days.Count) { throw 'Pick at least one day.' }
                $r = [ordered]@{ id = [guid]::NewGuid().ToString('N').Substring(0, 8); mac = $mac; from = $c.from; to = $c.to; days = $days; enabled = $true }
                $W.schedules = @($W.schedules) + @($r)
                Write-JsonFile $schedPath $W.schedules
                $S.schedules = $W.schedules
                & $runSchedules
            }
            'deleteSchedule' {
                $r = $W.schedules | Where-Object { $_.id -eq $c.id } | Select-Object -First 1
                if (-not $r) { throw 'Schedule not found.' }
                $W.schedules = @($W.schedules | Where-Object { $_.id -ne $c.id })
                Write-JsonFile $schedPath $W.schedules
                $S.schedules = $W.schedules
                $stillActive = @($W.schedules | Where-Object { $_.mac -eq $r.mac -and (Test-RuleActive $_ (Get-Date)) }).Count
                if ($ruleState[$r.id] -and -not $stillActive -and $W.schedBlocked -contains $r.mac) {
                    Unblock-RouterDevice $r.mac
                    $W.schedBlocked = @($W.schedBlocked | Where-Object { $_ -ne $r.mac })
                }
                $ruleState.Remove($r.id); & $saveSchedState
            }
            'setPassword' {
                $pw = [string]$c.password
                if ($pw -notmatch '^[\x20-\x7E]{8,63}$') { throw 'Password must be 8-63 normal keyboard characters.' }
                $nets = @(Get-WifiConfig | Where-Object { @($c.domains) -contains $_.domain })
                if (-not $nets.Count) { throw 'Pick at least one network.' }
                $mySsid = $S.status.ssid
                $notes = @()
                # change the network this laptop is on last, so the others are done before we drop off
                foreach ($n in ($nets | Sort-Object { $_.ssid -eq $mySsid })) {
                    Set-WifiPassword $n.domain $pw
                    $profiles = (netsh wlan show profiles) -join "`n"
                    if ($profiles -match ":\s*$([regex]::Escape($n.ssid))\s*(\r?\n|$)") {
                        $out = netsh wlan set profileparameter name="$($n.ssid)" keyMaterial="$pw"
                        if ($LASTEXITCODE -eq 0) { $notes += "This laptop's saved password for $($n.ssid) was updated." }
                        else { $notes += "Couldn't update this laptop's saved password for $($n.ssid) - reconnect manually: $out" }
                    }
                    if ($n.ssid -eq $mySsid) {
                        Start-Sleep 6
                        $null = netsh wlan connect name="$($n.ssid)"
                        for ($i = 0; $i -lt 20; $i++) { Start-Sleep 2; if ((netsh wlan show interfaces) -match '^\s+State\s*:\s*connected') { break } }
                    }
                }
                $check = @(Get-WifiConfig | Where-Object { @($c.domains) -contains $_.domain -and $_.key -ne $pw })
                if ($check.Count) { throw "Router didn't save the new password for: $(($check | ForEach-Object { $_.ssid }) -join ', ')" }
                Add-DashEvent $S 'wifi' 'Wi-Fi password changed' "New password set for $(($nets | ForEach-Object { $_.ssid }) -join ' and '). Everyone else must reconnect with it."
                return ($notes -join ' ')
            }
            'setName' {
                $new = ([string]$c.name)
                if ($new -notmatch '^[\x20-\x7E]{1,32}$' -or $new -ne $new.Trim()) { throw 'Name must be 1-32 normal keyboard characters, with no space at the start or end.' }
                $all = @(Get-WifiConfig)
                $nets = @($all | Where-Object { @($c.domains) -contains $_.domain })
                if (-not $nets.Count) { throw 'Pick at least one network.' }
                if ($nets.Count -eq 1 -and $nets[0].ssid -eq $new) { throw "It's already called $new." }
                $clash = @($all | Where-Object { @($c.domains) -notcontains $_.domain -and $_.ssid -eq $new -and $_.enabled })
                if ($clash.Count) { throw "Another of your networks ($($clash[0].band)) is already called $new - tick it too, or pick a different name." }
                $mySsid = $S.status.ssid
                $notes = @()
                foreach ($n in ($nets | Sort-Object { $_.ssid -eq $mySsid })) {
                    $old = $n.ssid
                    Set-WifiName $n.domain $new
                    if ($old -eq $mySsid) {
                        # Give this laptop a saved profile for the new name (copied from the old one, with the
                        # router's password) so it can rejoin on its own.
                        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("wifidash-" + [guid]::NewGuid().ToString('N'))
                        $null = New-Item -ItemType Directory $tmp
                        try {
                            $null = netsh wlan export profile name="$old" folder="$tmp"
                            $f = Get-ChildItem $tmp -Filter *.xml | Select-Object -First 1
                            if ($f -and $n.key) {
                                [xml]$x = Get-Content -LiteralPath $f.FullName -Raw
                                $ns = New-Object Xml.XmlNamespaceManager $x.NameTable; $ns.AddNamespace('w', $x.DocumentElement.NamespaceURI)
                                $x.SelectSingleNode('/w:WLANProfile/w:name', $ns).InnerText = $new
                                $ssidNode = $x.SelectSingleNode('/w:WLANProfile/w:SSIDConfig/w:SSID', $ns)
                                $ssidNode.SelectSingleNode('w:name', $ns).InnerText = $new
                                $hex = $ssidNode.SelectSingleNode('w:hex', $ns)
                                if ($hex) { $hex.InnerText = -join ([Text.Encoding]::UTF8.GetBytes($new) | ForEach-Object { $_.ToString('X2') }) }
                                $sec = $x.SelectSingleNode('/w:WLANProfile/w:MSM/w:security', $ns)
                                $sk = $sec.SelectSingleNode('w:sharedKey', $ns)
                                if (-not $sk) {
                                    $sk = $x.CreateElement('sharedKey', $x.DocumentElement.NamespaceURI); [void]$sec.AppendChild($sk)
                                    foreach ($e in 'keyType', 'protected', 'keyMaterial') { [void]$sk.AppendChild($x.CreateElement($e, $x.DocumentElement.NamespaceURI)) }
                                }
                                $sk.SelectSingleNode('w:keyType', $ns).InnerText = 'passPhrase'
                                $sk.SelectSingleNode('w:protected', $ns).InnerText = 'false'
                                $sk.SelectSingleNode('w:keyMaterial', $ns).InnerText = $n.key
                                $newFile = Join-Path $tmp 'new.xml'; $x.Save($newFile)
                                $out = netsh wlan add profile filename="$newFile" user=current
                                if ($LASTEXITCODE -ne 0) { $notes += "Couldn't save the new network on this laptop - connect to $new manually: $out" }
                            } else { $notes += "Connect this laptop to $new manually (couldn't copy its saved settings)." }
                        } finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
                        Start-Sleep 8
                        for ($i = 0; $i -lt 20; $i++) {
                            $null = netsh wlan connect name="$new"
                            Start-Sleep 3
                            if ((netsh wlan show interfaces) -match "^\s+SSID\s*:\s*$([regex]::Escape($new))\s*$") { break }
                        }
                    }
                }
                $check = @(Get-WifiConfig | Where-Object { @($c.domains) -contains $_.domain -and $_.ssid -ne $new })
                if ($check.Count) { throw "Router didn't save the new name for: $(($check | ForEach-Object { $_.band }) -join ', ')" }
                $S.wifi = @(foreach ($n in (Get-WifiConfig)) { [ordered]@{ domain = $n.domain; ssid = $n.ssid; band = $n.band; enabled = $n.enabled } })
                Add-DashEvent $S 'wifi' 'Wi-Fi name changed' "$(($nets | ForEach-Object { "$($_.ssid) ($($_.band))" }) -join ' and ') is now called $new. Other devices must pick the new name and enter the password again."
                return ($notes -join ' ')
            }
            'refresh' { }
            default { throw "Unknown action $($c.op)" }
        }
    }

    # One reading of the router's fibre counter: adds what the house used since the last reading
    # to the day totals (this laptop's part separately), keeps 5 minutes of live speed, raises
    # FUP alerts and saves. Runs every 2 s while the FUP tab is on screen, every minute otherwise.
    $houseTick = {
        $c = Get-HouseCounters
        $now = [double](Get-NowMs)
        $boot = $null
        if ($S.health -and $null -ne $S.health.uptimeSec -and $S.health.time) { $boot = [double]$S.health.time - [double]$S.health.uptimeSec * 1000 }
        $reading = @{ rx = $c.rx; tx = $c.tx; time = $now; boot = $boot }
        $lap = Get-LaptopCounters $ownMac
        $io = @{ resp = $script:RouterIo.resp; req = $script:RouterIo.req; n = $script:RouterIo.n }
        $r = Update-HouseState $house $houseRun $reading $lap $io {
            # the count went down: read the router's uptime now (and share it) instead of trusting the minute-old one
            $u = Get-RouterUptime
            if ($null -eq $u) { return $null }
            $at = [double](Get-NowMs)
            if ($S.health) { $S.health.uptimeSec = $u; $S.health.time = $at }
            $at - $u * 1000
        }
        if ($r.sample) {
            $live = @($S.houseLive) + @($r.sample)
            if ($live.Count -gt 150) { $live = $live[($live.Count - 150)..($live.Count - 1)] }
            $S.houseLive = $live
        }
        if ($r.reset) { $next.saveHouse = [DateTime]::MinValue }
        if ($r.counted -or $r.lost) { $houseRun.dirty = $true }
        if (-not $r.counted -and $houseRun.strikes) { return }   # a misread: nothing new to publish
        $S.houseDays = $house.days.Clone()
        $S.houseState = [ordered]@{ since = $house.since; last = $now; error = $null; lost = @($house.lost) }

        $sum = Get-FupSummary $house.days $S.houseSettings (Get-Date) ([double]$house.since)
        if (-not $house.alerted -or $house.alerted.cycle -ne $sum.cycleStart) { $house.alerted = @{ cycle = $sum.cycleStart; levels = @() } }
        foreach ($lvl in @(Get-FupAlertLevels $sum.pct $house.alerted.levels)) {
            $house.alerted.levels = @($house.alerted.levels) + $lvl
            $resets = (ConvertTo-LocalTime $sum.resetAt).ToString('d MMM')
            $msg = if ($lvl -ge 100) { "The house has used its whole $(Format-GB $sum.limit) FUP. Expect slower internet until it resets on $resets." }
                   else { "The house has used $(Format-GB $sum.used) of $(Format-GB $sum.limit). About $(Format-GB $sum.safePerDay) a day is safe until it resets on $resets." }
            Add-DashEvent $S 'fup' "FUP $lvl% used" $msg
            $houseRun.dirty = $true; $next.saveHouse = [DateTime]::MinValue
        }
        if ($houseRun.dirty -and (Get-Date) -ge $next.saveHouse) { Save-HouseState $housePath $house; $houseRun.dirty = $false; $next.saveHouse = (Get-Date).AddMinutes(1) }
    }

    while ($true) {
        try {
            $S.routerConfigured = Test-RouterConfigured
            $c = $null
            while ($S.queue.TryDequeue([ref]$c)) {
                try {
                    $msg = & $runCommand $c
                    try { & $refreshDevices } catch {}
                    $S.results[$c._rid] = @{ ok = $true; message = "$msg" }
                } catch {
                    $S.results[$c._rid] = @{ ok = $false; error = "$($_.Exception.Message)" }
                }
            }
            if ($S.routerConfigured) {
                $now = Get-Date
                if ($now -ge $next.devices) { $next.devices = $now.AddSeconds(15); & $refreshDevices; $S.routerError = $null }
                if ($now -ge $next.sched) { $next.sched = $now.AddSeconds(30); & $runSchedules }
                if ($now -ge $next.health) { $next.health = $now.AddSeconds(60); $h = Get-RouterHealth; $h.time = Get-NowMs; $S.health = $h }
                $fast = $S.houseViewedAt -and ((Get-NowMs) - [double]$S.houseViewedAt) -lt 15000
                if ($now -ge $next.house -or ($fast -and $houseRun.slow)) {
                    $houseRun.slow = -not $fast
                    $next.house = $now.AddSeconds($(if ($fast) { 2 } else { 60 }))
                    try { & $houseTick }
                    catch {
                        $houseRun.lastTry = [double](Get-NowMs); $houseRun.lastFail = $houseRun.lastTry
                        $S.houseState = [ordered]@{ since = $house.since; last = $(if ($house.last) { $house.last.time }); error = "$($_.Exception.Message)"; lost = @($house.lost) }
                        $next.house = (Get-Date).AddSeconds($(if ($fast) { 10 } else { 60 }))
                    }
                }
                if ($now -ge $next.wifi) {
                    $next.wifi = $now.AddMinutes(10)
                    $S.wifi = @(foreach ($n in (Get-WifiConfig)) { [ordered]@{ domain = $n.domain; ssid = $n.ssid; band = $n.band; enabled = $n.enabled } })
                }
                if ($W.knownDirty -and $now -ge $next.saveKnown) { Write-JsonFile $knownPath $known; $W.knownDirty = $false; $next.saveKnown = $now.AddMinutes(5) }
            }
        } catch {
            $S.routerError = "$($_.Exception.Message)"
            $next.devices = (Get-Date).AddSeconds(30)
        }
        Start-Sleep -Milliseconds 300
    }
}
