<#
.SYNOPSIS
    Stops the SiteGuard server listening on port 8000.
#>
$conns = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue
if (-not $conns) {
    Write-Host "SiteGuard server is not running." -ForegroundColor Yellow
    exit 0
}
$conns | Select-Object -ExpandProperty OwningProcess -Unique | ForEach-Object {
    Stop-Process -Id $_ -Force -Confirm:$false
}
Write-Host "SiteGuard server stopped." -ForegroundColor Green
