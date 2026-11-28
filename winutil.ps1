# Finding, focusing and pinning the dashboard window. Used by launch.ps1 and tray.ps1.
Add-Type -Namespace WifiDash -Name Win -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
'@ -ErrorAction SilentlyContinue

$script:DashTitle = 'Wi-Fi Dashboard'

# [NullString] - PowerShell would otherwise pass "" as the window class, which never matches
function Get-DashWindow { [WifiDash.Win]::FindWindow([NullString]::Value, $script:DashTitle) }

function Open-DashWindow([int]$Port = 8765, [string]$Hash = '') {
    $h = Get-DashWindow
    if ($h -ne [IntPtr]::Zero) {
        if ([WifiDash.Win]::IsIconic($h)) { [void][WifiDash.Win]::ShowWindow($h, 9) }   # SW_RESTORE
        [void][WifiDash.Win]::SetForegroundWindow($h)
        if (-not $Hash) { return }
    }
    $url = "http://localhost:$Port/$Hash"
    # Open as a standalone app window: Brave first, Edge if Brave isn't installed, else the default browser.
    $browser = $null
    foreach ($exe in 'brave.exe', 'msedge.exe') {
        $p = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe" -ErrorAction SilentlyContinue).'(default)'
        if (-not $p) { $p = (Get-ItemProperty "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe" -ErrorAction SilentlyContinue).'(default)' }
        if ($p -and (Test-Path $p)) { $browser = $p; break }
    }
    if ($browser) { Start-Process $browser -ArgumentList "--app=$url", '--window-size=1280,900' }
    else { Start-Process $url }
}

function Set-DashOnTop([bool]$OnTop) {
    $h = Get-DashWindow
    if ($h -eq [IntPtr]::Zero) { return $false }
    $after = if ($OnTop) { [IntPtr](-1) } else { [IntPtr](-2) }   # HWND_TOPMOST / HWND_NOTOPMOST
    [WifiDash.Win]::SetWindowPos($h, $after, 0, 0, 0, 0, 0x0013)    # NOSIZE | NOMOVE | NOACTIVATE
}
