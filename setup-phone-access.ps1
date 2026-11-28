# One-time setup (needs administrator - Windows asks once) so phones on the home Wi-Fi can open
# the dashboard. Only paired phones get in (see phone.ps1); this just opens the door:
#   - lets the dashboard listen on the network (an HTTP URL reservation for this Windows user)
#   - opens its port in Windows Firewall, for Private (home) networks and devices on the same network only
#   - marks the home Wi-Fi networks as Private, which is what Windows expects for a home network
#   Set up:  powershell -ExecutionPolicy Bypass -File setup-phone-access.ps1 -Networks "10ms,50ms"
#   Remove:  powershell -ExecutionPolicy Bypass -File setup-phone-access.ps1 -Remove
param([switch]$Remove, [int]$Port = 8765, [string]$User, [string]$Networks = '')

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $User) { $User = "$env:USERDOMAIN\$env:USERNAME" }
if (-not $isAdmin) {
    # ask Windows for admin rights, passing along who the dashboard runs as
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($MyInvocation.MyCommand.Path)`"", '-User', "`"$User`"", '-Port', $Port, '-Networks', "`"$Networks`"")
    if ($Remove) { $argList += '-Remove' }
    $p = Start-Process powershell.exe -Verb RunAs -ArgumentList $argList -Wait -PassThru -WindowStyle Hidden
    exit $p.ExitCode
}

$rule = 'Wi-Fi Dashboard (phone access)'
$log = Join-Path (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'data') 'phone-access-setup.log'
try {
    $null = netsh http delete urlacl url=http://+:$Port/ 2>&1
    Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    if ($Remove) { "$(Get-Date) phone access removed" | Out-File $log -Encoding utf8; exit 0 }

    $out = netsh http add urlacl url=http://+:$Port/ user="$User"
    if ($LASTEXITCODE -ne 0) { throw "Windows refused the URL reservation: $out" }
    $null = New-NetFirewallRule -DisplayName $rule -Description 'Lets paired phones on the home Wi-Fi open the Wi-Fi Dashboard.' `
        -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Private -RemoteAddress LocalSubnet

    # Home networks -> Private. The one this laptop is on now directly; others it remembers via
    # their saved network profile (Category 1 = Private).
    $names = @($Networks -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($n in $names) {
        Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $n } | Set-NetConnectionProfile -NetworkCategory Private
        Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\NetworkList\Profiles' -ErrorAction SilentlyContinue |
            Where-Object { (Get-ItemProperty $_.PSPath).ProfileName -eq $n } | ForEach-Object { Set-ItemProperty $_.PSPath -Name Category -Value 1 }
    }
    "$(Get-Date) phone access set up for $User on port $Port; Private networks: $($names -join ', ')" | Out-File $log -Encoding utf8
    exit 0
} catch {
    "$(Get-Date) FAILED: $($_.Exception.Message)" | Out-File $log -Encoding utf8
    exit 1
}
