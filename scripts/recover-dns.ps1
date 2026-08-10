#requires -RunAsAdministrator
# Failsafe: if system DNS points at 127.0.0.1 but the proxy is dead, restore real DNS
# so the PC keeps internet after reboot / service crash.
[CmdletBinding()]
param(
    [string]$InstallRoot = '',
    # Force: always restore from backup + wipe NRPT (used by uninstall / manual recover)
    [switch]$Force
)

$ErrorActionPreference = 'Continue'
$NrptTag = 'dnsonlien-rbxcdn'

if (-not $InstallRoot) {
    if ($PSScriptRoot) {
        $parent = Split-Path -Parent $PSScriptRoot
        if (Test-Path (Join-Path $parent 'backup') -or Test-Path (Join-Path $parent 'scripts')) {
            $InstallRoot = $parent
        }
    }
}
if (-not $InstallRoot -or -not (Test-Path $InstallRoot)) {
    $InstallRoot = 'C:\ProgramData\dnsonlien'
}

$BackupFile = Join-Path $InstallRoot 'backup\dns-backup.json'
$LogsDir = Join-Path $InstallRoot 'logs'
$LogFile = Join-Path $LogsDir 'recover.log'

try { New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null } catch { }

function Log([string]$msg) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
    Write-Host $line
}

function Test-Port([string]$ip, [int]$port) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect($ip, $port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(500)) { $c.EndConnect($ar); return $true }
    } catch { }
    finally { try { $c.Close() } catch { } }
    return $false
}

function Get-AdapterIndex([int]$storedIndex, [string]$alias) {
    $a = Get-NetAdapter -InterfaceIndex $storedIndex -ErrorAction SilentlyContinue
    if ($a) { return $storedIndex }
    if ($alias) {
        $b = Get-NetAdapter -Name $alias -ErrorAction SilentlyContinue
        if ($b) { return $b.ifIndex }
    }
    return -1
}

function Test-AnyLoopbackDns {
    $up = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback' }
    foreach ($a in @($up)) {
        $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $v6 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue
        if (@($v4.ServerAddresses) -contains '127.0.0.1') { return $true }
        if (@($v6.ServerAddresses) -contains '::1') { return $true }
    }
    return $false
}

Log '=== dnsonlien DNS recover (failsafe) ==='
Log "InstallRoot=$InstallRoot Force=$Force"

$proxyUp = (Test-Port '127.0.0.1' 53) -or (Test-Port '::1' 53)
$loopbackDns = Test-AnyLoopbackDns
Log "proxy listening=$proxyUp  adapter DNS has 127.0.0.1/::1=$loopbackDns"

# Smart mode: only act when internet is at risk (loopback DNS without proxy)
if (-not $Force) {
    if (-not $loopbackDns) {
        # Nrpt-only install: system DNS is fine; do nothing
        Log 'OK: no loopback system DNS — nothing to recover (Nrpt-safe).'
        exit 0
    }
    if ($proxyUp) {
        Log 'OK: proxy is up on :53 — leaving DNS alone.'
        exit 0
    }
    Log 'DANGER: system DNS points to 127.0.0.1 but proxy is DOWN — restoring DNS...'
}

# Remove NRPT only when forcing or when proxy is dead (avoid half-working CDN)
if ($Force -or -not $proxyUp) {
    try {
        $rules = Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
            $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
        }
        foreach ($rule in @($rules)) {
            Remove-DnsClientNrptRule -Name $rule.Name -Force -ErrorAction SilentlyContinue
            Log "removed NRPT $($rule.Name)"
        }
    } catch { Log "NRPT: $($_.Exception.Message)" }
}

# Restore from backup when possible
$restored = 0
if (Test-Path $BackupFile) {
    try {
        $rows = @(Get-Content -LiteralPath $BackupFile -Raw | ConvertFrom-Json)
        foreach ($r in $rows) {
            $ifIndex = Get-AdapterIndex ([int]$r.IfIndex) $r.Alias
            if ($ifIndex -lt 0) { Log "SKIP adapter $($r.Alias)"; continue }
            try {
                $v4 = @($r.V4 | Where-Object { $_ -and $_ -ne '127.0.0.1' -and $_ -ne '0.0.0.0' -and $_ -ne '::1' })
                if ($v4.Count -gt 0) {
                    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ServerAddresses $v4 -ErrorAction Stop
                    Log "OK $($r.Alias) IPv4 -> $($v4 -join ', ')"
                } else {
                    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction Stop
                    Log "OK $($r.Alias) IPv4 -> DHCP"
                }
                $restored++
            } catch { Log "!! $($r.Alias): $($_.Exception.Message)" }
        }
    } catch { Log "backup parse: $($_.Exception.Message)" }
} else {
    Log "no backup at $BackupFile — will DHCP-reset loopback adapters"
}

# Hard clear any leftover 127.0.0.1 / ::1
$up = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback' }
foreach ($a in @($up)) {
    $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    $v6 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue
    if (@($v4.ServerAddresses) -contains '127.0.0.1') {
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
        Log "cleared loopback IPv4 on $($a.Name) -> DHCP"
    }
    if (@($v6.ServerAddresses) -contains '::1') {
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ResetServerAddresses -ErrorAction SilentlyContinue
        Log "cleared loopback IPv6 on $($a.Name)"
    }
}

Clear-DnsClientCache -ErrorAction SilentlyContinue | Out-Null
& ipconfig /flushdns | Out-Null
Log "recover done (restored rows=$restored). Internet should work again."
