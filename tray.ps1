# System-tray icon: live signal bars, quick status tooltip, pop-up alerts
# (new devices, internet back, schedules) and an "always on top" switch.
param([int]$Port = 8765)
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\WifiDashboardTray', [ref]$created)
if (-not $created) { return }   # already running

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
. (Join-Path $root 'winutil.ps1')
. (Join-Path $root 'common.ps1')
$settingsPath = Join-Path $root 'data\settings.json'
$settings = ConvertTo-Hashtable (Read-JsonFile $settingsPath)
$base = "http://localhost:$Port"

function New-SignalIcon([int]$Level, [string]$Color) {
    $bmp = New-Object Drawing.Bitmap 32, 32
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $on = New-Object Drawing.SolidBrush ([Drawing.ColorTranslator]::FromHtml($Color))
    $off = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(110, 128, 128, 128))
    for ($i = 0; $i -lt 4; $i++) {
        $h = 8 + $i * 7
        $g.FillRectangle($(if ($i -lt $Level) { $on } else { $off }), 2 + $i * 8, 31 - $h, 6, $h)
    }
    $g.Dispose()
    [Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$ni = New-Object Windows.Forms.NotifyIcon
$ni.Icon = New-SignalIcon 0 '#888888'
$ni.Text = 'Wi-Fi Dashboard - starting'
$ni.Visible = $true

$menu = New-Object Windows.Forms.ContextMenuStrip
$mOpen = $menu.Items.Add('Open dashboard')
$mDevices = $menu.Items.Add('Devices on my Wi-Fi')
$mSpeed = $menu.Items.Add('Internet && speed test')
$null = $menu.Items.Add('-')
$mTop = New-Object Windows.Forms.ToolStripMenuItem 'Keep window on top'
$mTop.CheckOnClick = $true
$mTop.Checked = [bool]$settings.onTop
$null = $menu.Items.Add($mTop)
$mAlerts = New-Object Windows.Forms.ToolStripMenuItem 'Show alerts'
$mAlerts.CheckOnClick = $true
$mAlerts.Checked = $settings.alerts -ne $false
$null = $menu.Items.Add($mAlerts)
$null = $menu.Items.Add('-')
$mStop = $menu.Items.Add('Stop Wi-Fi Dashboard')
$ni.ContextMenuStrip = $menu
$mOpen.Font = New-Object Drawing.Font($mOpen.Font, [Drawing.FontStyle]::Bold)

$script:clickHash = ''
$saveSettings = { Write-JsonFile $settingsPath @{ onTop = $mTop.Checked; alerts = $mAlerts.Checked } }
$mOpen.add_Click({ Open-DashWindow $Port })
$ni.add_DoubleClick({ Open-DashWindow $Port })
$mDevices.add_Click({ Open-DashWindow $Port '#devices' })
$mSpeed.add_Click({ Open-DashWindow $Port '#internet' })
$mTop.add_Click({ & $saveSettings; [void](Set-DashOnTop $mTop.Checked) })
$mAlerts.add_Click({ & $saveSettings })
$ni.add_BalloonTipClicked({ Open-DashWindow $Port $script:clickHash })
$mStop.add_Click({
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -like '*WifiDashboard*server.ps1*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    $ni.Visible = $false
    [Windows.Forms.Application]::Exit()
})

$script:lastEvent = -1
$script:lastLevel = -1
$script:failCount = 0
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 4000
$timer.add_Tick({
    try {
        $st = (Invoke-RestMethod "$base/api/status" -TimeoutSec 3).status
        $dv = Invoke-RestMethod "$base/api/devices" -TimeoutSec 3
        $script:failCount = 0
        $online = @($dv.data.devices | Where-Object { $_.status -eq 'Online' -and -not $_.blocked }).Count
        if ($st -and $st.state -eq 'connected') {
            $sig = [int]$st.signal
            $level = if ($sig -ge 80) { 4 } elseif ($sig -ge 60) { 3 } elseif ($sig -ge 35) { 2 } else { 1 }
            $color = if ($null -eq $st.pingNet) { '#dc2626' } elseif ($level -ge 3) { '#16a34a' } elseif ($level -eq 2) { '#ca8a04' } else { '#dc2626' }
            $ping = if ($null -ne $st.pingNet) { "$($st.pingNet) ms" } else { 'no internet' }
            $text = "$($st.ssid) - $sig% - $ping - $online devices"
        } else {
            $level = 0; $color = '#888888'; $text = 'Wi-Fi not connected'
        }
        if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
        $ni.Text = $text
        $key = $level * 10 + $color.GetHashCode() % 7
        if ($key -ne $script:lastLevel) { $old = $ni.Icon; $ni.Icon = New-SignalIcon $level $color; $script:lastLevel = $key; if ($old) { $old.Dispose() } }

        $ev = Invoke-RestMethod "$base/api/events?since=$([math]::Max(0, $script:lastEvent))" -TimeoutSec 3
        if ($script:lastEvent -lt 0) { $script:lastEvent = [int]$ev.latest }   # don't replay old alerts on start
        else {
            foreach ($e in @($ev.events)) {
                if ($mAlerts.Checked) {
                    $script:clickHash = switch ($e.type) { 'outage' { '#internet' } 'fup' { '#fup' } default { '#devices' } }
                    $icon = if ($e.type -eq 'newdevice' -or $e.type -eq 'fup') { 'Warning' } else { 'Info' }
                    $ni.ShowBalloonTip(8000, $e.title, $e.text, $icon)
                }
            }
            $script:lastEvent = [int]$ev.latest
        }
        if ($mTop.Checked) { [void](Set-DashOnTop $true) }
    } catch {
        $script:failCount++
        if ($script:failCount -ge 4) {
            $ni.Text = 'Wi-Fi Dashboard - server not running'
            if ($script:lastLevel -ne -2) { $ni.Icon = New-SignalIcon 0 '#888888'; $script:lastLevel = -2 }
        }
        if ($script:failCount -ge 45) { $ni.Visible = $false; [Windows.Forms.Application]::Exit() }   # server gone for 3 min
    }
})
$timer.Start()
[Windows.Forms.Application]::Run()
$ni.Dispose()
$mutex.ReleaseMutex()
