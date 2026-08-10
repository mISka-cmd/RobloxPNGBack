#requires -RunAsAdministrator
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$Scripts = $PSScriptRoot
$Root = Split-Path -Parent $Scripts
$BackupFile = Join-Path $Root 'backup\dns-backup.json'
$LogsDir = Join-Path $Root 'logs'
$UninstallLog = Join-Path $LogsDir 'uninstall.log'
$SvcName = 'dnsonlien-dns'
$NrptTag = 'dnsonlien-rbxcdn'

function Log([string]$msg) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Write-Host $msg
    try { Add-Content -LiteralPath $UninstallLog -Value $line -Encoding UTF8 } catch { }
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

function Test-ProxyDns([int]$ifIndex) {
    $v4 = Get-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    $v6 = Get-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue
    $has4 = @($v4.ServerAddresses) -contains '127.0.0.1'
    $has6 = @($v6.ServerAddresses) -contains '::1'
    return [pscustomobject]@{ HasLocal4 = $has4; HasLocal6 = $has6 }
}

function Remove-DnsonlienNrpt {
    $removed = 0
    try {
        $rules = Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
            $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
        }
        foreach ($rule in @($rules)) {
            try {
                Remove-DnsClientNrptRule -Name $rule.Name -Force -ErrorAction Stop
                Log "  removed NRPT: $($rule.Name) ($($rule.Namespace))"
                $removed++
            } catch {
                Log "  !! could not remove NRPT $($rule.Name): $($_.Exception.Message)"
            }
        }
    } catch {
        Log "  NRPT query failed: $($_.Exception.Message)"
    }
    if ($removed -eq 0) { Log '  no dnsonlien NRPT rules found' }
    else { Log "  removed $removed NRPT rule(s)" }
}

try {
    if (-not (Test-Path $LogsDir)) { New-Item -ItemType Directory -Path $LogsDir | Out-Null }
} catch { }

Log '============================================'
Log '  dnsonlien - uninstall / rollback'
Log '============================================'

# 1. Stop and delete the service
Log 'Step 1/4 - stop and remove service...'
Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 600
$svc = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
if ($svc) {
    try { Stop-Service -Name $SvcName -Force -ErrorAction Stop } catch { }
    Start-Sleep -Milliseconds 400
    & sc.exe delete $SvcName | Out-Null
    Start-Sleep -Milliseconds 700
    Log "Service '$SvcName' removed."
} else {
    Log "Service '$SvcName' not installed (nothing to delete)."
}
Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300

# 2. Remove NRPT rules (default install mode)
Log 'Step 2/4 - remove NRPT rules...'
Remove-DnsonlienNrpt

# 3. Restore DNS from backup (for Full/legacy installs)
Log 'Step 3/4 - restore DNS from backup...'
$restored = 0
if (Test-Path $BackupFile) {
    $rows = @(Get-Content -LiteralPath $BackupFile -Raw | ConvertFrom-Json)
    foreach ($r in $rows) {
        $ifIndex = Get-AdapterIndex $r.IfIndex $r.Alias
        if ($ifIndex -lt 0) {
            Log "  SKIP: adapter not found: $($r.Alias) (stored ifIndex $($r.IfIndex))"
            continue
        }
        try {
            if (@($r.V4).Count -gt 0) {
                Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ServerAddresses @($r.V4) -ErrorAction Stop
                Log "  OK: $($r.Alias) IPv4 -> $(@($r.V4) -join ', ')"
            } else {
                Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction Stop
                Log "  OK: $($r.Alias) IPv4 -> DHCP"
            }
            if (@($r.V6).Count -gt 0) {
                Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv6 -ServerAddresses @($r.V6) -ErrorAction SilentlyContinue
                Log "  OK: $($r.Alias) IPv6 -> $(@($r.V6) -join ', ')"
            } else {
                # clear leftover ::1 if we had set it in Full mode
                $probe = Test-ProxyDns $ifIndex
                if ($probe.HasLocal6) {
                    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv6 -ResetServerAddresses -ErrorAction SilentlyContinue
                }
            }
            $restored++
        } catch {
            Log "  !! could not restore $($r.Alias): $($_.Exception.Message)"
        }
    }
    Log "Restored DNS from backup for $restored adapter(s)."
} else {
    Log 'No backup found - will only clear leftover 127.0.0.1 / ::1.'
}

# 4. Safety net: no adapter may keep pointing at the proxy
Log 'Step 4/4 - force-reset any leftover proxy DNS...'
$reset = 0
$up = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback' }
foreach ($a in $up) {
    $probe = Test-ProxyDns $a.ifIndex
    if ($probe.HasLocal4 -or $probe.HasLocal6) {
        if ($probe.HasLocal4) {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
        }
        if ($probe.HasLocal6) {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ResetServerAddresses -ErrorAction SilentlyContinue
        }
        $reset++
        Log "  reset proxy DNS on $($a.Name)"
    }
}
Log "Reset leftover proxy DNS on $reset adapter(s)."

# Verify
$bad = @()
foreach ($a in $up) {
    $v4 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    $v6 = Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue
    $list = @($v4.ServerAddresses) + @($v6.ServerAddresses)
    if ($list -contains '127.0.0.1' -or $list -contains '::1') {
        $bad += "$($a.Name): $($list -join ', ')"
    }
}
if ($bad.Count -gt 0) {
    Log "WARNING: still proxy: $($bad -join '; ')"
} else {
    Log 'OK: no adapter points at the local proxy anymore.'
}

$nrptLeft = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
    $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
})
if ($nrptLeft.Count -gt 0) {
    Log "WARNING: NRPT rules still present: $($nrptLeft.Count)"
} else {
    Log 'OK: no dnsonlien NRPT rules left.'
}

Clear-DnsClientCache | Out-Null
& ipconfig /flushdns | Out-Null
Log 'DNS cache flushed.'

Log '--------------------------------------------'
Log 'Current IPv4 DNS servers:'
Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.ServerAddresses } |
    ForEach-Object { Log ("  {0}: {1}" -f $_.InterfaceAlias, ($_.ServerAddresses -join ', ')) }
Log '--------------------------------------------'
Log 'ROLLBACK COMPLETE. Original DNS settings restored.'
