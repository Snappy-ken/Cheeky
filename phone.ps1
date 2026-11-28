# Opening the dashboard from a phone on the home Wi-Fi: who may connect, and pairing phones.
# Dot-sourced by server.ps1. A phone is paired once with a 6-digit code shown on the laptop and
# then carries a long random token (as a cookie); only a hash of each token is kept on disk.

# 'local' = this laptop itself, 'lan' = a device on the home network (or a private link such as
# Tailscale), 'deny' = anything else. A request from the laptop must also name the laptop in its
# Host header, so a web page can't point its own domain at 127.0.0.1 and read the dashboard.
function Get-RequestOrigin([string]$RemoteIp, [string]$HostHeader) {
    $ip = $null
    if (-not [Net.IPAddress]::TryParse($RemoteIp, [ref]$ip)) { return 'deny' }
    if ($ip.IsIPv4MappedToIPv6) { $ip = $ip.MapToIPv4() }
    if ([Net.IPAddress]::IsLoopback($ip)) {
        $name = ($HostHeader -replace ':\d+$', '').Trim('[', ']').ToLower()
        if ($name -in 'localhost', '127.0.0.1', '::1') { return 'local' } else { return 'deny' }
    }
    $b = $ip.GetAddressBytes()
    if ($ip.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) {
        if ($b[0] -eq 10 -or ($b[0] -eq 192 -and $b[1] -eq 168) -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
            ($b[0] -eq 169 -and $b[1] -eq 254) -or ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127)) { return 'lan' }
        return 'deny'
    }
    if ($ip.IsIPv6LinkLocal -or ($b[0] -band 0xFE) -eq 0xFC) { return 'lan' }
    'deny'
}

function Get-RandomBytes([int]$Count) {
    $b = New-Object byte[] $Count
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    , $b
}

# A pairing code lives 5 minutes, works once, and stops working after 5 wrong tries.
function New-PairingSession([double]$NowMs, [int]$TtlSec = 300) {
    $code = '{0:D6}' -f ([BitConverter]::ToUInt32((Get-RandomBytes 4), 0) % 1000000)
    @{ code = $code; expires = $NowMs + $TtlSec * 1000; attempts = 0; used = $false }
}

# 'ok' | 'wrong' | 'locked' | 'expired' | 'none'
function Test-PairingCode($Session, [string]$Code, [double]$NowMs) {
    if (-not $Session -or $Session.used) { return 'none' }
    if ($NowMs -gt [double]$Session.expires) { return 'expired' }
    if ([int]$Session.attempts -ge 5) { return 'locked' }
    if (($Code -replace '\s', '') -ceq $Session.code) { $Session.used = $true; return 'ok' }
    $Session.attempts = [int]$Session.attempts + 1
    if ($Session.attempts -ge 5) { return 'locked' }
    'wrong'
}

function New-DeviceToken { [Convert]::ToBase64String((Get-RandomBytes 32)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }

function Get-TokenHash([string]$Token) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Token)) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
}

function Add-Phone($Phones, [string]$Name, [string]$Token, [double]$NowMs) {
    $clean = (($Name -replace "[^\w .\-']", '') -replace '\s+', ' ').Trim()
    if ($clean.Length -gt 40) { $clean = $clean.Substring(0, 40) }
    if (-not $clean) { $clean = 'Phone' }
    $id = -join ((Get-RandomBytes 4) | ForEach-Object { $_.ToString('x2') })
    @($Phones) + @(@{ id = $id; name = $clean; hash = (Get-TokenHash $Token); created = $NowMs })
}

function Remove-Phone($Phones, [string]$Id) { @($Phones | Where-Object { $_ -and $_.id -ne $Id }) }

function Find-Phone($Phones, [string]$Token) {
    if (-not $Token) { return $null }
    $h = Get-TokenHash $Token
    @($Phones | Where-Object { $_ -and $_.hash -eq $h }) | Select-Object -First 1
}

function Read-Phones([string]$Path) {
    @(Read-JsonFile $Path @() | Where-Object { $_ -and $_.hash } | ForEach-Object { @{ id = [string]$_.id; name = [string]$_.name; hash = [string]$_.hash; created = [double]$_.created } })
}

function Save-Phones([string]$Path, $Phones) { Write-JsonFile $Path @($Phones | Where-Object { $_ }) }
