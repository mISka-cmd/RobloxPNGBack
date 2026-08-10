#requires -RunAsAdministrator
[CmdletBinding()]
param(
    # Nrpt  = only *.rbxcdn.com via local proxy (default, does not touch system DNS)
    # Full  = legacy: set adapter DNS to 127.0.0.1 (DANGEROUS if service dies - use only if NRPT fails)
    [ValidateSet('Nrpt', 'Full')]
    [string]$Mode = 'Nrpt'
)

$ErrorActionPreference = 'Stop'
$Scripts = $PSScriptRoot
$PackageRoot = Split-Path -Parent $Scripts
$InstallRoot = 'C:\ProgramData\dnsonlien'
$Src        = Join-Path $PackageRoot 'src\dnsonlien-dns.cs'
$BuildExe   = Join-Path $PackageRoot 'bin\dnsonlien-dns.exe'
$Exe        = Join-Path $InstallRoot 'dnsonlien-dns.exe'
$LogsDir    = Join-Path $InstallRoot 'logs'
$BackupFile = Join-Path $InstallRoot 'backup\dns-backup.json'
$LogFile    = Join-Path $InstallRoot 'logs\dnsonlien.log'
$ProgressFile = Join-Path $InstallRoot 'logs\install-progress.txt'
$RecoverPs1 = Join-Path $InstallRoot 'scripts\recover-dns.ps1'
$SvcName    = 'dnsonlien-dns'
$NrptTag    = 'dnsonlien-rbxcdn'
$TaskName   = 'dnsonlien-dns-failsafe'

foreach ($d in @(
    $LogsDir,
    (Join-Path $InstallRoot 'backup'),
    (Join-Path $InstallRoot 'scripts'),
    (Join-Path $InstallRoot 'src'),
    (Join-Path $PackageRoot 'bin'),
    (Join-Path $PackageRoot 'logs'),
    (Join-Path $PackageRoot 'backup')
)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

function Log([string]$m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
    # Mirror into package folder so failures are visible even if ProgramData write fails
    try {
        $pkgLog = Join-Path $PackageRoot 'logs\dnsonlien.log'
        Add-Content -LiteralPath $pkgLog -Value $line -Encoding UTF8
    } catch { }
    Write-Host $line
}

function Mark([string]$m) {
    try { Add-Content -LiteralPath $ProgressFile -Value ("{0}  {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $m) -Encoding UTF8 } catch { }
}

# Native exe (schtasks/sc/csc) write to stderr; with $ErrorActionPreference=Stop that becomes a terminating
# error in PS 5.1 ("Не удается найти указанный файл" when task is missing). Always run them under Continue.
function Invoke-Native {
    param([scriptblock]$Command)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Command 2>&1
        $code = $LASTEXITCODE
        $text = ($out | ForEach-Object { "$_" }) -join ' '
        return [pscustomobject]@{ ExitCode = $code; Text = $text.Trim() }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Test-Port([string]$ip, [int]$port) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect($ip, $port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(700)) { $c.EndConnect($ar); return $true }
    } catch { }
    finally { try { $c.Close() } catch { } }
    return $false
}

function Invoke-Compile {
    $srcUse = $Src
    $outBuild = $BuildExe
    if (-not (Test-Path $srcUse)) {
        $pkgExe = Join-Path $PackageRoot 'dnsonlien-dns.exe'
        if (Test-Path $pkgExe) {
            Log "Source not found; using prebuilt package binary: $pkgExe"
            Copy-Item $pkgExe $outBuild -Force
            return
        }
        if (Test-Path $outBuild) {
            Log "Using existing build: $outBuild"
            return
        }
        throw 'Neither source nor prebuilt binary found in package'
    }
    $csc = @(
        'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe',
        'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $csc) { throw 'csc.exe not found' }
    Log "Compiling proxy... ($csc)"
    $refs = @('/r:System.dll', '/r:System.Core.dll', '/r:System.ServiceProcess.dll')
    $r = Invoke-Native { & $csc /nologo /optimize+ /target:exe /out:$outBuild @refs $srcUse }
    if ($r.ExitCode -ne 0 -or -not (Test-Path $outBuild)) {
        if ($r.Text) { Log "  csc: $($r.Text)" }
        throw 'Compilation failed'
    }
    Log "Compiled OK: $outBuild"
}

function Publish-ToProgramData {
    Log "Installing runtime to $InstallRoot (stable path for service after reboot)..."
    if (-not (Test-Path $BuildExe)) {
        throw "Build exe missing: $BuildExe"
    }
    Copy-Item -LiteralPath $BuildExe -Destination $Exe -Force
    $scriptDest = Join-Path $InstallRoot 'scripts'
    Get-ChildItem -LiteralPath (Join-Path $PackageRoot 'scripts') -Filter '*.ps1' -ErrorAction Stop | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $scriptDest -Force
    }
    if (Test-Path (Join-Path $PackageRoot 'src\dnsonlien-dns.cs')) {
        Copy-Item -LiteralPath (Join-Path $PackageRoot 'src\dnsonlien-dns.cs') -Destination (Join-Path $InstallRoot 'src\') -Force
    }
    foreach ($b in @('install.bat','uninstall.bat','check.bat','README.md')) {
        $p = Join-Path $PackageRoot $b
        if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination $InstallRoot -Force }
    }
    # Keep a copy of package backup seed if ProgramData has none yet
    $pkgBackup = Join-Path $PackageRoot 'backup\dns-backup.json'
    if ((Test-Path -LiteralPath $pkgBackup) -and -not (Test-Path -LiteralPath $BackupFile)) {
        Copy-Item -LiteralPath $pkgBackup -Destination $BackupFile -Force
    }
    if (-not (Test-Path -LiteralPath $Exe)) {
        throw "Publish failed: exe not at $Exe"
    }
    if (-not (Test-Path -LiteralPath $RecoverPs1)) {
        throw "Publish failed: recover script not at $RecoverPs1"
    }
    Log "Published: $Exe"
}

function Stop-ExistingService {
    Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 600
    $old = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
    if ($old) {
        Log "Stopping existing service '$SvcName'..."
        Stop-Service -Name $SvcName -Force -ErrorAction SilentlyContinue
        Invoke-Native { sc.exe delete $SvcName } | Out-Null
        Start-Sleep -Milliseconds 800
    }
}

function Get-RealAdapters {
    Get-NetAdapter | Where-Object {
        $_.Status -eq 'Up' -and
        $_.InterfaceDescription -notmatch 'Virtual|Loopback|TAP|Hyper-V|vEthernet|Bluetooth|WFP|VPN|VMware|Radmin|WireGuard|WARP|TUN'
    }
}

function Get-DnsRows {
    $rows = @()
    foreach ($a in Get-RealAdapters) {
        $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $v6 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue
        if (@($v4.ServerAddresses).Count -gt 0 -or @($v6.ServerAddresses).Count -gt 0) {
            $rows += [pscustomobject]@{
                Alias = $a.Name
                IfIndex = $a.ifIndex
                V4 = @($v4.ServerAddresses)
                V6 = @($v6.ServerAddresses)
            }
        }
    }
    return @($rows)
}

function Get-UpstreamDnsString {
    $ups = New-Object System.Collections.Generic.List[string]
    if (Test-Path $BackupFile) {
        try {
            $rows = @(Get-Content -LiteralPath $BackupFile -Raw | ConvertFrom-Json)
            foreach ($r in $rows) {
                foreach ($ip in @($r.V4)) {
                    if ($ip -and $ip -ne '127.0.0.1' -and $ip -ne '0.0.0.0' -and -not $ups.Contains($ip)) {
                        $ups.Add($ip)
                    }
                }
            }
        } catch { }
    }
    foreach ($r in Get-DnsRows) {
        foreach ($ip in @($r.V4)) {
            if ($ip -and $ip -ne '127.0.0.1' -and $ip -ne '0.0.0.0' -and -not $ups.Contains($ip)) {
                $ups.Add($ip)
            }
        }
    }
    if ($ups.Count -eq 0) {
        $ups.Add('8.8.8.8')
        $ups.Add('1.1.1.1')
    }
    return ($ups -join ',')
}

function Backup-Dns {
    # Always refresh backup if current DNS is real (not loopback) - safer for recover after reboot
    $rows = Get-DnsRows
    $real = @()
    foreach ($r in $rows) {
        $v4 = @($r.V4 | Where-Object { $_ -and $_ -ne '127.0.0.1' -and $_ -ne '0.0.0.0' })
        if ($v4.Count -gt 0) {
            $real += [pscustomobject]@{ Alias = $r.Alias; IfIndex = $r.IfIndex; V4 = $v4; V6 = @($r.V6) }
        }
    }
    if ($real.Count -gt 0) {
        $real | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $BackupFile -Encoding UTF8
        Log "DNS backup saved: $BackupFile ($($real.Count) adapter(s))"
        # Mirror into package folder if present
        $pkgBakDir = Join-Path $PackageRoot 'backup'
        try {
            New-Item -ItemType Directory -Path $pkgBakDir -Force | Out-Null
            Copy-Item $BackupFile (Join-Path $pkgBakDir 'dns-backup.json') -Force
        } catch { }
    } elseif (Test-Path $BackupFile) {
        Log "Keeping existing DNS backup (current adapters use loopback or empty): $BackupFile"
    } else {
        Log 'WARN: no DNS servers found to back up'
    }
}

function Clear-LoopbackSystemDns {
    $up = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback' }
    foreach ($a in @($up)) {
        $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $v6 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue
        if (@($v4.ServerAddresses) -contains '127.0.0.1') {
            if (Test-Path $BackupFile) {
                try {
                    $rows = @(Get-Content -LiteralPath $BackupFile -Raw | ConvertFrom-Json)
                    $match = $rows | Where-Object { $_.IfIndex -eq $a.ifIndex -or $_.Alias -eq $a.Name } | Select-Object -First 1
                    $want = @($match.V4 | Where-Object { $_ -and $_ -ne '127.0.0.1' })
                    if ($want.Count -gt 0) {
                        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ServerAddresses $want -ErrorAction SilentlyContinue
                        Log "Restored $($a.Name) IPv4 from backup (was 127.0.0.1)"
                        continue
                    }
                } catch { }
            }
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
            Log "Reset $($a.Name) IPv4 to DHCP (was 127.0.0.1)"
        }
        if (@($v6.ServerAddresses) -contains '::1') {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ResetServerAddresses -ErrorAction SilentlyContinue
            Log "Reset $($a.Name) IPv6 (was ::1)"
        }
    }
}

function Remove-DnsonlienNrpt {
    try {
        $rules = Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
            $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
        }
        foreach ($rule in @($rules)) {
            try {
                Remove-DnsClientNrptRule -Name $rule.Name -Force -ErrorAction SilentlyContinue
                Log "Removed NRPT rule $($rule.Name) ($($rule.Namespace))"
            } catch { }
        }
    } catch {
        Log "WARN: NRPT cleanup: $($_.Exception.Message)"
    }
}

function Set-NrptMode {
    Remove-DnsonlienNrpt
    $servers = @('127.0.0.1')
    if (Test-Port '::1' 53) { $servers = @('127.0.0.1', '::1') }
    Add-DnsClientNrptRule -Namespace '.rbxcdn.com' -NameServers $servers -Comment $NrptTag -DisplayName 'dnsonlien rbxcdn' -ErrorAction Stop | Out-Null
    Log "NRPT rule installed: .rbxcdn.com -> $($servers -join ', ')  (system DNS unchanged - reboot-safe)"
}

function Set-LocalDns($rows) {
    Write-Host ''
    Write-Host '  WARNING: Full mode sets system DNS to 127.0.0.1' -ForegroundColor Yellow
    Write-Host '  If the service fails after reboot, internet can break.' -ForegroundColor Yellow
    Write-Host '  Failsafe recover task is installed. Prefer Mode Nrpt.' -ForegroundColor Yellow
    Write-Host ''
    $useV6 = Test-Port '::1' 53
    $count = @($rows).Count
    foreach ($r in $rows) {
        Set-DnsClientServerAddress -InterfaceIndex $r.IfIndex -AddressFamily IPv4 -ServerAddresses @('127.0.0.1') -ErrorAction SilentlyContinue | Out-Null
        if ($useV6) {
            Set-DnsClientServerAddress -InterfaceIndex $r.IfIndex -AddressFamily IPv6 -ServerAddresses @('::1') -ErrorAction SilentlyContinue | Out-Null
        }
    }
    $suffix = if ($useV6) { ' + ::1' } else { '' }
    Log "LEGACY Full mode: system DNS switched to 127.0.0.1$suffix on $count adapter(s)"
}

function Install-FailsafeTask {
    # At boot + every 5 min: if DNS is 127.0.0.1 and proxy down -> restore DNS
    # IMPORTANT: never let schtasks stderr abort install (PS 5.1 + ErrorAction Stop)
    $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
    $tr = "`"$psExe`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$RecoverPs1`" -InstallRoot `"$InstallRoot`""

    Invoke-Native { schtasks.exe /Delete /TN $TaskName /F } | Out-Null
    $r1 = Invoke-Native { schtasks.exe /Create /TN $TaskName /TR $tr /SC ONSTART /RU SYSTEM /DELAY 0001:00 /F }
    Log "Failsafe task '$TaskName' exit=$($r1.ExitCode) $($r1.Text)"

    $task2 = $TaskName + '-poll'
    Invoke-Native { schtasks.exe /Delete /TN $task2 /F } | Out-Null
    $r2 = Invoke-Native { schtasks.exe /Create /TN $task2 /TR $tr /SC MINUTE /MO 5 /RU SYSTEM /F }
    Log "Failsafe poll '$task2' exit=$($r2.ExitCode) $($r2.Text)"
    # Non-fatal: service still works without scheduled failsafe
    if ($r1.ExitCode -ne 0 -or $r2.ExitCode -ne 0) {
        Log 'WARN: failsafe scheduled task setup had errors (install continues)'
    }
}

function Install-Service([string]$upstream) {
    if (-not (Test-Path -LiteralPath $Exe)) {
        throw "Service binary missing before install: $Exe (Publish-ToProgramData must run first)"
    }
    $old = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
    if ($old) {
        Invoke-Native { sc.exe delete $SvcName } | Out-Null
        Start-Sleep -Milliseconds 800
    }
    Mark "before New-Service"
    # Stable ProgramData path - survives reboot better than Desktop\Users
    $bin = '"' + $Exe + '" --run --logdir "' + $LogsDir + '" --upstream "' + $upstream + '"'
    New-Service -Name $SvcName -BinaryPathName $bin -DisplayName 'dnsonlien DNS over HTTPS proxy' -StartupType Automatic | Out-Null
    Mark "after New-Service"

    # Delayed auto-start: wait until network stack is up
    Invoke-Native { sc.exe config $SvcName start= delayed-auto } | Out-Null
    Invoke-Native { sc.exe config $SvcName depend= Tcpip/Afd } | Out-Null

    # Restart twice, then run recover-dns (clears 127.0.0.1 if proxy stays dead)
    $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # sc.exe: space after '=', whole command as one token
    $recoverCmd = "`"$psExe`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$RecoverPs1`" -InstallRoot `"$InstallRoot`""
    Invoke-Native { sc.exe failure $SvcName reset= 86400 actions= restart/5000/restart/15000/run/30000 } | Out-Null
    Invoke-Native { sc.exe failure $SvcName command= $recoverCmd } | Out-Null
    Mark "after sc failure"

    try {
        Start-Service -Name $SvcName -ErrorAction Stop
    } catch {
        throw "Start-Service failed for '$SvcName' (exe=$Exe): $($_.Exception.Message)"
    }
    Mark "after Start-Service"
    Log "Service '$SvcName' installed (delayed-auto, depend Tcpip/Afd, failsafe recover)"
    Log "  Image: $bin"
}

function Wait-ProxyReady {
    for ($i = 0; $i -lt 40; $i++) {
        if (Test-Port '127.0.0.1' 53) { return $true }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Warn-Conflicts {
    # zapret / winws - different job (DPI); OK with Nrpt mode
    $zapretSvc = Get-Service -Name 'zapret' -ErrorAction SilentlyContinue
    $winws = Get-Process -Name 'winws','goodbyedpi','WinDivert' -ErrorAction SilentlyContinue
    if ($zapretSvc -or $winws) {
        $st = if ($zapretSvc) { $zapretSvc.Status } else { 'n/a' }
        Log "INFO: zapret/winws detected (service=$st). Usually compatible - keep zapret ON; use Nrpt mode (default)."
        Log "INFO: zapret fixes DPI; dnsonlien fixes rbxcdn DNS spoofing. They solve different problems."
    }

    $warp = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match 'warp|CloudflareWARP|Cloudflare' }
    if ($warp) {
        Log "WARN: Cloudflare WARP (or similar) is running - it can fight local DNS. Prefer disconnect WARP while using dnsonlien."
    }
    $portOwners = Get-NetTCPConnection -LocalPort 53 -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $_.OwningProcess -ne 0 }
    $ours = @(Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    foreach ($l in @($portOwners)) {
        if ($ours -contains $l.OwningProcess) { continue }
        $proc = Get-Process -Id $l.OwningProcess -ErrorAction SilentlyContinue
        if ($proc -and $proc.ProcessName -ne 'dnsonlien-dns') {
            Log "WARN: port 53 also held by PID $($l.OwningProcess) ($($proc.ProcessName))"
        }
    }
}

function Test-Roblox {
    $ok = $true
    $r = Resolve-DnsName tr.rbxcdn.com -Server 127.0.0.1 -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
    if (-not $r) { Log "WARN: tr.rbxcdn.com did not resolve via proxy"; $ok = $false }
    else { Log "OK: tr.rbxcdn.com -> $($r.IPAddress) (via 127.0.0.1)" }

    if ($Mode -eq 'Nrpt') {
        $sys = Resolve-DnsName tr.rbxcdn.com -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
        if ($sys) { Log "OK: system resolve tr.rbxcdn.com -> $($sys.IPAddress) (NRPT)" }
        else { Log "WARN: system resolve of tr.rbxcdn.com failed (NRPT may need a moment / flush)" }

        # Critical: normal internet must work via system DNS (not loopback)
        $g = Resolve-DnsName dns.google -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
        if ($g) { Log "OK: normal DNS dns.google -> $($g.IPAddress) (reboot-safe path)" }
        else { Log "WARN: normal domain resolve failed"; $ok = $false }

        $bad = $false
        foreach ($a in Get-RealAdapters) {
            $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
            if (@($v4.ServerAddresses) -contains '127.0.0.1') {
                Log "CRITICAL: adapter $($a.Name) still has DNS 127.0.0.1 - will break internet if service dies!"
                $bad = $true
            }
        }
        if ($bad) { $ok = $false }
    }

    try {
        $api = Invoke-RestMethod 'https://thumbnails.roblox.com/v1/users/avatar?userIds=1&size=100x100&format=Png' -TimeoutSec 20
        $url = $api.data[0].imageUrl
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Timeout = 20000
        $req.UserAgent = 'Mozilla/5.0'
        $resp = $req.GetResponse()
        $ms = New-Object System.IO.MemoryStream
        $rs = $resp.GetResponseStream()
        $buf = New-Object byte[] 4096
        while (($n = $rs.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) }
        $b = $ms.ToArray()
        $isPng = $b.Length -gt 8 -and $b[0] -eq 0x89 -and $b[1] -eq 0x50 -and $b[2] -eq 0x4E -and $b[3] -eq 0x47
        if ($isPng) { Log "OK: test image downloaded ($($b.Length) bytes, valid PNG): $url" }
        else { Log "WARN: image downloaded but not a PNG ($($b.Length) bytes)"; $ok = $false }
        try { $resp.Close() } catch { }
    } catch { Log "WARN: image test failed: $($_.Exception.Message)"; $ok = $false }
    return $ok
}

Write-Host ''
Write-Host '============================================'
Write-Host '  dnsonlien - Roblox image DNS fix (DoH)'
Write-Host "  Mode: $Mode"
Write-Host "  Install dir: $InstallRoot"
Write-Host '============================================'
Write-Host ''

try {
    Mark "start mode=$Mode"
    if ($Mode -eq 'Full') {
        Write-Host '  You selected Full mode. Prefer default Nrpt unless NRPT fails.' -ForegroundColor Yellow
    }
    Stop-ExistingService
    Invoke-Compile
    Publish-ToProgramData
    Warn-Conflicts

    $svcRunning = (Get-Service -Name $SvcName -ErrorAction SilentlyContinue).Status -eq 'Running'
    if (-not $svcRunning) {
        Log 'Standalone pre-test (does not touch system DNS yet)...'
        $upstreamPre = Get-UpstreamDnsString
        $p = Start-Process -FilePath $Exe -ArgumentList @('--logdir', $LogsDir, '--upstream', $upstreamPre) -PassThru -WindowStyle Hidden
        Start-Sleep -Milliseconds 1500
        $r = Resolve-DnsName tr.rbxcdn.com -Server 127.0.0.1 -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 400
        if ($r) { Log "OK: pre-test passed (tr.rbxcdn.com -> $($r.IPAddress))" }
        else { Log 'WARN: pre-test could not resolve tr.rbxcdn.com, continuing anyway' }
    }

    $backup = Get-DnsRows
    Backup-Dns
    $upstream = Get-UpstreamDnsString
    Log "Upstream DNS for non-Roblox forward: $upstream"
    Install-Service $upstream
    Install-FailsafeTask

    if (-not (Wait-ProxyReady)) {
        Log 'WARN: proxy port 53 not responding after start'
        $portOwners = Get-NetTCPConnection -LocalPort 53 -State Listen -ErrorAction SilentlyContinue
        if ($portOwners) {
            foreach ($l in $portOwners) {
                $proc = Get-Process -Id $l.OwningProcess -ErrorAction SilentlyContinue
                Log "WARN: port 53 is held by PID $($l.OwningProcess) ($($proc.ProcessName)) - disable that program first"
            }
        }
    }

    if ($Mode -eq 'Nrpt') {
        Clear-LoopbackSystemDns
        Set-NrptMode
    } else {
        Remove-DnsonlienNrpt
        Set-LocalDns $backup
    }
    Mark "after DNS mode apply"

    Clear-DnsClientCache | Out-Null
    ipconfig /flushdns | Out-Null
    Log 'DNS cache flushed'

    Mark "before verification"
    Log 'Running final verification...'
    $ok = Test-Roblox
    Mark "verification done"

    Write-Host ''
    Write-Host '--------------------------------------------------------'
    if ($ok) {
        Write-Host '  FIX APPLIED SUCCESSFULLY. Restart Roblox and images'
        Write-Host '  should load now. The service works automatically.'
        if ($Mode -eq 'Nrpt') {
            Write-Host '  Only *.rbxcdn.com uses the local proxy - other apps'
            Write-Host '  keep normal DNS. Reboot will NOT kill internet.'
        } else {
            Write-Host '  Full mode: failsafe will restore DNS if proxy dies.'
        }
        Write-Host '  Use check.bat to verify anytime.'
    } else {
        Write-Host '  Installed, but final verification had warnings.'
        Write-Host '  Run check.bat to see details.'
        Write-Host '  If no internet: run uninstall.bat or scripts\recover-dns.ps1 -Force'
    }
    Write-Host '--------------------------------------------------------'
    Write-Host ''
} catch {
    Mark ("FATAL: " + $_.Exception.Message)
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'If internet is broken, run: scripts\recover-dns.ps1 -Force' -ForegroundColor Yellow
    Write-Host ''
    exit 1
}
