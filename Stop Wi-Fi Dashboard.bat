@echo off
powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | Where-Object { $_.CommandLine -match 'WifiDashboard.*(server|tray)\.ps1' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }; 'Stopped Wi-Fi Dashboard.'"
