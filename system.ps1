# Background worker: this laptop's health every 2 seconds - CPU, memory, disk, GPU,
# temperature, battery, and which programs use the most of them. No admin rights needed.

function New-Counter([string]$Cat, [string]$Name, [string]$Inst) {
    try { $c = New-Object Diagnostics.PerformanceCounter($Cat, $Name, $Inst, $true); [void]$c.NextValue(); $c } catch { $null }
}
function Read-Counter($c) { if ($c) { try { return [double]$c.NextValue() } catch {} }; $null }

function Start-SystemMonitor($S, [string]$Root) {
    Add-Type -AssemblyName System.Windows.Forms
    $os = Get-CimInstance Win32_OperatingSystem
    $cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
    $gpuName = (Get-CimInstance Win32_VideoController | Select-Object -First 1).Name
    $cores = [Environment]::ProcessorCount
    $totalMem = [double]$os.TotalVisibleMemorySize * 1KB
    $bootTime = $os.LastBootUpTime
    $baseMhz = [double]$cpuInfo.MaxClockSpeed

    $cCpu = New-Counter 'Processor Information' '% Processor Utility' '_Total'
    $cPerf = New-Counter 'Processor Information' '% Processor Performance' '_Total'
    $cAvail = New-Counter 'Memory' 'Available Bytes' ''
    $cCommit = New-Counter 'Memory' 'Committed Bytes' ''
    $cCommitLimit = New-Counter 'Memory' 'Commit Limit' ''
    $cDiskBusy = New-Counter 'PhysicalDisk' '% Disk Time' '_Total'
    $cDiskR = New-Counter 'PhysicalDisk' 'Disk Read Bytes/sec' '_Total'
    $cDiskW = New-Counter 'PhysicalDisk' 'Disk Write Bytes/sec' '_Total'
    $temps = @()
    try {
        foreach ($i in (New-Object Diagnostics.PerformanceCounterCategory('Thermal Zone Information')).GetInstanceNames()) {
            $hp = New-Counter 'Thermal Zone Information' 'High Precision Temperature' $i
            $temps += @{ name = $i; hp = $hp; lo = $(if (-not $hp) { New-Counter 'Thermal Zone Information' 'Temperature' $i }) }
        }
    } catch {}
    $gpuCat = $null; try { $gpuCat = New-Object Diagnostics.PerformanceCounterCategory('GPU Engine') } catch {}
    $gpuPrev = @{}

    $prevCpu = @{}      # pid -> total processor time (ticks)
    $pathCache = @{}    # "pid:name" -> exe path
    $descCache = @{}    # exe path -> description
    $hist = New-Object System.Collections.Generic.List[object]
    $last = Get-Date

    while ($true) {
        $t0 = Get-Date
        try {
            $dt = [math]::Max(0.5, ($t0 - $last).TotalSeconds); $last = $t0

            # ---------- GPU: utilisation per engine instance ("pid_123_..._engtype_3D") ----------
            $gpuByPid = @{}; $gpuTotal = $null
            if ($gpuCat) {
                try {
                    $data = $gpuCat.ReadCategory()['utilization percentage']
                    $byType = @{}; $cur = @{}
                    foreach ($inst in $data.Values) {
                        $n = $inst.InstanceName; $cur[$n] = $inst.Sample
                        $p = $gpuPrev[$n]; if (-not $p) { continue }
                        $v = [Diagnostics.CounterSample]::Calculate($p, $inst.Sample)
                        if ($v -le 0) { continue }
                        if ($n -match '^pid_(\d+)_.*engtype_(.+)$') {
                            $procId = [int]$matches[1]; $type = $matches[2]
                            $byType[$type] = [double]$byType[$type] + $v
                            $k = "$procId|$type"; $gpuByPid[$k] = [double]$gpuByPid[$k] + $v
                        }
                    }
                    $gpuPrev = $cur
                    $gpuTotal = if ($byType.Count) { [math]::Min(100, ($byType.Values | Measure-Object -Maximum).Maximum) } else { 0 }
                } catch { $gpuTotal = $null }
            }
            $gpuPid = @{}
            foreach ($k in $gpuByPid.Keys) { $procId = [int]($k -split '\|')[0]; if ($gpuByPid[$k] -gt [double]$gpuPid[$procId]) { $gpuPid[$procId] = [math]::Min(100, $gpuByPid[$k]) } }

            # ---------- programs: CPU, memory, GPU, grouped by program like Task Manager ----------
            $groups = @{}; $seen = @{}
            foreach ($p in (Get-Process)) {
                $procId = $p.Id; if ($procId -eq 0) { continue }
                $seen[$procId] = $true
                $cpuPct = 0.0
                try {
                    $ticks = $p.TotalProcessorTime.Ticks
                    if ($prevCpu.ContainsKey($procId)) { $cpuPct = [math]::Max(0, ($ticks - $prevCpu[$procId]) / 1e7 / $dt / $cores * 100) }
                    $prevCpu[$procId] = $ticks
                } catch {}
                $ck = "${procId}:$($p.ProcessName)"
                if (-not $pathCache.ContainsKey($ck)) { $path = $null; try { $path = $p.Path } catch {}; $pathCache[$ck] = $path }
                $path = $pathCache[$ck]
                $g = $groups[$p.ProcessName]
                if (-not $g) { $g = @{ exe = $p.ProcessName; path = $path; cpu = 0.0; mem = 0.0; gpu = 0.0; count = 0; pids = New-Object System.Collections.ArrayList }; $groups[$p.ProcessName] = $g }
                if (-not $g.path -and $path) { $g.path = $path }
                $g.cpu += $cpuPct; $g.mem += [double]$p.WorkingSet64; $g.count++; [void]$g.pids.Add($procId)
                if ($gpuPid[$procId]) { $g.gpu = [math]::Max($g.gpu, $gpuPid[$procId]) }
            }
            foreach ($k in @($prevCpu.Keys)) { if (-not $seen[$k]) { $prevCpu.Remove($k) } }
            if ($pathCache.Count -gt 3000) { $pathCache.Clear() }

            $procs = foreach ($g in $groups.Values) {
                $name = $g.exe
                if ($g.path) {
                    if (-not $descCache.ContainsKey($g.path)) {
                        $d = ''; try { $d = [Diagnostics.FileVersionInfo]::GetVersionInfo($g.path).FileDescription } catch {}
                        $descCache[$g.path] = "$d".Trim()
                    }
                    if ($descCache[$g.path]) { $name = $descCache[$g.path] }
                }
                [ordered]@{ name = $name; exe = $g.exe; cpu = [math]::Round([math]::Min(100, $g.cpu), 1); mem = $g.mem; gpu = [math]::Round($g.gpu, 1)
                            count = $g.count; mine = [bool]$g.path }
            }
            # keep what's worth showing: busiest by CPU, memory and GPU
            $procs = @($procs)
            $keep = @{}
            foreach ($x in @($procs | Sort-Object { $_.cpu } -Descending | Select-Object -First 25) + @($procs | Sort-Object { $_.mem } -Descending | Select-Object -First 25) + @($procs | Where-Object { $_.gpu -gt 0 })) { $keep[$x.exe] = $x }
            $procList = @($keep.Values | Sort-Object { $_.cpu }, { $_.mem } -Descending)

            # ---------- whole laptop ----------
            $cpu = Read-Counter $cCpu; if ($null -ne $cpu) { $cpu = [math]::Min(100, $cpu) }
            $perf = Read-Counter $cPerf
            $avail = Read-Counter $cAvail
            $memUsed = if ($null -ne $avail) { $totalMem - $avail } else { $null }
            $tempC = $null; $tempList = @()
            foreach ($t in $temps) {
                $v = if ($t.hp) { $x = Read-Counter $t.hp; if ($x) { $x / 10 - 273.15 } } else { $x = Read-Counter $t.lo; if ($x) { $x - 273.15 } }
                if ($v -and $v -gt 0 -and $v -lt 130) { $tempList += [ordered]@{ zone = $t.name; c = [math]::Round($v, 1) }; if ($null -eq $tempC -or $v -gt $tempC) { $tempC = [math]::Round($v, 1) } }
            }
            $ps = [Windows.Forms.SystemInformation]::PowerStatus
            $batt = $null
            if ($ps.BatteryChargeStatus -ne 'NoSystemBattery') {
                $batt = [ordered]@{
                    percent = [math]::Round($ps.BatteryLifePercent * 100); plugged = ($ps.PowerLineStatus -eq 'Online')
                    charging = [bool]($ps.BatteryChargeStatus -band [Windows.Forms.BatteryChargeStatus]::Charging)
                    remainingSec = if ($ps.BatteryLifeRemaining -gt 0) { $ps.BatteryLifeRemaining } else { $null }
                }
            }
            $drives = @(foreach ($d in [IO.DriveInfo]::GetDrives()) {
                if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady) { continue }
                [ordered]@{ name = $d.Name.TrimEnd('\'); label = $d.VolumeLabel; total = [double]$d.TotalSize; free = [double]$d.AvailableFreeSpace }
            })

            $sys = [ordered]@{
                time = (Get-NowMs)
                cpu = $cpu; cpuGhz = if ($perf -and $baseMhz) { [math]::Round($perf / 100 * $baseMhz / 1000, 2) } else { $null }
                cpuName = "$($cpuInfo.Name)".Trim(); cores = $cpuInfo.NumberOfCores; threads = $cores
                memUsed = $memUsed; memTotal = $totalMem
                commit = (Read-Counter $cCommit); commitLimit = (Read-Counter $cCommitLimit)
                diskBusy = $(if ($null -ne ($v = Read-Counter $cDiskBusy)) { [math]::Min(100, $v) }); diskRead = (Read-Counter $cDiskR); diskWrite = (Read-Counter $cDiskW)
                drives = $drives
                gpu = $gpuTotal; gpuName = $gpuName
                tempC = $tempC; temps = $tempList
                battery = $batt
                uptimeSec = [math]::Round(((Get-Date) - $bootTime).TotalSeconds)
                processCount = $seen.Count
                processes = $procList
            }
            $hist.Add([ordered]@{ t = $sys.time; cpu = $cpu; mem = if ($memUsed) { $memUsed / $totalMem * 100 } else { $null }; gpu = $gpuTotal; temp = $tempC; disk = $sys.diskBusy })
            while ($hist.Count -gt 150) { $hist.RemoveAt(0) }
            $sys.history = $hist.ToArray()
            $S.system = $sys
            $S.systemError = $null
        } catch {
            $S.systemError = "$($_.Exception.Message)"
        }
        $wait = 2000 - ((Get-Date) - $t0).TotalMilliseconds
        if ($wait -gt 50) { Start-Sleep -Milliseconds $wait }
    }
}
