<#
.SYNOPSIS
    Starts SiteGuard Safety Monitoring Server
#>
$python     = Join-Path $PSScriptRoot "venv\Scripts\python.exe"
$server     = Join-Path $PSScriptRoot "server.py"
$serverPort = if ($env:SITEGUARD_PORT) { [int]$env:SITEGUARD_PORT } else { 8000 }

$defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Sort-Object RouteMetric, InterfaceMetric |
                Select-Object -First 1
$primaryIp = $null
if ($defaultRoute) {
    $primaryIp = (Get-NetIPAddress -InterfaceIndex $defaultRoute.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                  Where-Object { $_.IPAddress -notmatch '^(127|169)\.' } |
                  Select-Object -First 1).IPAddress
}
$otherIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object { $_.IPAddress -notmatch '^(127|169)\.' -and $_.IPAddress -ne $primaryIp } |
              Select-Object -ExpandProperty IPAddress -Unique)
$pcIps = @()
if ($primaryIp) { $pcIps += $primaryIp }
$pcIps += $otherIps

Write-Host "Starting SiteGuard Safety Server..." -ForegroundColor Cyan
Write-Host "  Localhost : http://localhost:$serverPort" -ForegroundColor Green
foreach ($ip in $pcIps) {
    Write-Host "  Network   : http://${ip}:$serverPort" -ForegroundColor Green
}
& $python $server
