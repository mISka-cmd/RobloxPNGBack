#requires -RunAsAdministrator
[CmdletBinding()]
param()

# Continue: native tools (schtasks/sc) must not abort the whole rollback
$ErrorActionPreference = 'Continue'
$Scripts = $PSScriptRoot
$Root = Split-Path -Parent $Scripts
$InstallRoot = 'C:\ProgramData\dnsonlien'
$BackupCandidates = @(
    (Join-Path $InstallRoot 'backup\dns-backup.json'),
    (Join-Path $Root 'backup\dns-backup.json')
)
$LogsDir = Join-Path $Root 'logs'
if (-not (Test-Path $LogsDir)) {
    try { New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null } catch { }
}
$UninstallLog = Join-Path $LogsDir 'uninstall.log'
$SvcName = 'dnsonlien-dns'
$NrptTag = 'dnsonlien-rbxcdn'
$TaskNames = @('dnsonlien-dns-failsafe', 'dnsonlien-dns-failsafe-poll')

function Log([string]$msg) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Write-Host $msg
    try { Add-Content -LiteralPath $UninstallLog -Value $line -Encoding UTF8 } catch { }
}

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
        $rules = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
            $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
        })
        foreach ($rule in $rules) {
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

function Remove-FailsafeTasks {
    foreach ($tn in $TaskNames) {
        $r = Invoke-Native { schtasks.exe /Delete /TN $tn /F }
        if ($r.ExitCode -eq 0) { Log "  removed task: $tn" }
        else { Log "  task $tn : not present or already gone" }
    }
}

function Stop-And-Delete-Service {
    # 1) Kill auto-restart so sc delete is not fighting failure actions
    Invoke-Native { sc.exe failure $SvcName reset= 0 actions= '//' } | Out-Null
    Invoke-Native { sc.exe failureflag $SvcName 0 } | Out-Null
    Invoke-Native { sc.exe config $SvcName start= disabled } | Out-Null

    # 2) Stop cleanly, then force-kill process
    $svc = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
    if ($svc) {
        try { Stop-Service -Name $SvcName -Force -ErrorAction SilentlyContinue } catch { }
    }
    Start-Sleep -Milliseconds 400
    Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500

    # 3) Wait until process is really gone
    for ($i = 0; $i -lt 20; $i++) {
        $p = Get-Process dnsonlien-dns -ErrorAction SilentlyContinue
        if (-not $p) { break }
        try { $p | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
        Start-Sleep -Milliseconds 300
    }

    # 4) Delete service and wait until SCM forgets it (avoids "need second uninstall")
    $svc = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
    if ($svc) {
        $r = Invoke-Native { sc.exe delete $SvcName }
        Log "  sc delete: exit=$($r.ExitCode) $($r.Text)"
    } else {
        Log "  service not installed"
    }

    $gone = $false
    for ($i = 0; $i -lt 30; $i++) {
        Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        $svc = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
        if (-not $svc) { $gone = $true; break }
        # Still marked for delete / stuck - try delete again
        if ($i -eq 10 -or $i -eq 20) {
            Invoke-Native { sc.exe delete $SvcName } | Out-Null
        }
        Start-Sleep -Milliseconds 400
    }
    if ($gone) { Log "  service fully removed" }
    else { Log "  WARN: service still visible to SCM (may need reboot to clear name); DNS will still be restored" }
}

function Restore-DnsFromBackup {
    $BackupFile = $BackupCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $restored = 0
    if ($BackupFile) {
        Log "  using backup: $BackupFile"
        try {
            $rows = @(Get-Content -LiteralPath $BackupFile -Raw -ErrorAction Stop | ConvertFrom-Json)
        } catch {
            Log "  !! backup read failed: $($_.Exception.Message)"
            $rows = @()
        }
        foreach ($r in $rows) {
            $ifIndex = Get-AdapterIndex ([int]$r.IfIndex) $r.Alias
            if ($ifIndex -lt 0) {
                Log "  SKIP: adapter not found: $($r.Alias) (stored ifIndex $($r.IfIndex))"
                continue
            }
            try {
                $v4 = @($r.V4 | Where-Object { $_ -and $_ -ne '127.0.0.1' -and $_ -ne '0.0.0.0' })
                if ($v4.Count -gt 0) {
                    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ServerAddresses $v4 -ErrorAction Stop
                    Log "  OK: $($r.Alias) IPv4 -> $($v4 -join ', ')"
                } else {
                    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction Stop
                    Log "  OK: $($r.Alias) IPv4 -> DHCP"
                }
                if (@($r.V6).Count -gt 0) {
                    $v6 = @($r.V6 | Where-Object { $_ -and $_ -ne '::1' })
                    if ($v6.Count -gt 0) {
                        Set-DnsClientServerAddress -InterfaceIndex $ifIndex -AddressFamily IPv6 -ServerAddresses $v6 -ErrorAction SilentlyContinue
                    }
                }
                $restored++
            } catch {
                Log "  !! could not restore $($r.Alias): $($_.Exception.Message)"
            }
        }
        Log "  restored from backup: $restored adapter(s)"
    } else {
        Log '  no backup found - will only clear leftover 127.0.0.1 / ::1'
    }
}

function Clear-LoopbackDns {
    $reset = 0
    $up = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback' }
    foreach ($a in @($up)) {
        $probe = Test-ProxyDns $a.ifIndex
        if ($probe.HasLocal4 -or $probe.HasLocal6) {
            if ($probe.HasLocal4) {
                Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ResetServerAddresses -ErrorAction SilentlyContinue
            }
            if ($probe.HasLocal6) {
                Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ResetServerAddresses -ErrorAction SilentlyContinue
            }
            $reset++
            Log "  cleared loopback DNS on $($a.Name)"
        }
    }
    Log "  cleared loopback on $reset adapter(s)"
    return @($up)
}

function Remove-ProgramData {
    if (-not (Test-Path -LiteralPath $InstallRoot)) {
        Log "  $InstallRoot already gone"
        return
    }
    for ($i = 1; $i -le 4; $i++) {
        Get-Process dnsonlien-dns -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 400
        try {
            Remove-Item -LiteralPath $InstallRoot -Recurse -Force -ErrorAction Stop
            Log "  removed $InstallRoot"
            return
        } catch {
            Log "  retry $i remove ProgramData: $($_.Exception.Message)"
        }
    }
    Log "  WARN: could not fully remove $InstallRoot (files may be locked)"
}

function Test-FullyClean {
    $problems = @()
    if (Get-Service -Name $SvcName -ErrorAction SilentlyContinue) { $problems += 'service still exists' }
    if (Get-Process dnsonlien-dns -ErrorAction SilentlyContinue) { $problems += 'process still running' }
    $nrpt = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object {
        $_.Comment -eq $NrptTag -or $_.DisplayName -like 'dnsonlien*' -or $_.Namespace -eq '.rbxcdn.com'
    })
    if ($nrpt.Count -gt 0) { $problems += "NRPT rules left: $($nrpt.Count)" }
    $up = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch 'Loopback' }
    foreach ($a in @($up)) {
        $probe = Test-ProxyDns $a.ifIndex
        if ($probe.HasLocal4 -or $probe.HasLocal6) { $problems += "loopback DNS on $($a.Name)" }
    }
    foreach ($tn in $TaskNames) {
        $q = Invoke-Native { schtasks.exe /Query /TN $tn }
        if ($q.ExitCode -eq 0) { $problems += "task left: $tn" }
    }
    return $problems
}

Log '============================================'
Log '  dnsonlien - uninstall / rollback (one-shot)'
Log '============================================'

# Order matters for ONE run:
# tasks first (no poll during teardown) -> kill service restart policy -> delete service -> DNS -> ProgramData
Log 'Step 1/6 - remove failsafe scheduled tasks...'
Remove-FailsafeTasks

Log 'Step 2/6 - disable, stop, and delete service...'
Stop-And-Delete-Service

Log 'Step 3/6 - remove NRPT rules...'
Remove-DnsonlienNrpt

Log 'Step 4/6 - restore DNS from backup...'
Restore-DnsFromBackup

Log 'Step 5/6 - force-clear any leftover 127.0.0.1 / ::1...'
$up = Clear-LoopbackDns

Log 'Step 6/6 - remove ProgramData install dir...'
Remove-ProgramData

Clear-DnsClientCache -ErrorAction SilentlyContinue | Out-Null
Invoke-Native { ipconfig /flushdns } | Out-Null
Log 'DNS cache flushed.'

# Second pass of NRPT + loopback in case something raced
Remove-DnsonlienNrpt
Clear-LoopbackDns | Out-Null

$problems = Test-FullyClean

Log '--------------------------------------------'
Log 'Current IPv4 DNS servers:'
Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.ServerAddresses } |
    ForEach-Object { Log ("  {0}: {1}" -f $_.InterfaceAlias, ($_.ServerAddresses -join ', ')) }
Log '--------------------------------------------'

if ($problems.Count -eq 0) {
    Log 'ROLLBACK COMPLETE (one-shot OK). dnsonlien is fully off - no second uninstall needed.'
} else {
    Log "ROLLBACK mostly done, leftover: $($problems -join '; ')"
    Log 'If internet is fine you can ignore this. Otherwise run uninstall.bat once more or reboot.'
}
