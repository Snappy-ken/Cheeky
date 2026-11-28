# Helpers shared by the server and its background workers.

function Read-JsonFile([string]$Path, $Default = $null) {
    if (Test-Path $Path) {
        try { return (Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {}
    }
    $Default
}

function Write-JsonFile([string]$Path, $Obj) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { $null = New-Item -ItemType Directory -Force $dir }
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Obj -Depth 8), (New-Object Text.UTF8Encoding($false)))
    Move-Item -Force $tmp $Path
}

function ConvertTo-Hashtable($Obj) {
    $h = @{}
    if ($Obj) { foreach ($p in $Obj.PSObject.Properties) { $h[$p.Name] = $p.Value } }
    $h
}

function Get-NowMs { [DateTimeOffset]::Now.ToUnixTimeMilliseconds() }

# The day the dashboard's history starts from (data/reset.json, written when the data was reset),
# or the earliest possible date if it was never reset.
function Get-DataSince([string]$DataDir) {
    $f = Read-JsonFile (Join-Path $DataDir 'reset.json')
    $d = [DateTime]::MinValue
    if ($f -and [DateTime]::TryParseExact([string]$f.since, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { return $d.Date }
    [DateTime]::MinValue
}

function Format-Duration([double]$Sec) {
    $Sec = [math]::Round($Sec)
    if ($Sec -lt 60) { return "${Sec}s" }
    if ($Sec -lt 3600) { return "$([math]::Floor($Sec / 60))m $($Sec % 60)s" }
    "$([math]::Floor($Sec / 3600))h $([math]::Floor(($Sec % 3600) / 60))m"
}

# Events feed the tray notifications and the activity list on the page.
function Add-DashEvent($S, [string]$Type, [string]$Title, [string]$Text, [string]$Mac = '') {
    [Threading.Monitor]::Enter($S.SyncRoot)
    try {
        $S.eventSeq = [int]$S.eventSeq + 1
        $e = [ordered]@{ id = $S.eventSeq; time = (Get-NowMs); type = $Type; title = $Title; text = $Text; mac = $Mac }
        $list = @($S.events) + @($e)
        if ($list.Count -gt 100) { $list = $list[($list.Count - 100)..($list.Count - 1)] }
        $S.events = $list
    } finally { [Threading.Monitor]::Exit($S.SyncRoot) }
}

function Get-OwnWifiMac {
    foreach ($line in (netsh wlan show interfaces)) { if ($line -match 'Physical address\s*:\s*(\S+)') { return $matches[1].ToUpper() } }
}
