# Starts the dashboard server and tray icon in the background (if not already
# running) and opens - or brings to the front - the dashboard window.
param([int]$Port = 8765, [switch]$NoWindow)
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'winutil.ps1')

function Test-ServerUp {
    $c = New-Object Net.Sockets.TcpClient
    try { return $c.ConnectAsync('127.0.0.1', $Port).Wait(500) -and $c.Connected } catch { return $false } finally { $c.Close() }
}
function Start-Hidden([string]$File) {
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$root\$File`"", '-Port', $Port)
}

if (-not (Test-ServerUp)) {
    Start-Hidden 'server.ps1'
    for ($i = 0; $i -lt 40 -and -not (Test-ServerUp); $i++) { Start-Sleep -Milliseconds 500 }
}
$m = $null
if (-not [Threading.Mutex]::TryOpenExisting('Local\WifiDashboardTray', [ref]$m)) { Start-Hidden 'tray.ps1' } else { $m.Dispose() }

if (-not $NoWindow) { Open-DashWindow $Port }
