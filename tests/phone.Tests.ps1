# Tests for phone.ps1 - who may open the dashboard over the Wi-Fi, and pairing phones.
# Run: Invoke-Pester -Script .\tests\phone.Tests.ps1   (Pester 3.4, Windows PowerShell 5.1)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
. (Join-Path $root 'common.ps1')
. (Join-Path $root 'phone.ps1')

Describe 'Get-RequestOrigin' {
    It 'treats the laptop itself as local' {
        Get-RequestOrigin '127.0.0.1' 'localhost:8765' | Should Be 'local'
        Get-RequestOrigin '::1' '[::1]:8765' | Should Be 'local'
    }
    It 'refuses a web page that points its own name at this laptop (DNS rebinding)' {
        Get-RequestOrigin '127.0.0.1' 'evil.example:8765' | Should Be 'deny'
    }
    It 'treats a phone on the home Wi-Fi as lan' {
        Get-RequestOrigin '192.168.100.80' '192.168.100.176:8765' | Should Be 'lan'
    }
    It 'treats a private-link (Tailscale) address as lan' {
        Get-RequestOrigin '100.101.2.3' '100.80.1.2:8765' | Should Be 'lan'
    }
    It 'refuses addresses on the public internet' {
        Get-RequestOrigin '41.90.218.49' '192.168.100.176:8765' | Should Be 'deny'
        Get-RequestOrigin '8.8.8.8' 'localhost:8765' | Should Be 'deny'
    }
    It 'refuses something that is not an address' {
        Get-RequestOrigin 'nonsense' 'localhost:8765' | Should Be 'deny'
    }
}

Describe 'pairing codes' {
    $t = 1795864800000
    It 'is six digits' {
        (New-PairingSession $t).code | Should Match '^\d{6}$'
    }
    It 'accepts the right code once, before it expires' {
        $s = New-PairingSession $t
        Test-PairingCode $s $s.code ($t + 1000) | Should Be 'ok'
        Test-PairingCode $s $s.code ($t + 2000) | Should Be 'none'
    }
    It 'ignores spaces typed in the code' {
        $s = New-PairingSession $t
        Test-PairingCode $s ($s.code.Substring(0, 3) + ' ' + $s.code.Substring(3)) ($t + 1000) | Should Be 'ok'
    }
    It 'refuses a wrong code' {
        $s = New-PairingSession $t; $s.code = '123456'
        Test-PairingCode $s '654321' ($t + 1000) | Should Be 'wrong'
    }
    It 'locks after five wrong codes, even if the sixth is right' {
        $s = New-PairingSession $t; $s.code = '123456'
        1..4 | ForEach-Object { $null = Test-PairingCode $s '000000' ($t + 1000) }
        Test-PairingCode $s '000000' ($t + 1000) | Should Be 'locked'
        Test-PairingCode $s '123456' ($t + 1000) | Should Be 'locked'
    }
    It 'expires after five minutes' {
        $s = New-PairingSession $t
        Test-PairingCode $s $s.code ($t + 301000) | Should Be 'expired'
    }
    It 'says there is no code when none was made' {
        Test-PairingCode $null '123456' $t | Should Be 'none'
    }
}

Describe 'phone tokens' {
    It 'makes long random tokens' {
        $a = New-DeviceToken; $b = New-DeviceToken
        $a.Length | Should BeGreaterThan 40
        $a | Should Not Be $b
        $a | Should Match '^[A-Za-z0-9_-]+$'
    }
    It 'finds the paired phone from its token and keeps only a hash of it' {
        $tok = New-DeviceToken
        $phones = @(Add-Phone @() 'Kenneth''s phone' $tok 1795864800000)
        $phones[0].hash | Should Not Be $tok
        (Find-Phone $phones $tok).name | Should Be "Kenneth's phone"
    }
    It 'finds nothing for a wrong or missing token' {
        $phones = @(Add-Phone @() 'Phone' (New-DeviceToken) 1)
        Find-Phone $phones (New-DeviceToken) | Should BeNullOrEmpty
        Find-Phone $phones '' | Should BeNullOrEmpty
    }
    It 'cleans up the phone name' {
        (@(Add-Phone @() '<b>My  phone</b>' (New-DeviceToken) 1))[0].name | Should Be 'bMy phoneb'
        (@(Add-Phone @() '' (New-DeviceToken) 1))[0].name | Should Be 'Phone'
    }
    It 'removes a phone by id' {
        $phones = @(Add-Phone @() 'A' (New-DeviceToken) 1)
        $phones = @(Add-Phone $phones 'B' (New-DeviceToken) 2)
        $left = @(Remove-Phone $phones $phones[0].id)
        $left.Count | Should Be 1; $left[0].name | Should Be 'B'
    }
    It 'saves and reads back paired phones' {
        $p = Join-Path $TestDrive 'phones.json'
        $tok = New-DeviceToken
        Save-Phones $p @(Add-Phone @() 'Mine' $tok 5)
        $back = @(Read-Phones $p)
        $back.Count | Should Be 1
        (Find-Phone $back $tok).name | Should Be 'Mine'
        @(Read-Phones (Join-Path $TestDrive 'none.json')).Count | Should Be 0
    }
}
