#requires -RunAsAdministrator
[CmdletBinding()]
param(
    # Nrpt  = only *.rbxcdn.com via local proxy (default, does not touch system DNS)
    # Full  = legacy: set adapter DNS to 127.0.0.1 (proxy forwards non-Roblox to upstream)
    [ValidateSet('Nrpt', 'Full')]
    [string]$Mode = 'Nrpt'
)

$ErrorActionPreference = 'Stop'
$Scripts = $PSScriptRoot
$Root   = Split-Path -Parent $Scripts
$Src        = Join-Path $Root 'src\dnsonlien-dns.cs'
$Exe        = Join-Path $Root 'bin\dnsonlien-dns.exe'
$LogsDir    = Join-Path $Root 'logs'
$BackupFile = Join-Path $Root 'backup\dns-backup.json'
$LogFile    = Join-Path $Root 'logs\dnsonlien.log'
$ProgressFile = Join-Path $Root 'logs\install-progress.txt'
$SvcName    = 'dnsonlien-dns'
$NrptTag    = 'dnsonlien-rbxcdn'

foreach ($d in @($LogsDir, (Join-Path $Root 'backup'), (Join-Path $Root 'bin'))) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

function Log([string]$m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Mark([string]$m) {
    try { Add-Content -LiteralPath $ProgressFile -Value ("{0}  {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $m) -Encoding UTF8 } catch { }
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
    if (-not (Test-Path $Src)) {
        if (Test-Path $Exe) {
            Log "Source not found in package; using prebuilt binary: $Exe"
            return
        }
        throw 'Neither source (src\dnsonlien-dns.cs) nor prebuilt binary (bin\dnsonlien-dns.exe) found in package'
    }
    $csc = @(
        'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe',
        'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $csc) { throw 'csc.exe not found' }
    Log "Compiling proxy... ($csc)"
    $refs = @(
        '/r:System.dll',
        '/r:System.Core.dll',
        '/r:System.ServiceProcess.dll'
    )
    $compileOut = & $csc /nologo /optimize+ /target:exe /out:$Exe @refs $Src 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $Exe)) {
        foreach ($l in $compileOut) { Log "  csc: $l" }
        throw 'Compilation failed'
    }
    Log "Compiled OK: $Exe"
}

function Stop-ExistingService {
    Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 600
    $old = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
    if ($old) {
        Log "Stopping existing service '$SvcName'..."
        Stop-Service -Name $SvcName -Force -ErrorAction SilentlyContinue
        sc.exe delete $SvcName | Out-Null
        Start-Sleep -Milliseconds 600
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
    if (Test-Path $BackupFile) {
        Log "DNS backup already exists, keeping original: $BackupFile"
        return
    }
    $rows = Get-DnsRows
    if ($rows.Count -gt 0) {
        $rows | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $BackupFile -Encoding UTF8
        Log "DNS backup saved: $BackupFile ($($rows.Count) adapter(s))"
    } else {
        Log "WARN: no DNS servers found to back up"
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
    # Namespace with leading dot matches the domain and all subdomains
    Add-DnsClientNrptRule -Namespace '.rbxcdn.com' -NameServers $servers -Comment $NrptTag -DisplayName 'dnsonlien rbxcdn' -ErrorAction Stop | Out-Null
    Log "NRPT rule installed: .rbxcdn.com -> $($servers -join ', ')  (system DNS unchanged)"
}

function Set-LocalDns($rows) {
    # Legacy Full mode: set both families correctly without wiping IPv4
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

function Install-Service([string]$upstream) {
    $old = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
    if ($old) {
        sc.exe delete $SvcName | Out-Null
        Start-Sleep -Milliseconds 600
    }
    Mark "before New-Service"
    $bin = '"' + $Exe + '" --run --logdir "' + $LogsDir + '" --upstream "' + $upstream + '"'
    New-Service -Name $SvcName -BinaryPathName $bin -DisplayName 'dnsonlien DNS over HTTPS proxy' -StartupType Automatic | Out-Null
    Mark "after New-Service"
    sc.exe failure $SvcName reset= 3600 actions= restart/5000/restart/5000/restart/5000 | Out-Null
    Mark "after sc failure"
    Start-Service -Name $SvcName
    Mark "after Start-Service"
    Log "Service '$SvcName' installed and started (upstream=$upstream)"
}

function Wait-ProxyReady {
    for ($i = 0; $i -lt 40; $i++) {
        if (Test-Port '127.0.0.1' 53) { return $true }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Warn-Conflicts {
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

    # System resolver (NRPT path) — only meaningful after NRPT is applied
    if ($Mode -eq 'Nrpt') {
        $sys = Resolve-DnsName tr.rbxcdn.com -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
        if ($sys) { Log "OK: system resolve tr.rbxcdn.com -> $($sys.IPAddress) (NRPT)" }
        else { Log "WARN: system resolve of tr.rbxcdn.com failed (NRPT may need a moment / flush)" }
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
Write-Host '============================================'
Write-Host ''

try {
    Mark "start mode=$Mode"
    Stop-ExistingService
    Invoke-Compile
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
        # Ensure we are not leaving a previous Full-mode 127.0.0.1 on adapters
        foreach ($a in Get-RealAdapters) {
            $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
            if (@($v4.ServerAddresses) -contains '127.0.0.1') {
                if (Test-Path $BackupFile) {
                    try {
                        $rows = @(Get-Content -LiteralPath $BackupFile -Raw | ConvertFrom-Json)
                        $match = $rows | Where-Object { $_.IfIndex -eq $a.ifIndex -or $_.Alias -eq $a.Name } | Select-Object -First 1
                        if ($match -and @($match.V4).Count -gt 0) {
                            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ServerAddresses @($match.V4) -ErrorAction SilentlyContinue
                            Log "Restored adapter $($a.Name) DNS from backup (leaving Full mode)"
                        } else {
                            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
                            Log "Reset adapter $($a.Name) DNS to DHCP (was 127.0.0.1)"
                        }
                    } catch {
                        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
                    }
                } else {
                    Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
                    Log "Reset adapter $($a.Name) DNS to DHCP (was 127.0.0.1)"
                }
            }
        }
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
            Write-Host '  Only *.rbxcdn.com uses the local proxy — other apps'
            Write-Host '  keep normal DNS (no extra ping for games).'
        }
        Write-Host '  Use check.bat to verify anytime.'
    } else {
        Write-Host '  Installed, but final verification had warnings.'
        Write-Host '  Run check.bat to see details.'
        Write-Host '  If Cloudflare WARP is on - try disconnecting it.'
    }
    Write-Host '--------------------------------------------------------'
    Write-Host ''
} catch {
    Mark ("FATAL: " + $_.Exception.Message)
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host ''
    exit 1
}
