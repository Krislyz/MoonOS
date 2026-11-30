#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Reverts a run of Apply-MoonOS.ps1 from its backup folder.

.DESCRIPTION
    Replays the registry exports taken before each change, deletes values and keys the apply run created,
    restores service start types, scheduled task states, the previous power scheme, adapter bindings,
    firewall rules, and PnP devices, recreates a deleted WER service registration, removes the NCSI
    listener task and its probe settings, and resets the time source. Edge is reinstalled only with
    -ReinstallEdge. Fonts that were installed are left in place unless -RemoveFonts is given.

.PARAMETER BackupDir
    The backup folder written by the apply run. Defaults to the most recent one under
    C:\Windows\MoonOS\backups.

.PARAMETER ReinstallEdge
    Run RemoveEdge.ps1 -InstallEdge to bring Microsoft Edge back.

.PARAMETER RemoveFonts
    Remove the Language.Fonts capabilities that the apply run installed.

.PARAMETER DryRun
    Log what would happen without changing anything.
#>
[CmdletBinding()]
param(
    [string]$BackupDir,
    [switch]$ReinstallEdge,
    [switch]$RemoveFonts,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not $BackupDir) {
    $BackupDir = Get-ChildItem 'C:\Windows\MoonOS\backups' -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $BackupDir -or -not (Test-Path (Join-Path $BackupDir 'state.json'))) {
    throw "No backup with a state.json found. Pass -BackupDir."
}
$logFile = Join-Path $BackupDir 'revert.log'
function Log([string]$m, [string]$lvl = 'INFO') {
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $lvl, $m
    if ($lvl -eq 'WARN') { Write-Host $line -ForegroundColor Yellow } elseif ($lvl -eq 'DRY') { Write-Host $line -ForegroundColor DarkGray } else { Write-Host $line }
    if (-not $DryRun) { Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8 }
}
$state = Get-Content (Join-Path $BackupDir 'state.json') -Raw | ConvertFrom-Json
Log "Reverting from $BackupDir (applied $($state.Applied))"

# Default user hive, so HKCU changes written there are undone too
$hiveName = 'LtscDefault'
$hiveLoaded = $false
if ($state.DefaultUserHive -and -not $DryRun -and (Test-Path 'C:\Users\Default\NTUSER.DAT')) {
    & reg.exe load "HKU\$hiveName" 'C:\Users\Default\NTUSER.DAT' 2>&1 | Out-Null
    $hiveLoaded = Test-Path "Registry::HKEY_USERS\$hiveName"
}

# 1. Delete values and keys that did not exist before, then replay exports (so pre-existing values return)
Log '--- Registry: removing added values and keys'
foreach ($v in $state.AddedValues) {
    $p = "Registry::$($v.Key)"
    if ($DryRun) { Log "DEL $($v.Key) :: $($v.Name)" 'DRY'; continue }
    if (Test-Path -LiteralPath $p) { Remove-ItemProperty -LiteralPath $p -Name $v.Name -Force -ErrorAction SilentlyContinue }
}
foreach ($k in ($state.AddedKeys | Sort-Object { $_.Length } -Descending)) {
    $p = "Registry::$k"
    if ($DryRun) { Log "DELKEY $k" 'DRY'; continue }
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue }
}
Log '--- Registry: replaying exports'
foreach ($e in $state.ExportedKeys) {
    $f = Join-Path (Join-Path $BackupDir 'registry') $e.File
    if (-not (Test-Path $f)) { continue }
    if ($DryRun) { Log "IMPORT $($e.Key) <- $($e.File)" 'DRY'; continue }
    & reg.exe import "$f" 2>&1 | Out-Null
    Log "IMPORT $($e.Key)"
}
# The -OLD renames from the power script
if (-not $DryRun) {
    foreach ($k in (Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum' -Recurse -ErrorAction SilentlyContinue)) {
        foreach ($n in ($k.GetValueNames() | Where-Object { $_ -like '*-OLD' })) {
            $orig = $n -replace '-OLD$', ''
            try {
                $val = $k.GetValue($n)
                Set-ItemProperty -Path $k.PSPath -Name $orig -Value $val -Force -ErrorAction SilentlyContinue
                Remove-ItemProperty -Path $k.PSPath -Name $n -Force -ErrorAction SilentlyContinue
            } catch { }
        }
    }
    Log 'Device power values restored from *-OLD'
}

# 2. Services
Log '--- Services'
foreach ($p in $state.Services.PSObject.Properties) {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($p.Name)"
    if ($DryRun) { Log "SVC $($p.Name) -> $($p.Value)" 'DRY'; continue }
    if ((Test-Path $key) -and $null -ne $p.Value) { Set-ItemProperty -Path $key -Name Start -Value ([int]$p.Value) -Type DWord -Force; Log "SVC $($p.Name) -> $($p.Value)" }
}
foreach ($svc in $state.DeletedServices) {
    $f = Join-Path $BackupDir "deleted-service-$svc.reg"
    if (Test-Path $f) {
        if ($DryRun) { Log "RECREATE service $svc from export" 'DRY' } else { & reg.exe import "$f" 2>&1 | Out-Null; Log "RECREATE service $svc (effective after reboot)" }
    }
}
if (-not $DryRun) {
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' | ForEach-Object { Remove-ItemProperty -Path "Registry::$_" -Name 'SvcHostSplitDisable' -Force -ErrorAction SilentlyContinue }
    Log 'SvcHostSplitDisable removed from all services'
}

# 3. Scheduled tasks
Log '--- Scheduled tasks'
foreach ($p in $state.Tasks.PSObject.Properties) {
    $dir = Split-Path $p.Name -Parent; $leaf = Split-Path $p.Name -Leaf
    $t = Get-ScheduledTask -TaskPath "$dir\" -TaskName $leaf -ErrorAction SilentlyContinue
    if (-not $t) { continue }
    if ($DryRun) { Log "TASK $($p.Name) -> $($p.Value)" 'DRY'; continue }
    if ($p.Value -eq 'Disabled') { $t | Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null } else { $t | Enable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null }
    Log "TASK $($p.Name) -> $($p.Value)"
}
if (Get-ScheduledTask -TaskName 'MoonOS NCSI Listener' -ErrorAction SilentlyContinue) {
    if ($DryRun) { Log 'Would remove NCSI listener task' 'DRY' }
    else {
        Stop-ScheduledTask -TaskName 'MoonOS NCSI Listener' -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName 'MoonOS NCSI Listener' -Confirm:$false -ErrorAction SilentlyContinue
        Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -like '*ncsi-listener.ps1*' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Remove-Item 'C:\Windows\MoonOS\ncsi' -Recurse -Force -ErrorAction SilentlyContinue
        Log 'NCSI listener task removed'
    }
}

# 4. Power scheme
if ($state.PowerScheme) {
    if ($DryRun) { Log "POWER restore $($state.PowerScheme), delete Atlas scheme" 'DRY' }
    else {
        powercfg /setactive $state.PowerScheme 2>&1 | Out-Null
        powercfg /delete 11111111-1111-1111-1111-111111111111 2>&1 | Out-Null
        Log "POWER restored $($state.PowerScheme)"
    }
}
if (-not $DryRun -and ($state.Parameters.PSObject.Properties.Name -notcontains 'KeepHibernation')) {
    powercfg /h on 2>&1 | Out-Null
    Log 'Hibernation re-enabled'
}

# 5. Network
Log '--- Network'
foreach ($b in $state.Bindings) {
    $name, $comp = $b -split '\|', 2
    if ($DryRun) { Log "BIND enable $name $comp" 'DRY'; continue }
    Enable-NetAdapterBinding -Name $name -ComponentID $comp -ErrorAction SilentlyContinue
}
foreach ($r in $state.FirewallRules) {
    if ($DryRun) { continue }
    Enable-NetFirewallRule -Name $r -ErrorAction SilentlyContinue
}
if (-not $DryRun) {
    Log "Adapter bindings and $($state.FirewallRules.Count) firewall rules re-enabled"
    netsh interface teredo set state default 2>&1 | Out-Null
    netsh advfirewall firewall set rule group="Remote Assistance" new enable=yes 2>&1 | Out-Null
    w32tm /config /syncfromflags:domhier /update 2>&1 | Out-Null
    w32tm /config /manualpeerlist:"time.windows.com,0x9" /syncfromflags:manual /update 2>&1 | Out-Null
    Log 'Teredo, Remote Assistance rules, and time source reset to defaults'
    Get-NetConnectionProfile -ErrorAction SilentlyContinue | Set-NetConnectionProfile -NetworkCategory Private -ErrorAction SilentlyContinue
}

# 6. PnP devices
foreach ($id in $state.PnpDevices) {
    if ($DryRun) { Log "PNP enable $id" 'DRY'; continue }
    Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue
}
if ($state.PnpDevices.Count) { Log "PnP devices re-enabled: $($state.PnpDevices.Count)" }

# 7. Defender, fonts, Edge, misc
if (-not $DryRun) {
    try { Set-MpPreference -MAPSReporting 2 -SubmitSamplesConsent 1 -DisableBlockAtFirstSeen $false -ErrorAction Stop; Log 'Defender cloud protection restored' } catch { Log "Set-MpPreference: $($_.Exception.Message) (Tamper Protection on?)" 'WARN' }
    fsutil behavior set disablelastaccess 2 2>&1 | Out-Null
    fsutil 8dot3name set 2 2>&1 | Out-Null
    bcdedit /set bootmenupolicy standard 2>&1 | Out-Null
    bcdedit /timeout 30 2>&1 | Out-Null
    DISM.exe /Online /Set-ReservedStorageState /State:Enabled /NoRestart 2>&1 | Out-Null
    foreach ($l in 'Microsoft-Windows-SleepStudy/Diagnostic', 'Microsoft-Windows-Kernel-Processor-Power/Diagnostic', 'Microsoft-Windows-UserModePowerService/Diagnostic') { wevtutil.exe set-log "$l" /e:true 2>&1 | Out-Null }
    Get-ChildItem ([Environment]::GetFolderPath('SendTo')) -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Attributes = $_.Attributes -band -bnot [IO.FileAttributes]::Hidden }
    Log 'NTFS, boot menu, reserved storage, event logs, and Send To restored'
}
if ($RemoveFonts) {
    foreach ($c in $state.FontsInstalled) {
        if ($DryRun) { Log "FONT remove $c" 'DRY'; continue }
        try { Remove-WindowsCapability -Online -Name $c -ErrorAction Stop | Out-Null; Log "FONT removed $c" } catch { }
    }
    foreach ($f in $state.FontFiles) {
        if ($DryRun) { Log "FONT file remove $f" 'DRY'; continue }
        Remove-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts' -Name "$([IO.Path]::GetFileNameWithoutExtension($f)) (TrueType)" -ErrorAction SilentlyContinue
        # A font that is loaded cannot be deleted. It is unregistered above, so it is gone after a restart and the file can be deleted then.
        try { Remove-Item -LiteralPath (Join-Path $env:SystemRoot "Fonts\$f") -Force -ErrorAction Stop; Log "FONT file removed $f" }
        catch { Log "FONT file $f is in use; unregistered, delete it from C:\Windows\Fonts after a restart" 'WARN' }
    }
}
if ($ReinstallEdge) {
    $remover = Join-Path $root 'RemoveEdge.ps1'
    if ($DryRun) { Log 'Would run RemoveEdge.ps1 -InstallEdge -NonInteractive' 'DRY' }
    elseif (Test-Path $remover) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $remover -InstallEdge -NonInteractive 2>&1 | ForEach-Object { Log "     $_" } }
}

if ($hiveLoaded) { [GC]::Collect(); [GC]::WaitForPendingFinalizers(); & reg.exe unload "HKU\$hiveName" 2>&1 | Out-Null }
if (-not $DryRun) {
    Unregister-ScheduledTask -TaskName 'MoonOS late app cleanup' -Confirm:$false -ErrorAction SilentlyContinue
    # reg.exe, not Remove-Item: on the reference PC Remove-Item failed on this key with "Requested registry access
    # is not allowed" even elevated, and the old -ErrorAction SilentlyContinue would have hidden that.
    & reg.exe delete 'HKLM\SOFTWARE\MoonOS' /f 2>&1 | Out-Null
    if (Test-Path 'HKLM:\SOFTWARE\MoonOS') { Log 'The marker key HKLM\SOFTWARE\MoonOS could not be deleted; remove it by hand' 'WARN' }
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue; Start-Sleep 1; Start-Process explorer.exe
}
Log 'Revert complete. Reboot to finish (service and boot changes).' 'WARN'
