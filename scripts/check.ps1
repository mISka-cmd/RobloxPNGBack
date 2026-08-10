#requires -RunAsAdministrator
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$SvcName = 'dnsonlien-dns'
$NrptTag = 'dnsonlien-rbxcdn'
$Report = @()
function Rep($s) { $script:Report += $s; Write-Host $s }

Write-Host ''
Write-Host '================  dnsonlien status  ================'

Rep '  --- Mode ---'
$nrpt = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
    $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
})
$sysLocal = $false
Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
    if (@($_.ServerAddresses) -contains '127.0.0.1') { $script:sysLocal = $true }
}
if ($nrpt.Count -gt 0) {
    foreach ($r in $nrpt) {
        Rep ("    NRPT: {0} -> {1}" -f $r.Namespace, (($r.NameServers) -join ', '))
    }
    Rep '    Mode: Nrpt (only *.rbxcdn.com via proxy - normal DNS for everything else)'
} elseif ($sysLocal) {
    Rep '    Mode: Full/legacy (system DNS = 127.0.0.1 for ALL names)'
} else {
    Rep '    Mode: not configured (no NRPT, system DNS is not 127.0.0.1)'
}

Rep '  --- Network adapter used by default (route 0.0.0.0) ---'
$route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Where-Object { $_.NextHop -notmatch '0\.0\.0\.0' } | Sort-Object RouteMetric | Select-Object -First 1
if ($route) {
    $a = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
    Rep ("    Default gateway via: {0} (ifIndex {1})" -f $a.Name, $route.InterfaceIndex)
} else { Rep '    NO default route found' }

# CRITICAL: DNS=127.0.0.1 but nothing on :53 -> no internet after reboot / service crash
$portUp = $false
try {
    $c = New-Object System.Net.Sockets.TcpClient
    $iar = $c.BeginConnect('127.0.0.1', 53, $null, $null)
    if ($iar.AsyncWaitHandle.WaitOne(400)) { $c.EndConnect($iar); $portUp = $true }
    $c.Close()
} catch { }
if ($sysLocal -and -not $portUp) {
    Write-Host ''
    Write-Host '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!' -ForegroundColor Red
    Write-Host ' CRITICAL: system DNS is 127.0.0.1 but proxy is DOWN' -ForegroundColor Red
    Write-Host ' Internet will NOT work. Run uninstall.bat OR:' -ForegroundColor Red
    Write-Host '   powershell -File scripts\recover-dns.ps1 -Force' -ForegroundColor Yellow
    Write-Host '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!' -ForegroundColor Red
    Write-Host ''
    Rep '  CRITICAL FAILSAFE: DNS=127.0.0.1 + port 53 down - run recover-dns.ps1 -Force'
}

Rep '  --- Service ---'
$svc = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
if (-not $svc) { Rep '  NOT INSTALLED' } else {
    Rep ("  {0}: {1}" -f $SvcName, $svc.Status)
    try {
        $cfg = sc.exe qc $SvcName | Out-String
        if ($cfg -match 'DELAYED') { Rep '    start: delayed-auto (good for reboot)' }
        if ($cfg -match 'C:\\ProgramData\\dnsonlien') { Rep '    path: ProgramData (stable)' }
        elseif ($cfg -match 'BINARY_PATH_NAME') { Rep ("    " + (($cfg -split "`n" | Where-Object { $_ -match 'BINARY' } | Select-Object -First 1))) }
    } catch { }
}
if (Test-Path 'C:\ProgramData\dnsonlien\dnsonlien-dns.exe') {
    Rep '  Install dir: C:\ProgramData\dnsonlien'
}

Rep '  --- Who owns port 53 ---'
$listeners = Get-NetTCPConnection -LocalPort 53 -State Listen -ErrorAction SilentlyContinue
if (-not $listeners) {
    Rep '    NOBODY is listening on 53 (proxy is DOWN)'
} else {
    foreach ($l in $listeners) {
        $p = Get-Process -Id $l.OwningProcess -ErrorAction SilentlyContinue
        Rep ("    {0}:{1} -> PID {2} ({3})" -f $l.LocalAddress, $l.LocalPort, $l.OwningProcess, $p.ProcessName)
    }
    $ours = Get-Process dnsonlien-dns -ErrorAction SilentlyContinue
    if (-not $ours) { Rep '    WARN: port 53 is held by ANOTHER program - proxy cannot bind!' }
}

Rep '--- DNS servers (IPv4) ---'
Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses } | ForEach-Object {
    Rep ("    {0}: {1}" -f $_.InterfaceAlias, ($_.ServerAddresses -join ', '))
}

Rep '--- zapret / DPI tools ---'
$zapretSvc = Get-Service -Name 'zapret' -ErrorAction SilentlyContinue
$winws = @(Get-Process -Name 'winws','goodbyedpi' -ErrorAction SilentlyContinue)
if ($zapretSvc) { Rep ("    service zapret: {0}" -f $zapretSvc.Status) }
if ($winws.Count -gt 0) {
    foreach ($p in $winws) { Rep ("    process: {0} PID {1}" -f $p.ProcessName, $p.Id) }
}
if ($zapretSvc -or $winws.Count -gt 0) {
    Rep '    OK: zapret/winws detected - usually COMPATIBLE with dnsonlien Nrpt mode'
    Rep '    (zapret = DPI bypass; dnsonlien = rbxcdn DNS only - keep both)'
} else {
    Rep '    none detected (optional for RU users)'
}

Rep '--- VPN / WARP / proxy adapters present? ---'
$vpns = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'Virtual|TAP|TUN|WireGuard|WARP|Cloudflare|VPN|vEthernet|Radmin|VMware' }
if ($vpns) { foreach ($v in $vpns) { Rep ("    ACTIVE: {0} ({1})" -f $v.Name, $v.InterfaceDescription) } }
else { Rep '    none' }
$warp = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match 'Cloudflare|WARP|warp-svc' }
if ($warp) { Rep '    WARN: Cloudflare WARP process is RUNNING (can break DNS) - try disconnect' }

Rep '--- DNS via our proxy (127.0.0.1) ---'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$r = Resolve-DnsName tr.rbxcdn.com -Server 127.0.0.1 -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
$sw.Stop()
if ($r) { Rep ("    OK: tr.rbxcdn.com -> {0}  ({1} ms)" -f $r.IPAddress, $sw.ElapsedMilliseconds) }
else { Rep ("    FAIL: proxy returned no A record  ({0} ms)" -f $sw.ElapsedMilliseconds) }

Rep '--- System resolve (uses NRPT if installed) ---'
$sw2 = [System.Diagnostics.Stopwatch]::StartNew()
$sysR = Resolve-DnsName tr.rbxcdn.com -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
$sw2.Stop()
if ($sysR) { Rep ("    OK: tr.rbxcdn.com -> {0}  ({1} ms)" -f $sysR.IPAddress, $sw2.ElapsedMilliseconds) }
else { Rep ("    FAIL: system could not resolve tr.rbxcdn.com  ({0} ms)" -f $sw2.ElapsedMilliseconds) }

Rep '--- Normal domain latency (should stay fast; not via DoH in Nrpt mode) ---'
$sw3 = [System.Diagnostics.Stopwatch]::StartNew()
$g = Resolve-DnsName dns.google -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
$sw3.Stop()
if ($g) { Rep ("    OK: dns.google -> {0}  ({1} ms)" -f $g.IPAddress, $sw3.ElapsedMilliseconds) }
else { Rep ("    FAIL: dns.google  ({0} ms)" -f $sw3.ElapsedMilliseconds) }
if ($sysLocal -and $sw3.ElapsedMilliseconds -gt 500) {
    Rep '    WARN: high latency on normal DNS - Full mode forces all names through proxy'
}

Rep '--- Direct DNS to 8.8.8.8 (UDP) to detect ISP spoofing ---'
$d = Resolve-DnsName tr.rbxcdn.com -Server 8.8.8.8 -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
if ($d) { Rep ("    direct: tr.rbxcdn.com -> {0}" -f $d.IPAddress) }
else { Rep '    FAIL: direct 8.8.8.8 returned nothing (spoofed/blocked - exactly what we fix)' }

Rep '--- DoH bootstrap: can we reach upstream DNS over TCP/443? ---'
foreach ($hp in @('1.1.1.1','8.8.8.8')) {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect($hp, 443, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(3000)) { $c.EndConnect($iar); Rep ("    OK: TCP {0}:443 reachable" -f $hp); $c.Close() }
        else { $c.Close(); Rep ("    FAIL: TCP {0}:443 blocked/stalled" -f $hp) }
    } catch { Rep ("    FAIL: TCP {0}:443 -> {1}" -f $hp, $_.Exception.Message) }
}

Rep '--- Roblox thumbnail test ---'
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
    if ($isPng) { Rep ("    OK: image loaded ({0} bytes, PNG)" -f $b.Length) }
    else { Rep ("    WARN: got {0} bytes, not a PNG" -f $b.Length) }
    try { $resp.Close() } catch { }
} catch { Rep ("    FAIL: {0}" -f $_.Exception.Message) }

Rep '===================================================='
if ($Report.Count -gt 0) {
    try {
        $out = Join-Path $PSScriptRoot '..\logs\check.txt'
        $Report | Set-Content -LiteralPath $out -Encoding UTF8
    } catch {}
}
Write-Host ''
Write-Host 'Full report saved to logs\check.txt - attach it if asking for help.'
