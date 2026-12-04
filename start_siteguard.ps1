<#
.SYNOPSIS
    One-click SiteGuard launcher: detects current Wi-Fi/LAN IP, flashes the
    ESP32-CAM first if connected, starts the backend server, and displays
    both localhost and network access URLs.
.EXAMPLE
    .\start_siteguard.ps1
    .\start_siteguard.ps1 -Port COM7 -NoBrowser
    .\start_siteguard.ps1 -WifiSsid "MyHotspot" -WifiPassword "secret"
#>
param(
    [string]$Port = "",
    [int]$CameraTimeout = 60,
    [string]$WifiSsid = "",
    [string]$WifiPassword = "",
    [switch]$NoBrowser
)

$root        = $PSScriptRoot
$serverDir   = Join-Path $root "construction-safety"
$python      = Join-Path $serverDir "venv\Scripts\python.exe"
$firmware    = Join-Path $root "esp32_firmware\esp32_firmware.ino"
$flashScript = Join-Path $root "esp32_firmware\flash_firmware.ps1"
$watcher     = Join-Path $root "esp32_firmware\reset_and_watch.py"
$serverPort  = if ($env:SITEGUARD_PORT) { [int]$env:SITEGUARD_PORT } else { 8000 }
$localhostUrl = "http://localhost:$serverPort"
$healthUrl   = "http://127.0.0.1:$serverPort/api/system/health"

function Escape-CString([string]$Value) {
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function Escape-RegexReplacement([string]$Value) {
    return $Value.Replace('$', '$$')
}

function Get-SavedWifiPassword([string]$SsidName) {
    $out = netsh wlan show profile name="$SsidName" key=clear 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) {
        return @{ Found = $false; Password = $null }
    }
    $isOpen = $false
    foreach ($line in $out) {
        if ($line -match '^\s*Authentication\s*:\s*Open\s*$') {
            $isOpen = $true
        }
        if ($line -match '^\s*Key Content\s*:\s*(.+)$') {
            return @{ Found = $true; Password = $matches[1].TrimEnd("`r", "`n") }
        }
    }
    if ($isOpen) {
        return @{ Found = $true; Password = "" }
    }
    return @{ Found = $false; Password = $null }
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " SiteGuard Launcher" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

# ---------------------------------------------------------------- [1/4] Network
Write-Host "`n[1/4] Detecting network and Wi-Fi..." -ForegroundColor Yellow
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
if (-not $primaryIp -and $pcIps.Count -gt 0) { $primaryIp = $pcIps[0] }

Write-Host "    This PC        : $(if ($pcIps.Count -gt 0) { $pcIps -join ', ' } else { '(none detected)' })"

$targetSsid     = ""
$targetPassword = ""
$hasWifiCreds   = $false

if ($WifiSsid) {
    $targetSsid = $WifiSsid
    if ($PSBoundParameters.ContainsKey('WifiPassword')) {
        $targetPassword = $WifiPassword
        $hasWifiCreds = $true
    } else {
        $cred = Get-SavedWifiPassword $targetSsid
        if ($cred.Found) {
            $targetPassword = $cred.Password
            $hasWifiCreds = $true
        } else {
            Write-Host "    [!] Saved password for '$targetSsid' not found; keeping firmware Wi-Fi unless -WifiPassword is supplied." -ForegroundColor Yellow
        }
    }
} else {
    $ifaceOut = netsh wlan show interfaces 2>$null
    $curSsid = ""; $band = ""
    foreach ($line in $ifaceOut) {
        if (-not $curSsid -and $line -match '^\s*SSID\s*:\s*(.+)$') { $curSsid = $matches[1].Trim() }
        elseif (-not $band -and $line -match '^\s*Band\s*:\s*(.+)$') { $band = $matches[1].Trim() }
    }

    if ($curSsid) {
        Write-Host "    Active Wi-Fi   : $curSsid $(if ($band) { "($band)" })"
        if ($band -match '5\s*GHz') {
            Write-Host "    [!] PC is on 5 GHz; ESP32-CAM only supports 2.4 GHz." -ForegroundColor Yellow
            $profilesOut = netsh wlan show profiles 2>$null
            $profiles = @()
            foreach ($line in $profilesOut) {
                if ($line -match '^\s*All User Profile\s*:\s*(.+)$') { $profiles += $matches[1].TrimEnd() }
            }
            $stripped = $curSsid -replace '([_\-\s]+)?5G(Hz)?$', ''
            $sibling24 = $profiles | Where-Object { $_ -ieq $stripped -and $_ -ne $curSsid } | Select-Object -First 1
            if ($sibling24) {
                $cred = Get-SavedWifiPassword $sibling24
                if ($cred.Found) {
                    $targetSsid = $sibling24
                    $targetPassword = $cred.Password
                    $hasWifiCreds = $true
                    Write-Host "    [+] Using matching 2.4 GHz profile '$targetSsid' for ESP32." -ForegroundColor Green
                }
            }
            if (-not $hasWifiCreds) {
                Write-Host "        Keeping existing Wi-Fi credentials in esp32_firmware.ino (or pass -WifiSsid/-WifiPassword)." -ForegroundColor Yellow
            }
        } else {
            $cred = Get-SavedWifiPassword $curSsid
            if ($cred.Found) {
                $targetSsid = $curSsid
                $targetPassword = $cred.Password
                $hasWifiCreds = $true
                Write-Host "    [+] Resolved Wi-Fi credentials for '$targetSsid'." -ForegroundColor Green
            } else {
                Write-Host "    [!] Could not read saved key for '$curSsid'; keeping existing firmware Wi-Fi." -ForegroundColor Yellow
            }
        }
    } else {
        Write-Host "    Active Wi-Fi   : (not connected)"
    }
}

# ------------------------------------------------------- [2/4] ESP32 Flash Check
Write-Host "`n[2/4] Checking for ESP32-CAM..." -ForegroundColor Yellow
$espPresent = $false
if ($Port) {
    $availablePorts = [System.IO.Ports.SerialPort]::GetPortNames()
    if ($availablePorts -contains $Port) {
        $espPresent = $true
    } else {
        Write-Host "    [!] Specified port $Port not found. Skipping flash and starting backend only." -ForegroundColor Yellow
    }
} else {
    # FTDI (0403), CH340/CH9102 (1A86), CP210x (10C4), Espressif native USB (303A)
    $dev = Get-CimInstance Win32_PnPEntity |
           Where-Object { $_.Name -match '\(COM\d+\)' -and $_.PNPDeviceID -match 'VID_(0403|1A86|10C4|303A)' } |
           Select-Object -First 1
    if ($dev) {
        $Port = [regex]::Match($dev.Name, 'COM\d+').Value
        $espPresent = $true
    }
}

if ($espPresent) {
    Write-Host "    [+] ESP32-CAM detected on $Port. Updating firmware config & flashing first..." -ForegroundColor Green
    $fwText = [System.IO.File]::ReadAllText($firmware)
    $updatedFw = $fwText

    if ($primaryIp) {
        $updatedFw = [regex]::Replace(
            $updatedFw,
            '// \(Auto-detected IP: [^)]+\)',
            "// (Auto-detected IP: $primaryIp, port: $serverPort)"
        )
        $updatedFw = [regex]::Replace(
            $updatedFw,
            '(const char\*\s+SERVER_FRAME_URL\s*=\s*")http://[^/"]+(/api/camera/frame";)',
            "`${1}http://${primaryIp}:${serverPort}`${2}"
        )
        $updatedFw = [regex]::Replace(
            $updatedFw,
            '(const char\*\s+SERVER_HEARTBEAT_URL\s*=\s*")http://[^/"]+(/api/camera/heartbeat";)',
            "`${1}http://${primaryIp}:${serverPort}`${2}"
        )
    }

    if ($hasWifiCreds) {
        $safeSsid = Escape-RegexReplacement (Escape-CString $targetSsid)
        $safePass = Escape-RegexReplacement (Escape-CString $targetPassword)
        $updatedFw = [regex]::Replace(
            $updatedFw,
            '(const char\*\s+WIFI_SSID\s*=\s*")(?:[^"\\]|\\.)*(";)',
            "`${1}$safeSsid`${2}"
        )
        $updatedFw = [regex]::Replace(
            $updatedFw,
            '(const char\*\s+WIFI_PASSWORD\s*=\s*")(?:[^"\\]|\\.)*(";)',
            "`${1}$safePass`${2}"
        )
    }

    if ($updatedFw -ne $fwText) {
        [System.IO.File]::WriteAllText($firmware, $updatedFw, (New-Object System.Text.UTF8Encoding $false))
        Write-Host "    [+] Updated esp32_firmware.ino (Server: $(if ($primaryIp) { "http://${primaryIp}:$serverPort" } else { 'unchanged' }), Wi-Fi: $(if ($hasWifiCreds) { $targetSsid } else { 'unchanged' }))." -ForegroundColor Green
    }

    & $flashScript -Port $Port
    if ($LASTEXITCODE -ne 0) {
        Write-Host "    [!] Firmware flash failed on $Port (exit code $LASTEXITCODE)." -ForegroundColor Red
        exit $LASTEXITCODE
    }
} else {
    Write-Host "    [*] No ESP32-CAM detected on USB. Skipping firmware flash and starting backend." -ForegroundColor Cyan
}

# ---------------------------------------------------------------- [3/4] Backend
Write-Host "`n[3/4] Starting backend server..." -ForegroundColor Yellow
if (Get-NetTCPConnection -LocalPort $serverPort -State Listen -ErrorAction SilentlyContinue) {
    Write-Host "    [+] Server already running on port $serverPort." -ForegroundColor Green
} else {
    Start-Process powershell -ArgumentList "-NoExit", "-File", "`"$(Join-Path $serverDir 'start_server.ps1')`"" -WorkingDirectory $serverDir
    $ready = $false
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline -and -not $ready) {
        Start-Sleep -Seconds 1
        try { $ready = (Invoke-RestMethod $healthUrl -TimeoutSec 2).status -eq "healthy" } catch {}
    }
    if (-not $ready) {
        Write-Host "    [!] Server did not become healthy within 60s. Check the server window." -ForegroundColor Red
        exit 1
    }
    Write-Host "    [+] Server is healthy (logs are in the new server window)." -ForegroundColor Green
}

if (-not $NoBrowser) { Start-Process $localhostUrl }

# ----------------------------------------------------- [4/4] Reset & watch ESP32
$result = 0
if ($espPresent) {
    Write-Host "`n[4/4] Resetting camera and waiting for it to connect..." -ForegroundColor Yellow
    & $python $watcher $Port $CameraTimeout
    $result = $LASTEXITCODE

    Write-Host "==========================================================" -ForegroundColor Cyan
    switch ($result) {
        0 { Write-Host " [+] Camera is online and streaming to SiteGuard!" -ForegroundColor Green }
        1 { Write-Host " [!] Could not open $Port. Close Arduino IDE / serial monitors and retry." -ForegroundColor Red }
        2 {
            $watchSsid = if ($hasWifiCreds) { $targetSsid } else { [regex]::Match((Get-Content $firmware -Raw), 'WIFI_SSID\s*=\s*"([^"]+)"').Groups[1].Value }
            Write-Host " [!] Camera could not join Wi-Fi '$watchSsid'. On the router/hotspot:" -ForegroundColor Red
            Write-Host "     - set the band to 2.4 GHz (ESP32 cannot use 5 GHz)" -ForegroundColor Red
            Write-Host "     - set security to WPA2-Personal, not WPA3" -ForegroundColor Red
            Write-Host "     - check the password and keep the board within range" -ForegroundColor Red
        }
        3 {
            Write-Host " [!] Camera joined Wi-Fi but frame uploads fail." -ForegroundColor Red
            Write-Host "     Allow port $serverPort through the firewall (run once as Administrator):" -ForegroundColor Red
            Write-Host "     New-NetFirewallRule -DisplayName `"SiteGuard $serverPort`" -Direction Inbound -Protocol TCP -LocalPort $serverPort -Action Allow -Profile Any" -ForegroundColor White
        }
        4 { Write-Host " [!] Camera sensor failed to start. Reseat the ribbon cable and press RST." -ForegroundColor Red }
    }
} else {
    Write-Host "`n[4/4] Backend is ready (no ESP32-CAM attached)." -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
}

Write-Host " Localhost : $localhostUrl" -ForegroundColor Cyan
if ($pcIps.Count -gt 0) {
    foreach ($ip in $pcIps) {
        Write-Host " Network   : http://${ip}:$serverPort" -ForegroundColor Cyan
    }
} else {
    Write-Host " Network   : (no active LAN IPv4 address detected)" -ForegroundColor Yellow
}
Write-Host " Stop      : .\stop_siteguard.ps1" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
exit $result
