# Tests for the router helpers used by the FUP board (router.ps1). No real router needed.
# Run: Invoke-Pester -Script .\tests\router.Tests.ps1   (Pester 3.4, Windows PowerShell 5.1)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
. (Join-Path $root 'common.ps1')
. (Join-Path $root 'router.ps1')

# The two GEM rows exactly as the HG8145V6's ethinfo.asp listed them on 28 Nov 2026.
$realRows = 'var GemStatsList = new Array(new GEMStats("InternetGatewayDevice.X_HW_DEBUG.WAP_AMP.Gemport.GemInfo.1.Stats","4095","0","0","0","0","0","0","0","0","0","0","Downstream","IPTV"),' +
    'new GEMStats("InternetGatewayDevice.X_HW_DEBUG.WAP_AMP.Gemport.GemInfo.2.Stats","262","1","1604543","0","166338638","0","940561","0","1161612021","0","0","Bidirection","Ethernet"),null);'

Describe 'Get-HouseCountersFromText' {
    It 'reads the internet line and leaves out the TV line' {
        $c = Get-HouseCountersFromText $realRows
        $c.rx | Should Be 1161612021
        $c.tx | Should Be 166338638
    }
    It 'uses the high half of each 64-bit counter' {
        $t = 'var x = new Array(new GEMStats("d.1","262","1","9","0","7","2","9","0","5","1","0","Bidirection","Ethernet"),null);'
        $c = Get-HouseCountersFromText $t
        $c.rx | Should Be 4294967301      # 1 x 2^32 + 5
        $c.tx | Should Be 8589934599      # 2 x 2^32 + 7
    }
    It 'adds every internet line together' {
        $t = 'var x = new Array(new GEMStats("d.1","1","1","0","0","10","0","0","0","100","0","0","Bidirection","Ethernet"),' +
             'new GEMStats("d.2","2","1","0","0","20","0","0","0","200","0","0","Bidirection","Ethernet"),null);'
        $c = Get-HouseCountersFromText $t
        $c.rx | Should Be 300; $c.tx | Should Be 30
    }
    It 'says so when the page has no fibre counters' {
        { Get-HouseCountersFromText '<html>login</html>' } | Should Throw 'fibre counters'
    }
}

Describe 'Get-RouterUptimeFromText' {
    It 'reads how long the router has been on' {
        Get-RouterUptimeFromText "var cpuUsed = '3%';`nvar dev_uptime = '773';`n" | Should Be 773
    }
    It 'gives nothing when the page has no uptime' {
        Get-RouterUptimeFromText '<html>login</html>' | Should BeNullOrEmpty
    }
}

Describe 'Invoke-RouterRaw' {
    It 'keeps count of what the dashboard fetched from the router' {
        $port = Get-Random -Minimum 20000 -Maximum 40000
        $l = New-Object Net.HttpListener; $l.Prefixes.Add("http://localhost:$port/"); $l.Start()
        $ps = [powershell]::Create().AddScript({
            param($l)
            $c = $l.GetContext(); $b = [Text.Encoding]::UTF8.GetBytes('x' * 1000)
            $c.Response.ContentLength64 = $b.Length; $c.Response.OutputStream.Write($b, 0, $b.Length); $c.Response.Close()
        }).AddArgument($l)
        $null = $ps.BeginInvoke()
        $oldBase = $script:RouterBase
        try {
            $script:RouterBase = "http://localhost:$port"
            $n0 = $script:RouterIo.n; $resp0 = $script:RouterIo.resp
            $r = Invoke-RouterRaw '/page.asp' $null 'Cookie=x'
            $r.Text.Length | Should Be 1000
            $script:RouterIo.n | Should Be ($n0 + 1)
            $script:RouterIo.resp | Should Be ($resp0 + 1000)
        } finally { $script:RouterBase = $oldBase; $l.Stop(); $ps.Dispose() }
    }
}
