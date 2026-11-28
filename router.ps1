# Router access for Huawei HG8145V6 (Safaricom). Dot-sourced by server.ps1.
# Credentials live in router.json next to this file and are only ever sent to the router.

Add-Type @"
using System.Net; using System.Security.Cryptography.X509Certificates;
public class WifiDashTrustAll : ICertificatePolicy { public bool CheckValidationResult(ServicePoint a, X509Certificate b, WebRequest c, int d) { return true; } }
"@ -ErrorAction SilentlyContinue
[Net.ServicePointManager]::CertificatePolicy = New-Object WifiDashTrustAll   # router uses a self-signed certificate
[Net.ServicePointManager]::SecurityProtocol = 'Tls12, Tls11, Tls'
[Net.ServicePointManager]::Expect100Continue = $false   # the router's web server mishandles Expect: 100-continue

$script:RouterBase = 'https://192.168.100.1'
$script:RouterSid = $null
$script:RouterLoginBlockedUntil = [DateTime]::MinValue
$script:RouterCfgPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'router.json'
$script:MacFilterPage = '/html/bbsp/wlanmacfilter/wlanmacfilter.asp'
# Everything the dashboard has fetched from the router. That Wi-Fi traffic never reaches the
# internet, so the FUP board leaves it out of this laptop's share.
$script:RouterIo = @{ resp = 0.0; req = 0.0; n = 0 }

function Invoke-RouterRaw([string]$Path, [string]$Body = $null, [string]$Cookie) {
    $req = [Net.HttpWebRequest]::Create("$script:RouterBase$Path")
    $req.Timeout = 8000
    $req.AllowAutoRedirect = $false
    $req.Headers.Add('Cookie', $Cookie)
    if ($Body -ne $null -and $Body -ne '') {
        $req.Method = 'POST'
        $req.ContentType = 'application/x-www-form-urlencoded'
        $b = [Text.Encoding]::UTF8.GetBytes($Body)
        $req.ContentLength = $b.Length
        $s = $req.GetRequestStream(); $s.Write($b, 0, $b.Length); $s.Close()
    } elseif ($Body -eq '') {
        $req.Method = 'POST'; $req.ContentLength = 0
    }
    try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response; if (-not $resp) { throw } }
    $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
    $text = $sr.ReadToEnd(); $sr.Close()
    $script:RouterIo.resp += $text.Length; $script:RouterIo.req += 400 + $Path.Length + ([string]$Body).Length; $script:RouterIo.n++
    $result = @{ Status = [int]$resp.StatusCode; Text = $text; SetCookie = $resp.Headers['Set-Cookie'] }
    $resp.Close()
    $result
}

function Get-FormBody([Collections.IDictionary]$Params) {
    ($Params.GetEnumerator() | ForEach-Object { [Uri]::EscapeDataString($_.Key) + '=' + [Uri]::EscapeDataString([string]$_.Value) }) -join '&'
}

function Test-RouterConfigured {
    if (-not (Test-Path $script:RouterCfgPath)) { return $false }
    $c = Get-Content $script:RouterCfgPath -Raw | ConvertFrom-Json
    return [bool]($c.username -and $c.password)
}

function Connect-Router {
    if ((Get-Date) -lt $script:RouterLoginBlockedUntil) {
        throw "Router login paused after a failed attempt (avoids locking the account). Retrying at $($script:RouterLoginBlockedUntil.ToString('HH:mm:ss'))."
    }
    $cfg = Get-Content $script:RouterCfgPath -Raw | ConvertFrom-Json
    $pre = 'Cookie=body:Language:english:id=-1'
    $tok = ((Invoke-RouterRaw '/asp/GetRandCount.asp' '' $pre).Text) -replace '[^A-Za-z0-9]', ''
    $body = Get-FormBody ([ordered]@{
        UserName = $cfg.username
        PassWord = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($cfg.password))
        Language = 'english'
        Devicesn = $cfg.serial
        'x.X_HW_Token' = $tok
    })
    $r = Invoke-RouterRaw '/login.cgi?&CheckCodeErrFile=login.asp' $body $pre
    if ($r.SetCookie -match '(Cookie=sid=[^;]+)') {
        $script:RouterSid = $matches[1]
        return
    }
    $script:RouterSid = $null
    $script:RouterLoginBlockedUntil = (Get-Date).AddMinutes(5)
    throw 'Router rejected the login. Check username, password and serial in router.json.'
}

# GET a router page, logging in (or re-logging in) as needed. $Marker proves we got the real page.
function Get-RouterPage([string]$Path, [string]$Marker) {
    for ($i = 0; $i -lt 2; $i++) {
        if (-not $script:RouterSid) { Connect-Router }
        $r = Invoke-RouterRaw $Path $null $script:RouterSid
        if ($r.Status -eq 200 -and $r.Text.Contains($Marker)) { return $r.Text }
        $script:RouterSid = $null   # session expired - log in again once
    }
    throw "Could not read $Path from the router."
}

function Expand-JsString([string]$s) {
    [regex]::Replace($s, '\\x([0-9a-fA-F]{2})|\\(.)', {
        param($m) if ($m.Groups[1].Success) { [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) } else { $m.Groups[2].Value }
    })
}

function Get-JsCallArgs([string]$Text, [string]$Ctor) {
    $out = @()
    foreach ($m in [regex]::Matches($Text, "new $Ctor\((.*?)\)(?=\s*(,\s*new |,\s*null\)|\)|;|\r?\n))")) {
        $out += , @([regex]::Matches($m.Groups[1].Value, '"((?:[^"\\]|\\.)*)"') | ForEach-Object { Expand-JsString $_.Groups[1].Value })
    }
    , $out
}

function Get-MacFilterState {
    $t = Get-RouterPage $script:MacFilterPage 'hwonttoken'
    $state = [ordered]@{
        enabled = ($t -match "var enableFilter = '1'")
        mode    = if ($t -match "var Mode = '(\d)'") { $matches[1] } else { '0' }
        token   = if ($t -match 'id="hwonttoken" value="([^"]+)"') { $matches[1] } else { $null }
        ssids   = @()
        entries = @()
    }
    foreach ($a in (Get-JsCallArgs $t 'stSsidBandInfo')) {
        $state.ssids += [ordered]@{ name = 'SSID-' + ($a[0] -replace '.*\.', ''); band = $a[2] }
    }
    foreach ($a in (Get-JsCallArgs $t 'stMacFilter')) {
        $state.entries += [ordered]@{ domain = $a[0]; ssid = $a[1]; name = $a[2]; mac = $a[3].ToUpper() }
    }
    $state
}

function Get-RouterDevices {
    $t = Get-RouterPage '/html/bbsp/common/GetLanUserDevInfo.asp' 'USERDevice'
    $seen = @{}
    $devices = @()
    foreach ($a in (Get-JsCallArgs $t 'USERDevice')) {
        if ($a.Count -lt 16) { continue }
        $mac = $a[2].ToUpper()
        if ($seen[$mac]) { continue }; $seen[$mac] = $true
        $devices += [ordered]@{
            mac      = $mac
            ip       = $a[1]
            name     = if ($a[13]) { $a[13] } elseif ($a[9]) { $a[9] } else { '' }
            hostname = $a[9]
            status   = $a[6]
            conn     = $a[7]
            port     = $a[3]
            ipType   = $a[4]
            online   = $a[8]
        }
    }
    $filter = Get-MacFilterState
    $blocked = @($filter.entries | ForEach-Object { $_.mac } | Select-Object -Unique)
    foreach ($d in $devices) { $d.blocked = $blocked -contains $d.mac }
    # blocked devices the router no longer lists still need an Unblock button
    foreach ($e in $filter.entries) {
        if (-not $seen[$e.mac]) {
            $seen[$e.mac] = $true
            $devices += [ordered]@{ mac = $e.mac; ip = ''; name = $e.name; hostname = ''; status = 'Blocked'; conn = 'WIFI'; port = ''; ipType = ''; online = ''; blocked = $true }
        }
    }
    [ordered]@{ devices = $devices; filterEnabled = $filter.enabled; filterMode = $filter.mode }
}

function Send-RouterForm([string]$Action, [Collections.IDictionary]$Params, [string]$RequestFile = 'html/bbsp/wlanmacfilter/wlanmacfilter.asp') {
    $Params['x.X_HW_Token'] = (Get-MacFilterState).token   # tokens are single-use: fetch a fresh one each time
    $null = Invoke-RouterRaw "/$Action&RequestFile=$RequestFile" (Get-FormBody $Params) $script:RouterSid
}

# Seconds since the router last started, from its device-info page.
function Get-RouterUptimeFromText([string]$Text) { if ($Text -match "var dev_uptime = '(\d+)'") { [int64]$matches[1] } else { $null } }
function Get-RouterUptime { Get-RouterUptimeFromText (Get-RouterPage '/html/ssmp/deviceinfo/deviceinfo.asp' 'dev_uptime') }

function Get-RouterHealth {
    $h = [ordered]@{}
    $t = Get-RouterPage '/html/ssmp/deviceinfo/deviceinfo.asp' 'dev_uptime'
    $u = Get-RouterUptimeFromText $t; if ($null -ne $u) { $h.uptimeSec = $u }
    if ($t -match "var cpuUsed = '(\d+)%'") { $h.cpu = [int]$matches[1] }
    if ($t -match "var memUsed = '(\d+)%'") { $h.mem = [int]$matches[1] }
    $di = (Get-JsCallArgs $t 'stDeviceInfo') | Select-Object -First 1
    if ($di) { $h.model = $di[4]; $h.firmware = $di[3] }

    $t = Get-RouterPage '/html/amp/opticinfo/opticinfo.asp' 'stOpticInfo'
    $o = (Get-JsCallArgs $t 'stOpticInfo') | Select-Object -First 1
    if ($o) {
        $num = { param($v) $d = 0.0; if ([double]::TryParse(($v -replace '[^\d.\-]', ''), [ref]$d)) { $d } else { $null } }
        $h.fibre = [ordered]@{
            link = $o[1]; txDbm = (& $num $o[2]); rxDbm = (& $num $o[3])
            voltageMv = (& $num $o[4]); tempC = (& $num $o[5]); biasMa = (& $num $o[6])
        }
    }
    if ($t -match "var opticTxRxRef = '([^']*)'") { $h.fibreRef = $matches[1] }

    $t = Get-RouterPage '/html/bbsp/common/wan_list_cache_wan.asp' 'WanList'
    $w = $null
    foreach ($ctor in 'WanPPP', 'WanIP') {
        foreach ($a in (Get-JsCallArgs $t $ctor)) { if (-not $w -and $a.Count -gt 18 -and ($a -join ' ') -match 'INTERNET') { $w = $a } }
    }
    if ($w) {
        $h.wan = [ordered]@{
            status = $w[12]; ip = $w[14]; gateway = $w[15]; dns = $w[18]
            uptimeSec = if ($w.Count -gt 40 -and $w[40] -match '^\d+$') { [int64]$w[40] } else { $null }
            lastError = $w[6]
        }
    }
    $h
}

# The whole house's internet traffic since the router last restarted: the fibre line's GEM-port
# byte counters (rows of type "Ethernet"; the IPTV row is left out). Each counter is 64-bit,
# sent as a low and a high 32-bit half.
# GEMStats(domain, gemId, tcontId, txPackets, txPackets_H, txBytes, txBytes_H, rxPackets, rxPackets_H, rxBytes, rxBytes_H, discard, direction, type)
function Get-HouseCountersFromText([string]$Text) {
    $rows = @((Get-JsCallArgs $Text 'GEMStats') | Where-Object { $_.Count -ge 14 -and $_[13] -eq 'Ethernet' })
    if (-not $rows.Count) { throw "Router didn't report its fibre counters." }
    $rx = 0.0; $tx = 0.0
    foreach ($g in $rows) {
        $rx += [double]$g[10] * 4294967296 + [double]$g[9]
        $tx += [double]$g[6] * 4294967296 + [double]$g[5]
    }
    @{ rx = $rx; tx = $tx }
}

function Get-HouseCounters { Get-HouseCountersFromText (Get-RouterPage '/html/amp/ethinfo/ethinfo.asp' 'GEMStats') }

function Get-WifiConfig {
    $t = Get-RouterPage '/html/amp/wlanbasic/WlanBasic.asp' 'stPreSharedKey'
    $keys = @{}
    foreach ($k in (Get-JsCallArgs $t 'stPreSharedKey')) { $keys[$k[0] -replace '\.PreSharedKey\.1$', ''] = $k[1] }
    $nets = @()
    foreach ($a in (Get-JsCallArgs $t 'stWlan')) {
        if ($a.Count -lt 4) { continue }
        $inst = [int]($a[0] -replace '.*\.', '')
        $nets += [ordered]@{ domain = $a[0]; ssid = $a[3]; enabled = ($a[2] -eq '1'); band = if ($inst -ge 5) { '5 GHz' } else { '2.4 GHz' }; key = $keys[$a[0]] }
    }
    , $nets
}

function Set-WifiPassword([string]$Domain, [string]$NewPassword) {
    if ($NewPassword -notmatch '^[\x20-\x7E]{8,63}$') { throw 'Password must be 8-63 normal keyboard characters.' }
    if ($Domain -notmatch '^InternetGatewayDevice\.LANDevice\.1\.WLANConfiguration\.\d+$') { throw 'Unknown Wi-Fi network.' }
    Send-RouterForm "set.cgi?k=$Domain.PreSharedKey.1" ([ordered]@{ 'k.PreSharedKey' = $NewPassword; 'k.KeyPassphrase' = $NewPassword }) 'html/amp/wlanbasic/WlanBasic.asp'
}

function Set-WifiName([string]$Domain, [string]$NewName) {
    if ($NewName -notmatch '^[\x20-\x7E]{1,32}$' -or $NewName -ne $NewName.Trim()) { throw 'Name must be 1-32 normal keyboard characters, with no space at the start or end.' }
    if ($Domain -notmatch '^InternetGatewayDevice\.LANDevice\.1\.WLANConfiguration\.\d+$') { throw 'Unknown Wi-Fi network.' }
    Send-RouterForm "set.cgi?x=$Domain" ([ordered]@{ 'x.SSID' = $NewName }) 'html/amp/wlanbasic/WlanBasic.asp'
}

function Block-RouterDevice([string]$Mac, [string]$Name, [string]$OwnMac) {
    $Mac = $Mac.ToUpper()
    if ($Mac -notmatch '^([0-9A-F]{2}:){5}[0-9A-F]{2}$') { throw 'Invalid MAC address.' }
    if ($OwnMac -and $Mac -eq $OwnMac.ToUpper()) { throw "That's this laptop - blocking it would cut off the dashboard itself." }
    $state = Get-MacFilterState
    if ($state.mode -ne '0') { throw 'Router MAC filter is in allow-list mode; refusing to change it (that could kick every device off).' }
    $Name = ($Name -replace '[^\w .\-]', '')
    if ($Name.Length -gt 30) { $Name = $Name.Substring(0, 30) }
    foreach ($ssid in $state.ssids) {
        if ($state.entries | Where-Object { $_.mac -eq $Mac -and $_.ssid -eq $ssid.name }) { continue }
        Send-RouterForm 'add.cgi?x=InternetGatewayDevice.X_HW_Security.WLANMacFilter' ([ordered]@{
            'x.SourceMACAddress' = $Mac; 'x.SSIDName' = $ssid.name; 'x.DeviceName' = $Name; 'x.Enable' = '1'
        })
    }
    if (-not $state.enabled) {
        Send-RouterForm 'set.cgi?x=InternetGatewayDevice.X_HW_Security' ([ordered]@{ 'x.WlanMacFilterRight' = '1'; 'x.WlanMacFilterPolicy' = '0' })
    }
    $after = Get-MacFilterState
    if (-not ($after.entries | Where-Object { $_.mac -eq $Mac })) { throw 'Router did not save the block.' }
}

function Unblock-RouterDevice([string]$Mac) {
    $Mac = $Mac.ToUpper()
    $state = Get-MacFilterState
    $mine = @($state.entries | Where-Object { $_.mac -eq $Mac })
    if ($mine.Count) {
        $p = [ordered]@{}; foreach ($e in $mine) { $p[$e.domain] = '' }
        Send-RouterForm 'del.cgi?x=InternetGatewayDevice.X_HW_Security.WLANMacFilter' $p
    }
    $after = Get-MacFilterState
    if ($after.entries | Where-Object { $_.mac -eq $Mac }) { throw 'Router did not remove the block.' }
    # The filter is deliberately left switched on: an empty block list blocks nobody, and
    # switching the filter on/off makes the router restart Wi-Fi, which kicks every device off.
}
