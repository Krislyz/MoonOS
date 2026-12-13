#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Applies the MoonOS settings to Windows 11 (build 26100 and later) as plain, reversible changes.
    No component removal. The MoonOS playbook runs this through RUN.ps1; it also works on its own.

.DESCRIPTION
    Every change is transcribed from the AtlasOS 0.5.0 playbook source (src/playbook/Configuration
    and src/playbook/Executables) and cited in MANIFEST.md. Everything the script touches is exported
    first into a backup folder that Revert-MoonOS.ps1 can replay.

    Sections (in run order):
      1. Preflight and backup
      2. Telemetry and diagnostic data (policies, services, tasks, autologger)
      3. Privacy (advertising, activity, cloud sync, speech, input, search, app permissions)
      4. Outbound channel closure (Delivery Optimization, manual updates, WER removal, NTP,
         NCSI local probe, device metadata, font providers, storage health, maps, clipboard,
         app URI handlers, Teredo)
      5. Defender local-only (cloud protection, sample submission, SmartScreen, phishing protection)
      6. Performance (MMCSS, priority separation, FTH, NTFS, background apps, sleep study, maintenance)
      7. Network hardening (Public profile, SMB bindings, NetBIOS, anonymous access, remote assistance)
      8. Isolation-reducing tweaks (svchost split, UCPD, UAC secure desktop, PnP devices, crash dumps)
      9. Power (Atlas power scheme, adapter and device power saving, hibernation, fast startup)
     10. Quality of life (Explorer, taskbar, shell, context menus, Start, ease of access)
     11. Optional: Edge removal, font preinstall, Store install, Core Isolation off

.PARAMETER NtpServer
    Space separated NTP peer list. Default is time.cloudflare.com.

.PARAMETER NcsiMode
    Listener: point the connectivity probe at a loopback listener that checks Quad9 and Mullvad.
    Passive: disable active probing entirely. Default: leave Microsoft's probe alone.

.PARAMETER SkipPowerScheme
    Do not create the Atlas power scheme or disable device power saving. Keeps Balanced.

.PARAMETER SkipIsolationTweaks
    Do not disable service host splitting, UCPD, UAC secure desktop, PnP devices, or crash dumps.

.PARAMETER SkipQol
    Do not apply the Explorer, taskbar, shell, and context menu tweaks.

.PARAMETER KeepEdge
    Do not remove Edge. Its promotions, shopping, Copilot, telemetry and background running are turned off
    by policy instead.

.PARAMETER RemoveWebView
    Remove the WebView2 runtime together with Edge. Apps built on WebView2 stop working until it is
    installed again. Ignored with -KeepEdge.

.PARAMETER WebViewAudioFix
    Make WebView2 apps play their sound from the runtime's main process, so that streaming or recording the
    app's window (Discord, OBS) picks it up. Runs the runtime's audio code outside its sandbox. No effect when
    WebView2 is removed.

.PARAMETER KeepWerService
    Disable Windows Error Reporting but do not delete the service registration.

.PARAMETER SkipFonts
    Do not preinstall the Language.Fonts optional capabilities.

.PARAMETER InstallStore
    Run wsreset -i to bring the Microsoft Store and App Installer onto LTSC.

.PARAMETER DisableCoreIsolation
    Turn off VBS, HVCI, kernel shadow stacks, Credential Guard, and LSA protection. Off by default.

.PARAMETER KeepHibernation
    Leave hibernation enabled. Fast Startup is disabled either way.

.PARAMETER NoDriverUpdates
    Exclude drivers from Windows Update and stop driver searching on Windows Update.

.PARAMETER BackupRoot
    Where backups go. Default C:\Windows\MoonOS\backups.

.PARAMETER DryRun
    Log every change without applying anything. No backup is written.

.EXAMPLE
    .\Apply-MoonOS.ps1 -NtpServer "192.168.1.1" -NcsiMode Listener -NoDriverUpdates

.NOTES
    Run with Tamper Protection OFF, then turn it back on afterwards. Tamper Protection blocks the
    cloud protection and sample submission changes in section 5.
    Reboot after the script.
#>
[CmdletBinding()]
param(
    [string]$NtpServer = 'time.cloudflare.com',
    [ValidateSet('Listener', 'Passive', 'Default')]
    [string]$NcsiMode = 'Default',
    [int]$NcsiPort = 80,
    [switch]$SkipPowerScheme,
    [switch]$SkipIsolationTweaks,
    [switch]$SkipQol,
    [switch]$KeepEdge,
    [switch]$RemoveWebView,
    [switch]$WebViewAudioFix,
    [switch]$KeepWerService,
    [switch]$SkipFonts,
    [switch]$InstallStore,
    [switch]$DisableCoreIsolation,
    [switch]$KeepHibernation,
    [switch]$NoDriverUpdates,
    [string]$BackupRoot = 'C:\Windows\MoonOS\backups',
    [switch]$NoExplorerRestart,
    [switch]$DryRun
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# ============================================================================================
# Infrastructure: logging, backup, registry helpers
# ============================================================================================

$script:Root       = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:Stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
$script:BackupDir  = Join-Path $BackupRoot $Stamp
$script:RegDir     = Join-Path $BackupDir 'registry'
$script:LogFile    = Join-Path $BackupDir 'apply.log'
$script:State      = [ordered]@{
    Version        = '1.0.0'
    Applied        = (Get-Date).ToString('o')
    Parameters     = @{}
    ExportedKeys   = @()          # reg export files, replayed on revert
    AddedValues    = @()          # values that did not exist before, deleted on revert
    AddedKeys      = @()          # keys that did not exist before, deleted on revert
    Services       = @{}          # name -> original Start
    DeletedServices= @()          # service names whose keys were exported then deleted
    Tasks          = @{}          # path -> original State
    PowerScheme    = $null        # original active scheme GUID
    Bindings       = @()          # adapter bindings disabled: name|componentId
    PnpDevices     = @()          # instance ids disabled
    FirewallRules  = @()          # rule names disabled
    NcsiMode       = $NcsiMode
    EdgeRemoved    = $false
    FontsInstalled = @()          # font capabilities added through Windows Update
    FontFiles      = @()          # font files copied into C:\Windows\Fonts from Microsoft's font packs
    AppsRemoved   = @()          # preinstalled apps removed; reinstall from the Microsoft Store
    DefaultUserHive= $false
}
foreach ($k in $PSBoundParameters.Keys) { $State.Parameters[$k] = "$($PSBoundParameters[$k])" }

$script:DefaultHiveName = 'LtscDefault'
$script:DefaultHiveLoaded = $false
$script:TiPending = @()         # writes refused to an administrator; TI.ps1 applies them as TrustedInstaller

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'DRY'   { Write-Host $line -ForegroundColor DarkGray }
        'HEAD'  { Write-Host ''; Write-Host $line -ForegroundColor Cyan }
        default { Write-Host $line }
    }
    if (-not $DryRun) { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 }
}

# The number is the stage for the status lines in MoonOS's custom.yml (see STAGE.ps1); it does nothing elsewhere.
function Set-Stage { param([int]$n) if ($env:MOONOS_STAGE) { Add-Content -LiteralPath $env:MOONOS_STAGE -Value $n -ErrorAction SilentlyContinue } }
function Section { param([string]$Title, [int]$Stage) Write-Log ('=' * 8 + ' ' + $Title) 'HEAD'; if ($Stage) { Set-Stage $Stage } }

function Convert-RegPath {
    # Accepts 'HKLM\...', 'HKCU\...', 'HKCR\...', 'HKU\...' and returns @{ Provider='HKLM:\...'; Native='HKEY_LOCAL_MACHINE\...' }
    param([string]$Path)
    $map = @{
        'HKLM' = @('HKLM:', 'HKEY_LOCAL_MACHINE')
        'HKCU' = @('HKCU:', 'HKEY_CURRENT_USER')
        'HKCR' = @('HKLM:\SOFTWARE\Classes', 'HKEY_LOCAL_MACHINE\SOFTWARE\Classes')
        'HKU'  = @('Registry::HKEY_USERS', 'HKEY_USERS')
    }
    $hive, $rest = $Path -split '\\', 2
    if (-not $map.ContainsKey($hive)) { throw "Unknown hive in path: $Path" }
    $prov, $nat = $map[$hive]
    if ($hive -eq 'HKCR') {
        return @{ Provider = "$prov\$rest"; Native = "$nat\$rest"; IsUser = $false }
    }
    return @{ Provider = "$prov\$rest"; Native = "$nat\$rest"; IsUser = ($hive -eq 'HKCU') }
}

function Backup-RegKey {
    # Exports the nearest existing ancestor of a key once. Returns nothing.
    param([string]$NativePath)
    $probe = $NativePath
    while ($probe -and -not (Test-Path -LiteralPath ("Registry::$probe"))) {
        $probe = Split-Path $probe -Parent
    }
    if (-not $probe) { return }
    if ($State.ExportedKeys | Where-Object { $_.Key -eq $probe }) { return }
    if ($DryRun) { return }
    $file = Join-Path $RegDir ('{0:D4}.reg' -f ($State.ExportedKeys.Count + 1))
    & reg.exe export "$probe" "$file" /y 2>&1 | Out-Null
    if (Test-Path -LiteralPath $file) {
        $State.ExportedKeys += @{ Key = $probe; File = (Split-Path $file -Leaf) }
    }
}

function Set-Reg {
    <#
      Writes a registry value, recording what was there first.
      Type: DWord, QWord, String, ExpandString, Binary, MultiString, None
      HKCU paths are written to the current user AND to the Default user hive when loaded.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name,
        [Parameter(Mandatory)][AllowNull()]$Value,
        [ValidateSet('DWord', 'QWord', 'String', 'ExpandString', 'Binary', 'MultiString', 'None')]
        [string]$Type = 'DWord',
        [string]$Source = ''
    )
    $targets = @()
    $p = Convert-RegPath $Path
    $targets += $p
    if ($p.IsUser -and $DefaultHiveLoaded) {
        $rest = ($Path -split '\\', 2)[1]
        $targets += @{ Provider = "Registry::HKEY_USERS\$DefaultHiveName\$rest"; Native = "HKEY_USERS\$DefaultHiveName\$rest"; IsUser = $true }
    }
    # The provider names the default value '(default)'; Atlas ymls write it as an empty name
    $regName = if ($Name -eq '') { '(default)' } else { $Name }
    foreach ($t in $targets) {
        $display = if ($Name -eq '') { '(Default)' } else { $Name }
        if ($DryRun) { Write-Log "SET  $($t.Native) :: $display = $Value ($Type)  <$Source>" 'DRY'; continue }
        Backup-RegKey $t.Native
        $keyExisted = Test-Path -LiteralPath $t.Provider
        $existing = $null
        try { $existing = Get-ItemProperty -LiteralPath $t.Provider -Name $regName -ErrorAction Stop } catch { }
        if ($null -eq $existing) { $State.AddedValues += @{ Key = $t.Native; Name = $regName } }
        try {
            if (-not $keyExisted) {
                New-Item -Path $t.Provider -Force -ErrorAction Stop | Out-Null
                $State.AddedKeys += $t.Native
            }
            if ($Type -eq 'None') {
                # REG_NONE with empty data, as Atlas uses for MSTakeNoAction markers
                if ($Name -eq '') { & reg.exe add "$($t.Native)" /ve /t REG_NONE /d "" /f 2>&1 | Out-Null }
                else { & reg.exe add "$($t.Native)" /v "$Name" /t REG_NONE /d "" /f 2>&1 | Out-Null }
            } elseif ($Type -eq 'Binary') {
                $bytes = [byte[]]@()
                for ($i = 0; $i -lt $Value.Length; $i += 2) { $bytes += [Convert]::ToByte($Value.Substring($i, 2), 16) }
                New-ItemProperty -LiteralPath $t.Provider -Name $regName -Value $bytes -PropertyType Binary -Force -ErrorAction Stop | Out-Null
            } else {
                New-ItemProperty -LiteralPath $t.Provider -Name $regName -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
            }
            Write-Log "SET  $($t.Native) :: $display = $Value  <$Source>"
        } catch {
            # Some keys belong to TrustedInstaller and refuse even an administrator. Those writes are queued and
            # applied by TI.ps1, which the playbook runs as TrustedInstaller right after this script.
            if ($_.Exception -is [Security.SecurityException] -or $_.Exception -is [UnauthorizedAccessException]) {
                $script:TiPending += @{ Key = $t.Native; Name = $Name; Value = $Value; Type = $Type }
                Write-Log "DEFER $($t.Native) :: $display = $Value  (needs TrustedInstaller; queued for TI.ps1)  <$Source>"
            } else { Write-Log "FAIL $($t.Native) :: $display : $($_.Exception.Message)" 'ERROR' }
        }
    }
}

function Remove-RegValue {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name, [string]$Source = '')
    $targets = @()
    $p = Convert-RegPath $Path
    $targets += $p
    if ($p.IsUser -and $DefaultHiveLoaded) {
        $rest = ($Path -split '\\', 2)[1]
        $targets += @{ Provider = "Registry::HKEY_USERS\$DefaultHiveName\$rest"; Native = "HKEY_USERS\$DefaultHiveName\$rest" }
    }
    foreach ($t in $targets) {
        if ($DryRun) { Write-Log "DEL  $($t.Native) :: $Name  <$Source>" 'DRY'; continue }
        if (-not (Test-Path -LiteralPath $t.Provider)) { continue }
        Backup-RegKey $t.Native
        try {
            Remove-ItemProperty -LiteralPath $t.Provider -Name $Name -Force -ErrorAction Stop
            Write-Log "DEL  $($t.Native) :: $Name  <$Source>"
        } catch { }
    }
}

function Remove-RegKey {
    param([Parameter(Mandatory)][string]$Path, [string]$Source = '')
    $p = Convert-RegPath $Path
    if ($DryRun) { Write-Log "DELKEY $($p.Native)  <$Source>" 'DRY'; return }
    if (-not (Test-Path -LiteralPath $p.Provider)) { return }
    Backup-RegKey $p.Native
    try {
        Remove-Item -LiteralPath $p.Provider -Recurse -Force -ErrorAction Stop
        Write-Log "DELKEY $($p.Native)  <$Source>"
    } catch { Write-Log "FAIL DELKEY $($p.Native): $($_.Exception.Message)" 'ERROR' }
}

function New-RegKey {
    param([Parameter(Mandatory)][string]$Path, [string]$Source = '')
    $p = Convert-RegPath $Path
    if ($DryRun) { Write-Log "NEWKEY $($p.Native)  <$Source>" 'DRY'; return }
    if (Test-Path -LiteralPath $p.Provider) { return }
    Backup-RegKey $p.Native
    New-Item -Path $p.Provider -Force | Out-Null
    $State.AddedKeys += $p.Native
    Write-Log "NEWKEY $($p.Native)  <$Source>"
}

function Set-Svc {
    # Start: 2 auto, 3 manual, 4 disabled. Written to the registry like Atlas's setSvc.cmd, so it works for drivers too.
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$Start, [switch]$Stop, [string]$Source = '')
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if (-not (Test-Path -LiteralPath $key)) { Write-Log "SVC  $Name not present, skipping" 'WARN'; return }
    $orig = (Get-Item -LiteralPath $key).GetValue('Start')
    if ($DryRun) { Write-Log "SVC  $Name Start $orig -> $Start  <$Source>" 'DRY'; return }
    if (-not $State.Services.ContainsKey($Name)) { $State.Services[$Name] = $orig }
    try { Set-ItemProperty -LiteralPath $key -Name Start -Value $Start -Type DWord -Force -ErrorAction Stop }
    catch {
        $script:TiPending += @{ Key = "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\$Name"; Name = 'Start'; Value = $Start; Type = 'DWord' }
        if ($Stop) { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
        Write-Log "DEFER SVC $Name Start $orig -> $Start  (needs TrustedInstaller; queued for TI.ps1)  <$Source>"
        return
    }
    if ($Stop) { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
    Write-Log "SVC  $Name Start $orig -> $Start  <$Source>"
}

function Disable-Task {
    param([Parameter(Mandatory)][string]$Path, [string]$Source = '')
    $dir = Split-Path $Path -Parent; $leaf = Split-Path $Path -Leaf
    $t = Get-ScheduledTask -TaskPath "$dir\" -TaskName $leaf -ErrorAction SilentlyContinue
    if (-not $t) { return }
    if ($DryRun) { Write-Log "TASK $Path -> Disabled  <$Source>" 'DRY'; return }
    if (-not $State.Tasks.ContainsKey($Path)) { $State.Tasks[$Path] = "$($t.State)" }
    $t | Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null
    Write-Log "TASK $Path -> Disabled  <$Source>"
}

function Enable-Task {
    param([Parameter(Mandatory)][string]$Path, [string]$Source = '')
    $dir = Split-Path $Path -Parent; $leaf = Split-Path $Path -Leaf
    $t = Get-ScheduledTask -TaskPath "$dir\" -TaskName $leaf -ErrorAction SilentlyContinue
    if (-not $t) { return }
    if ($DryRun) { Write-Log "TASK $Path -> Enabled  <$Source>" 'DRY'; return }
    if (-not $State.Tasks.ContainsKey($Path)) { $State.Tasks[$Path] = "$($t.State)" }
    $t | Enable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null
    Write-Log "TASK $Path -> Enabled  <$Source>"
}

function Invoke-Native {
    param([Parameter(Mandatory)][string]$Exe, [string]$Args = '', [string]$Source = '')
    if ($DryRun) { Write-Log "RUN  $Exe $Args  <$Source>" 'DRY'; return }
    Write-Log "RUN  $Exe $Args  <$Source>"
    $out = & cmd.exe /c "`"$Exe`" $Args 2>&1"
    if ($out) { $out | ForEach-Object { Write-Log "     $_" } }
}

function Save-State {
    if ($DryRun) { return }
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $BackupDir 'state.json') -Encoding UTF8
}

# ============================================================================================
# 1. Preflight and backup
# ============================================================================================
if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $RegDir | Out-Null }
Section 'Preflight' 1

if (-not $DryRun) {
    Write-Log "Backup folder: $BackupDir"
} else {
    Write-Log 'DRY RUN: nothing will be changed and no backup will be written' 'WARN'
}

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$build = [int]$cv.CurrentBuild
$edition = $cv.EditionID
Write-Log "Edition: $edition   Build: $build   DisplayVersion: $($cv.DisplayVersion)"
if ($edition -notmatch 'Enterprise') {
    Write-Log "This set is written for the Enterprise editions (IoT Enterprise, LTSC or not). On $edition the diagnostic data level cannot reach zero by policy; the service and task changes still apply." 'WARN'
}
if ($build -lt 26100) {
    Write-Log "Build $build is older than 26100 (LTSC 2024). Some paths may not exist. Continuing." 'WARN'
}

$tamper = (Get-MpComputerStatus -ErrorAction SilentlyContinue).IsTamperProtected
if ($tamper) {
    Write-Log 'Tamper Protection is ON. The Defender cloud protection and sample submission changes will be blocked. Turn it off, run again, then turn it back on.' 'WARN'
}

# Load the Default user hive so HKCU tweaks also apply to accounts created later (Atlas: AME_UserHive_Default)
$defaultNtuser = 'C:\Users\Default\NTUSER.DAT'
if (-not $DryRun -and (Test-Path $defaultNtuser)) {
    & reg.exe load "HKU\$DefaultHiveName" $defaultNtuser 2>&1 | Out-Null
    if (Test-Path "Registry::HKEY_USERS\$DefaultHiveName") {
        $script:DefaultHiveLoaded = $true
        $State.DefaultUserHive = $true
        Write-Log 'Default user hive loaded; HKCU tweaks will also be written there.'
    }
}

# ============================================================================================
# 2. Telemetry and diagnostic data
# ============================================================================================
Section 'Telemetry and diagnostic data' 2
$S = 'tweaks/privacy/telemetry/disallow-data-collection.yml'
Set-Svc 'DiagTrack' 4 -Stop -Source 'atlas/services.yml'
# Inventory and Compatibility Appraisal service. Atlas removes the appraiser component outright; on LTSC the service
# stays registered and Automatic, so disable it here. It feeds the same compatibility telemetry as CompatTelRunner.
Set-Svc 'InventorySvc' 4 -Stop -Source 'atlas/components.yml (appraiser removal)'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics\DiagTrack' 'ShowedToastAtLevel' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection' 'AllowTelemetry' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection' 'MaxTelemetryAllowed' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Policies\DataCollection' 'AllowTelemetry' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics\DiagTrack\EventTranscriptKey' 'EnableEventTranscript' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics\DiagTrack\EventTranscriptKey' 'MiniTraceSlotEnabled' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowDeviceNameInTelemetry' 0 -Source $S
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\WMI\Autologger\Diagtrack-Listener' 'Start' 0 -Source $S
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\WMI\Autologger\AutoLogger-Diagtrack-Listener' 'Start' 0 -Source $S
if (-not $DryRun) {
    Remove-Item "$env:ProgramData\Microsoft\Diagnosis\ETLLogs\AutoLogger\DiagTrack*" -Force -ErrorAction SilentlyContinue
    Remove-Item "$env:ProgramData\Microsoft\Diagnosis\ETLLogs\ShutdownLogger\DiagTrack*" -Force -ErrorAction SilentlyContinue
}
# Windows 11 additionally exposes the level through Settings; pin the UI to zero as well
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'DisableOneSettingsDownloads' 1 -Source 'Microsoft manage-connections, Diagnostic data'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'LimitDiagnosticLogCollection' 1 -Source 'Microsoft configure-windows-diagnostic-data'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'LimitDumpCollection' 1 -Source 'Microsoft configure-windows-diagnostic-data'

$S = 'tweaks/privacy/telemetry/disable-diagnostic-tracing.yml'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Diagnostics\Performance' 'DisableDiagnosticTracing' 1 -Source $S

$S = 'tweaks/privacy/telemetry/disable-ceip.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\AppV\CEIP' 'CEIPEnable' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 0 -Source $S

$S = 'tweaks/privacy/telemetry/disable-activation-telemetry.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\CurrentVersion\Software Protection Platform' 'NoGenTicket' 1 -Source $S

$S = 'tweaks/privacy/telemetry/disable-input-telemetry.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\TabletPC' 'PreventHandwritingDataSharing' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\HandwritingErrorReports' 'PreventHandwritingErrorReports' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Input\Settings' 'InsightsEnabled' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Input\TIPC' 'Enabled' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Input\TIPC' 'Enabled' 0 -Source $S
# Text suggestion bar and autocorrect on the physical keyboard (Settings > Time & language > Typing). Not telemetry,
# but the language model behind it is what typing insights feed, and the popup is unwanted on a gaming desktop.
Set-Reg 'HKCU\SOFTWARE\Microsoft\Input\Settings' 'EnableHwkbTextPrediction' 0 -Source 'user preference'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Input\Settings' 'EnableHwkbAutocorrection' 0 -Source 'user preference'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Input\Settings' 'MultilingualEnabled' 0 -Source 'user preference'
Set-Reg 'HKCU\SOFTWARE\Microsoft\TabletTip\1.7' 'EnableTextPrediction' 0 -Source 'user preference'
Set-Reg 'HKCU\SOFTWARE\Microsoft\TabletTip\1.7' 'EnableAutocorrection' 0 -Source 'user preference'
Set-Reg 'HKCU\SOFTWARE\Microsoft\TabletTip\1.7' 'EnableSpellchecking' 0 -Source 'user preference'

$S = 'tweaks/privacy/disable-pca.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'AITEnable' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'AllowTelemetry' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'DisableEngine' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'DisableInventory' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'DisablePCA' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'DisableUAR' 1 -Source $S
Set-Svc 'PcaSvc' 4 -Stop -Source 'atlas/services.yml'

$S = 'tweaks/privacy/disable-perf-track.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WDI\{9c5a40da-b965-4fc3-8781-88dd50a6299d}' 'ScenarioExecutionEnabled' 0 -Source $S

$S = 'tweaks/privacy/disable-experimentation.yml'
Set-Reg 'HKLM\SOFTWARE\Microsoft\PolicyManager\default\System\AllowExperimentation' 'Value' 0 -Source $S

$S = 'tweaks/privacy/disable-device-monitoring.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\DeviceHealthAttestationService' 'EnableDeviceHealthAttestationService' 0 -Source $S

$S = 'tweaks/debloat/disable-scheduled-tasks.yml'
Disable-Task '\Microsoft\Windows\Application Experience\PcaPatchDbTask' -Source $S
Disable-Task '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser' -Source $S
Disable-Task '\Microsoft\Windows\Application Experience\StartupAppTask' -Source $S
Disable-Task '\Microsoft\Windows\AppxDeploymentClient\UCPD velocity' -Source $S
Disable-Task '\Microsoft\Windows\DiskDiagnostic\Microsoft-Windows-DiskDiagnosticDataCollector' -Source $S
Disable-Task '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator' -Source $S
Disable-Task '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip' -Source $S
Disable-Task '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataReporting' -Source $S
Remove-RegValue 'HKLM\SYSTEM\CurrentControlSet\Control\Ubpm' 'CriticalMaintenance_UsageDataReporting' -Source $S
# Present on LTSC because the telemetry components are not removed here; Atlas deletes these components outright
Disable-Task '\Microsoft\Windows\Device Information\Device' -Source 'Atlas-NoTelemetry.yaml (DeviceCensus-Schedule-ClientServer)'
Disable-Task '\Microsoft\Windows\Device Information\Device User' -Source 'Atlas-NoTelemetry.yaml (DeviceCensus-Schedule-ClientServer)'
Disable-Task '\Microsoft\Windows\Feedback\Siuf\DmClient' -Source 'Atlas-NoTelemetry.yaml (Feedback)'
Disable-Task '\Microsoft\Windows\Feedback\Siuf\DmClientOnScenarioDownload' -Source 'Atlas-NoTelemetry.yaml (Feedback)'
Disable-Task '\Microsoft\Windows\Autochk\Proxy' -Source 'Atlas-NoTelemetry.yaml (Application-Experience)'
Disable-Task '\Microsoft\Windows\NetTrace\GatherNetworkInfo' -Source 'Atlas-NoTelemetry.yaml (Telemetry)'
Disable-Task '\Microsoft\Windows\PI\Sqm-Tasks' -Source 'Atlas-NoTelemetry.yaml (Telemetry)'
Disable-Task '\Microsoft\Windows\Windows Error Reporting\QueueReporting' -Source 'tweaks/privacy/disable-win-error-reporting.yml'

$S = 'tweaks/qol/windows-update/disable-msrt-telemetry.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\MRT' 'DontReportInfectionInformation' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\RemovalTools\MpGears' 'HeartbeatTrackingIndex' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\RemovalTools\MpGears' 'SpyNetReportingLocation' @('') -Type MultiString -Source $S

$S = 'tweaks/qol/config-powershell.yml'
Invoke-Native 'setx' 'POWERSHELL_TELEMETRY_OPTOUT 1 /M' -Source $S
$S = 'tweaks/privacy/telemetry/disable-dotnet-cli-telemetry.yml'
Invoke-Native 'setx' 'DOTNET_CLI_TELEMETRY_OPTOUT 1 /M' -Source $S

$S = 'tweaks/privacy/apps/disable-nvidia-telemetry.yml'
Set-Reg 'HKCU\Software\NVIDIA Corporation\NVControlPanel2\Client' 'OptInOrOutPreference' 0 -Source $S
$S = 'tweaks/privacy/apps/disable-office-telemetry.yml'
Set-Reg 'HKCU\Software\Policies\Microsoft\office\16.0\common' 'sendcustomerdata' 0 -Source $S
Set-Reg 'HKCU\Software\Policies\Microsoft\office\common\clienttelemetry' 'sendtelemetry' 3 -Source $S
Set-Reg 'HKCU\Software\Policies\Microsoft\office\16.0\common' 'qmenable' 0 -Source $S

# ============================================================================================
# 3. Privacy
# ============================================================================================
Section 'Privacy' 3
$S = 'tweaks/privacy/advertising/disable-advertising-info.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0 -Source $S
Set-Reg 'HKLM\Software\Policies\Microsoft\Windows\AdvertisingInfo' 'DisabledByGroupPolicy' 1 -Source $S
$S = 'tweaks/privacy/advertising/disable-sync-provider-notifs.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowSyncProviderNotifications' 0 -Source $S

$S = 'tweaks/privacy/disable-activity-feed.yml + disallow-user-activity-upload.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableActivityFeed' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'UploadUserActivities' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0 -Source $S
$S = 'tweaks/privacy/disable-app-launch-tracking.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_TrackProgs' 0 -Source $S
$S = 'tweaks/privacy/disable-user-tracking.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoInstrumentation' 1 -Source $S
$S = 'tweaks/privacy/disable-lockscreen-camera.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Personalization' 'NoLockScreenCamera' 1 -Source $S
$S = 'tweaks/privacy/disable-online-speech-recognition.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0 -Source $S
$S = 'tweaks/privacy/disable-speech-auto-updates.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Speech' 'AllowSpeechModelUpdate' 0 -Source $S
$S = 'tweaks/privacy/disable-privacy-experience.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\OOBE' 'DisablePrivacyExperience' 1 -Source $S
$S = 'tweaks/privacy/disable-rsop-logging.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'RSoPLogging' 0 -Source $S
$S = 'tweaks/privacy/disable-tailored-experiences.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableTailoredExperiencesWithDiagnosticData' 1 -Source $S
$S = 'tweaks/privacy/disable-web-lang-list-access.yml'
Set-Reg 'HKCU\Control Panel\International\User Profile' 'HttpAcceptLanguageOptOut' 1 -Source $S

$S = 'tweaks/privacy/disallow-ms-accounts.yml'
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'NoConnectedUser' 1 -Source $S

$S = 'tweaks/privacy/config-app-permissions.yml'
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\appDiagnostics' 'Value' 'Deny' -Type String -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' 'Value' 'Deny' -Type String -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\userAccountInformation' 'Value' 'Deny' -Type String -Source $S

$S = 'tweaks/privacy/config-windows-media-player.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\WMDRM' 'DisableOnline' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\MediaPlayer\Preferences' 'AcceptedPrivacyStatement' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\MediaPlayer\Preferences' 'UsageTracking' 0 -Source $S

$S = 'tweaks/privacy/cloud/disable-setting-sync.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\SettingSync' 'DisableSettingSync' 2 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\SettingSync' 'DisableSettingSyncUserOverride' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\SettingSync' 'DisableSyncOnPaidNetwork' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\SettingSync' 'DisableWindowsSettingSync' 2 -Source $S
foreach ($g in 'Personalization', 'BrowserSettings', 'Credentials', 'Accessibility', 'Windows') {
    Set-Reg "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\SettingSync\Groups\$g" 'Enabled' 0 -Source $S
}
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\SettingSync' 'SyncPolicy' 5 -Source $S
$S = 'tweaks/privacy/cloud/disable-suggest-ways-to-finish-setup.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\UserProfileEngagement' 'ScoobeSystemSettingEnabled' 0 -Source $S
$S = 'tweaks/privacy/cloud/disallow-message-cloud-sync.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Messaging' 'AllowMessageSync' 0 -Source $S

$S = 'tweaks/privacy/search-settings.yml + Disable Web Search (default).cmd'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Search' 'BingSearchEnabled' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\SearchSettings' 'IsAADCloudSearchEnabled' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\SearchSettings' 'IsDeviceSearchHistoryEnabled' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\SearchSettings' 'IsMSACloudSearchEnabled' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\SearchSettings' 'SafeSearchMode' 0 -Source $S
Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\SearchSettings' 'IsDynamicSearchBoxEnabled' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'ConnectedSearchUseWeb' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'DisableWebSearch' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'AllowSearchToUseLocation' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'EnableDynamicContentInWSB' 0 -Source $S
Set-Reg 'HKCU\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Search' 'SearchboxTaskbarMode' 1 -Source $S

$S = 'Disable Location (default).cmd'
Set-Svc 'lfsvc' 4 -Stop -Source $S
Set-Svc 'MapsBroker' 4 -Stop -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\FindMyDevice' 'AllowFindMyDevice' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\FindMyDevice' 'LocationSyncEnabled' 0 -Source $S
Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' 'ShowGlobalPrompts' 0 -Source $S

$S = 'tweaks/debloat/config-content-delivery.yml + Disable Windows Spotlight (default).cmd'
foreach ($v in 'ContentDeliveryAllowed', 'FeatureManagementEnabled', 'SubscribedContentEnabled', 'RemediationRequired',
               'OemPreInstalledAppsEnabled', 'PreInstalledAppsEnabled', 'PreInstalledAppsEverEnabled', 'SilentInstalledAppsEnabled',
               'SubscribedContent-310093Enabled', 'SubscribedContent-338393Enabled', 'SubscribedContent-353694Enabled',
               'SubscribedContent-353696Enabled', 'SystemPaneSuggestionsEnabled', 'SubscribedContent-338387Enabled',
               'RotatingLockScreenOverlayEnabled', 'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled',
               'SoftLandingEnabled', 'RotatingLockScreenEnabled') {
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' $v 0 -Source $S
}
Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\SystemSettings\AccountNotifications' 'EnableAccountNotifications' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableCloudOptimizedContent' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableSoftLanding' 1 -Source 'tweaks/qol/disable-tips.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1 -Source 'Microsoft manage-connections, Windows Spotlight'
foreach ($v in 'DisableWindowsSpotlightFeatures', 'DisableWindowsSpotlightWindowsWelcomeExperience', 'DisableWindowsSpotlightOnActionCenter',
               'DisableWindowsSpotlightOnSettings', 'DisableThirdPartySuggestions') {
    Set-Reg 'HKCU\SOFTWARE\Policies\Microsoft\Windows\CloudContent' $v 1 -Source $S
}
Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel' '{2cc5ca98-6485-489a-920e-b3e88a6ccce3}' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Personalization' 'LockScreenOverlaysDisabled' 1 -Source 'tweaks/qol/appearance/atlas-theme.yml'

$S = 'tweaks/qol/disable-windows-feedback.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0 -Source $S
Remove-RegValue 'HKCU\SOFTWARE\Microsoft\Siuf\Rules' 'PeriodInNanoSeconds' -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection' 'DoNotShowFeedbackNotifications' 1 -Source $S

$S = 'tweaks/qol/disable-settings-tips.yml'
Set-Reg 'HKLM\SOFTWARE\Microsoft\PolicyManager\default\Settings\AllowOnlineTips' 'value' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'AllowOnlineTips' 0 -Source $S

$S = 'tweaks/privacy/disable-recall-snap.yml + tweaks/qol/taskbar/disable-copilot.yml (harmless on LTSC)'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1 -Source $S
Set-Reg 'HKCU\Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' 'EnableFeeds' 0 -Source 'Disable Widgets (default).cmd'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0 -Source 'Disable Widgets (default).cmd'

$S = 'tweaks/qol/windows-update/disable-insider.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ManagePreviewBuilds' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ManagePreviewBuildsPolicyValue' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\PreviewBuilds' 'AllowBuildPreview' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\PreviewBuilds' 'EnableConfigFlighting' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\PreviewBuilds' 'EnableExperimentation' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\WindowsSelfHost\UI\Visibility' 'HideInsiderPage' 1 -Source $S

# ============================================================================================
# 4. Outbound channel closure
# ============================================================================================
Section 'Outbound channel closure' 4

# Windows Update: notify only, no auto reboot, no feature updates past the installed version, no peering
$S = 'Disable Automatic Updates (default).cmd'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'AUOptions' 2 -Source $S
$S = 'tweaks/qol/windows-update/disable-auto-reboot.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'AUPowerManagement' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAutoRebootWithLoggedOnUsers' 1 -Source $S
$S = 'tweaks/qol/windows-update/disable-nagging.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAUAsDefaultShutdownOption' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'HideMCTLink' 1 -Source $S
$S = 'tweaks/qol/windows-update/disable-feature-updates.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'TargetReleaseVersion' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ProductVersion' 'Windows 11' -Type String -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'TargetReleaseVersionInfo' "$($cv.DisplayVersion)" -Type String -Source $S
$S = 'tweaks/qol/windows-update/disable-delivery-optimization.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0 -Source $S
# DoSvc stays Manual on purpose: MSIX and Store app installs (Claude Desktop updates included) stream through it and fail
# with 0x80070422 when it is disabled. DODownloadMode=0 above already stops all peer-to-peer traffic, which is the privacy part.
Set-Svc 'DoSvc' 3 -Source 'Microsoft manage-connections, Delivery Optimization (kept startable for MSIX installs)'
# A missing Parameters key makes DoSvc refuse to start (error 1058) even at Manual. Put it back if something removed it.
$doSvcParams = 'HKLM:\SYSTEM\CurrentControlSet\Services\DoSvc\Parameters'
if (-not $DryRun -and -not (Test-Path $doSvcParams)) {
    New-Item -Path $doSvcParams -Force | Out-Null
    Set-ItemProperty $doSvcParams -Name ServiceDll -Value '%SystemRoot%\System32\dosvc.dll' -Type ExpandString
    Set-ItemProperty $doSvcParams -Name ServiceDllUnloadOnStop -Value 1 -Type DWord
    Write-Log 'DoSvc Parameters key was missing and has been restored' 'WARN'
}
$S = 'tweaks/qol/disable-store-auto-updates.yml'
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsStore\WindowsUpdate' 'AutoDownload' 2 -Source $S
$S = 'Disable Store App Archiving (default).cmd'
Set-Reg 'HKLM\Software\Policies\Microsoft\Windows\Appx' 'AllowAutomaticAppArchiving' 0 -Source $S
if ($NoDriverUpdates) {
    $S = 'Disable Drivers from Windows Update.reg'
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ExcludeWUDriversInQualityUpdate' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\PolicyManager\current\device\Update' 'ExcludeWUDriversInQualityUpdate' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\PolicyManager\default\Update' 'ExcludeWUDriversInQualityUpdate' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\PolicyManager\default\Update\ExcludeWUDriversInQualityUpdate' 'value' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'ExcludeWUDriversInQualityUpdate' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'SearchOrderConfig' 0 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'DontSearchWindowsUpdate' 1 -Source $S
}

# Windows Error Reporting: policies, service, optional deletion (matches the observed Atlas result, where the
# NoTelemetry package removed the Feedback-Service component that hosts wersvc.dll)
$S = 'tweaks/privacy/disable-win-error-reporting.yml'
Set-Reg 'HKCU\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'Disabled' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\PCHealth\ErrorReporting' 'DoReport' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'Disabled' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'DontShowUI' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\PCHealth\ErrorReporting' 'ShowUI' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'LoggingDisabled' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'DontSendAdditionalData' 1 -Source $S
Set-Reg 'HKLM\Software\Microsoft\Windows\CurrentVersion\Component Based Servicing' 'DisableWerReporting' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Settings' 'DisableSendGenericDriverNotFoundToWER' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Settings' 'DisableSendRequestAdditionalSoftwareToWER' 1 -Source $S
Set-Svc 'WerSvc' 4 -Stop -Source 'atlas/services.yml'
Set-Svc 'wercplsupport' 4 -Stop -Source 'atlas/services.yml'
if (-not $KeepWerService -and (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\WerSvc')) {
    if ($DryRun) { Write-Log 'DELSVC WerSvc (registration only; binaries stay)' 'DRY' }
    else {
        $f = Join-Path $BackupDir 'deleted-service-WerSvc.reg'
        & reg.exe export 'HKLM\SYSTEM\CurrentControlSet\Services\WerSvc' "$f" /y 2>&1 | Out-Null
        & sc.exe delete WerSvc 2>&1 | Out-Null
        $State.DeletedServices += 'WerSvc'
        Write-Log 'DELSVC WerSvc registration deleted (exported to deleted-service-WerSvc.reg; takes effect after reboot)'
    }
}

# Time: private NTP peer list, manual sync flags (Atlas: tweaks/misc/config-time.yml)
$S = 'tweaks/misc/config-time.yml'
if (-not $DryRun) { Start-Service w32time -ErrorAction SilentlyContinue }
Invoke-Native 'w32tm' "/config /syncfromflags:manual /manualpeerlist:`"$NtpServer`" /update" -Source $S
Invoke-Native 'w32tm' '/resync /nowait' -Source $S

# Network Connectivity Status Indicator
$ncsiKey = 'HKLM\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet'
switch ($NcsiMode) {
    'Passive' {
        Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\NetworkConnectivityStatusIndicator' 'NoActiveProbe' 1 -Source 'Microsoft NCSI policy: Turn off active tests'
        Set-Reg $ncsiKey 'EnableActiveProbing' 0 -Source 'NCSI'
    }
    'Listener' {
        $S = 'NCSI loopback listener (ncsi-listener.ps1)'
        $probeHost = if ($NcsiPort -eq 80) { 'localhost' } else { "localhost:$NcsiPort" }
        Set-Reg $ncsiKey 'EnableActiveProbing' 1 -Source $S
        Set-Reg $ncsiKey 'ActiveWebProbeHost' $probeHost -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveWebProbeHostV6' $probeHost -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveWebProbePath' 'connecttest.txt' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveWebProbePathV6' 'connecttest.txt' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveWebProbeContent' 'Microsoft Connect Test' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveWebProbeContentV6' 'Microsoft Connect Test' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveDnsProbeHost' 'dns.quad9.net' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveDnsProbeContent' '9.9.9.9' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveDnsProbeHostV6' 'dns.quad9.net' -Type String -Source $S
        Set-Reg $ncsiKey 'ActiveDnsProbeContentV6' '2620:fe::fe' -Type String -Source $S
        if (-not $DryRun) {
            $dst = 'C:\Windows\MoonOS\ncsi'
            New-Item -ItemType Directory -Force -Path $dst | Out-Null
            Copy-Item -LiteralPath (Join-Path $Root 'ncsi-listener.ps1') -Destination $dst -Force
            $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$dst\ncsi-listener.ps1`" -Port $NcsiPort"
            $trigger = New-ScheduledTaskTrigger -AtStartup
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
            Register-ScheduledTask -TaskName 'MoonOS NCSI Listener' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
            Start-ScheduledTask -TaskName 'MoonOS NCSI Listener'
            Write-Log "NCSI listener registered at startup on localhost:$NcsiPort"
        } else { Write-Log "Would register NCSI listener task on localhost:$NcsiPort" 'DRY' }
    }
    default { Write-Log 'NCSI left at Microsoft defaults (-NcsiMode Default)' }
}

# Device metadata, font streaming, storage health model, offline maps, cloud clipboard, app URI handlers, Teredo
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Device Metadata' 'PreventDeviceMetadataFromNetwork' 1 -Source 'Microsoft manage-connections, Device metadata'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableFontProviders' 0 -Source 'Microsoft manage-connections, Font streaming'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\StorageHealth' 'AllowDiskHealthModelUpdates' 0 -Source 'Microsoft manage-connections, Storage Health'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Maps' 'AutoDownloadAndUpdateMapData' 0 -Source 'Microsoft manage-connections, Offline maps'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Maps' 'AllowUntriggeredNetworkTrafficOnSettingsPage' 0 -Source 'Microsoft manage-connections, Offline maps'
# Clipboard history (Win+V) is local. Only the cross-device sync talks to Microsoft, so only that is turned off.
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'AllowCrossDeviceClipboard' 0 -Source 'Microsoft manage-connections, Cloud Clipboard'
Set-Reg 'HKCU\Software\Microsoft\Clipboard' 'CloudClipboardAutomaticUpload' 0 -Source 'Microsoft manage-connections, Cloud Clipboard'
Set-Reg 'HKCU\Software\Microsoft\Clipboard' 'EnableCloudClipboard' 0 -Source 'Microsoft manage-connections, Cloud Clipboard'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableAppUriHandlers' 0 -Source 'Microsoft manage-connections, Apps for websites'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableCdp' 0 -Source 'Microsoft manage-connections, Shared experiences'
Invoke-Native 'netsh' 'interface teredo set state disabled' -Source 'Microsoft manage-connections, Teredo'

# ============================================================================================
# 5. Defender local-only
# ============================================================================================
Section 'Defender local-only' 5
if ($DryRun) {
    Write-Log 'Set-MpPreference: MAPSReporting 0, SubmitSamplesConsent 2, PUAProtection 1' 'DRY'
} elseif ($tamper) {
    Write-Log 'Skipping Set-MpPreference because Tamper Protection is on' 'WARN'
} else {
    try {
        Set-MpPreference -MAPSReporting 0 -SubmitSamplesConsent 2 -PUAProtection 1 -ErrorAction Stop
        Write-Log 'Defender: cloud protection off, samples never sent, PUA block on (local signatures)'
    } catch { Write-Log "Set-MpPreference failed: $($_.Exception.Message)" 'ERROR' }
}
$S = 'Atlas-Defender-Remover.yaml SmartScreen registry_keys (applied without removing components)'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableSmartScreen' 0 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'SmartScreenEnabled' 'Off' -Type String -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\AppHost' 'EnableWebContentEvaluation' 0 -Source 'SmartScreen for Store apps'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WTDS\Components' 'ServiceEnabled' 0 -Source 'Enhanced Phishing Protection'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WTDS\Components' 'NotifyMalicious' 0 -Source 'Enhanced Phishing Protection'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WTDS\Components' 'NotifyPasswordReuse' 0 -Source 'Enhanced Phishing Protection'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WTDS\Components' 'NotifyUnsafeApp' 0 -Source 'Enhanced Phishing Protection'
# Atlas hides three unused Security app pages and the App and browser control page; the latter is left visible here
$S = 'tweaks/debloat/hide-unused-security-pages.yml'
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Family options' 'UILockdown' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Device performance and health' 'UILockdown' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Account protection' 'UILockdown' 1 -Source $S
Remove-RegValue 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'SecurityHealth' -Source 'Remove Security Tray from Startup (default).cmd'

# ============================================================================================
# 6. Performance
# ============================================================================================
Section 'Performance' 6
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'SystemResponsiveness' 10 -Source 'tweaks/performance/config-mmcss.yml'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38 -Source 'tweaks/performance/system/win32-priority-separation.yml'
$S = 'tweaks/performance/disable-fth.yml'
Invoke-Native 'rundll32.exe' 'fthsvc.dll,FthSysprepSpecialize' -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\FTH' 'Enabled' 0 -Source $S
$S = 'tweaks/performance/disable-background-apps.yml'
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1 -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Search' 'BackgroundAppGlobalToggle' 0 -Source $S
$S = 'tweaks/performance/system/optimize-ntfs.yml'
Invoke-Native 'fsutil' 'behavior set disablelastaccess 1' -Source $S
Invoke-Native 'fsutil' '8dot3name set 1' -Source $S
$S = 'tweaks/performance/disable-sleep-study.yml'
Invoke-Native 'wevtutil.exe' 'set-log "Microsoft-Windows-SleepStudy/Diagnostic" /e:false' -Source $S
Invoke-Native 'wevtutil.exe' 'set-log "Microsoft-Windows-Kernel-Processor-Power/Diagnostic" /e:false' -Source $S
Invoke-Native 'wevtutil.exe' 'set-log "Microsoft-Windows-UserModePowerService/Diagnostic" /e:false' -Source $S
Disable-Task '\Microsoft\Windows\Power Efficiency Diagnostics\AnalyzeSystem' -Source $S
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Task Scheduler\Maintenance' 'WakeUp' 0 -Source 'tweaks/performance/config-automatic-maintenance.yml'
Set-Reg 'HKLM\Software\Microsoft\Windows Search\Gather\Windows\SystemIndex' 'RespectPowerModes' 1 -Source 'tweaks/performance/respect-power-modes-search.yml'
$S = 'Disable Automatic Folder Discovery (default).cmd'
Remove-RegKey 'HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags' -Source $S
Set-Reg 'HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders\Shell' 'FolderType' 'NotSpecified' -Type String -Source $S
$S = 'tweaks/qol/bcdedit-tweaks.yml'
Invoke-Native 'bcdedit' '/timeout 10' -Source $S
Invoke-Native 'bcdedit' '/set bootmenupolicy legacy' -Source $S
Invoke-Native 'DISM.exe' '/Online /Set-ReservedStorageState /State:Disabled /NoRestart' -Source 'tweaks/debloat/disable-reserved-storage.yml'
Set-Svc 'OneSyncSvc' 4 -Stop -Source 'atlas/services.yml'
Set-Svc 'TrkWks' 4 -Stop -Source 'atlas/services.yml'
Set-Svc 'diagnosticshub.standardcollector.service' 4 -Stop -Source 'atlas/services.yml'
Set-Svc 'GpuEnergyDrv' 4 -Source 'atlas/services.yml'
$S = 'tweaks/qol/startup-shutdown/decrease-shutdown-time.yml'
Set-Reg 'HKCU\Control Panel\Desktop' 'HungAppTimeout' '2000' -Type String -Source $S
Set-Reg 'HKCU\Control Panel\Desktop' 'WaitToKillAppTimeOut' '2000' -Type String -Source $S
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control' 'WaitToKillServiceTimeout' '2000' -Type String -Source $S
Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Serialize' 'StartupDelayInMSec' 0 -Source 'tweaks/qol/startup-shutdown/disable-startup-delay.yml'
$S = 'tweaks/debloat/config-storage-sense.yml'
foreach ($pair in @(@('01', 1), @('1024', 1), @('2048', 30), @('04', 1), @('32', 0), @('02', 0), @('128', 0), @('08', 0), @('256', 0))) {
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy' $pair[0] $pair[1] -Source $S
}
Enable-Task '\Microsoft\Windows\DiskCleanup\SilentCleanup' -Source $S
if (-not $DryRun) {
    # Atlas: tweaks/scripts/script-ngen.yml, precompiles the PowerShell assemblies for faster startup
    try {
        $env:path = "$([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory());" + $env:path
        [AppDomain]::CurrentDomain.GetAssemblies().Location | Where-Object { $_ } | ForEach-Object { & ngen install $_ 2>&1 | Out-Null }
        Write-Log 'NGEN: PowerShell assemblies precompiled  <NGEN.ps1>'
    } catch { Write-Log "NGEN skipped: $($_.Exception.Message)" 'WARN' }
}

# ============================================================================================
# 7. Network hardening
# ============================================================================================
Section 'Network hardening' 7
$S = 'AtlasModules/Scripts/ScriptWrappers/DisableFileSharing.ps1'
if (-not $DryRun) {
    foreach ($b in (Get-NetAdapterBinding -ErrorAction SilentlyContinue | Where-Object { $_.ComponentID -in 'ms_msclient', 'ms_server', 'ms_lltdio', 'ms_rspndr', 'ms_lldp' -and $_.Enabled })) {
        Disable-NetAdapterBinding -Name $b.Name -ComponentID $b.ComponentID -ErrorAction SilentlyContinue
        $State.Bindings += "$($b.Name)|$($b.ComponentID)"
        Write-Log "BIND $($b.Name) $($b.ComponentID) disabled  <$S>"
    }
    foreach ($iface in (Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters\Interfaces' -ErrorAction SilentlyContinue)) {
        if ($null -ne $iface.GetValue('NetbiosOptions')) {
            Backup-RegKey ($iface.Name)
            Set-ItemProperty -Path $iface.PSPath -Name NetbiosOptions -Value 2
        }
    }
    Write-Log "NetBIOS over TCP/IP disabled on all interfaces  <$S>"
    Get-NetConnectionProfile -ErrorAction SilentlyContinue | Set-NetConnectionProfile -NetworkCategory Public -ErrorAction SilentlyContinue
    Write-Log "Network profile set to Public  <$S>"
    foreach ($r in (Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
        (($_.Group -eq '@FirewallAPI.dll,-28502' -or $_.Group -eq '@FirewallAPI.dll,-32752') -or
         ($_.DisplayGroup -eq 'File and Printer Sharing' -or $_.DisplayGroup -eq 'Network Discovery')) -and $_.Enabled -eq 'True' })) {
        Disable-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue
        $State.FirewallRules += $r.Name
    }
    Write-Log "File and Printer Sharing and Network Discovery firewall rules disabled  <$S>"
} else { Write-Log 'Would disable SMB/LLDP bindings, NetBIOS, set Public profile, disable sharing firewall rules' 'DRY' }
Set-Svc 'NetBT' 4 -Source 'atlas/services.yml'
Set-Reg 'HKCU\SOFTWARE\Classes\CLSID\{F02C1A0D-BE21-4350-88B0-7367FC96EF3C}' 'System.IsPinnedToNameSpaceTree' 0 -Source 'Disable Network Navigation Pane (default).cmd'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters' 'DisableBandwidthThrottling' 1 -Source 'tweaks/networking/shares/disable-smb-bandwidth-throttling.yml'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Services\LanManServer\Parameters' 'RestrictNullSessAccess' 1 -Source 'tweaks/networking/shares/restrict-anonymous-access.yml'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Lsa' 'RestrictAnonymous' 1 -Source 'tweaks/networking/shares/restrict-anonymous-enumeration.yml'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Lsa' 'RestrictAnonymousSAM' 1 -Source 'tweaks/security/block-anonymous-enum-sam.yml'
$S = 'tweaks/security/disable-remote-assistance.yml'
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Remote Assistance' 'fAllowFullControl' 0 -Source $S
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Remote Assistance' 'fAllowToGetHelp' 0 -Source $S
Invoke-Native 'netsh' 'advfirewall firewall set rule group="Remote Assistance" new enable=no' -Source $S
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager' 'DisableWpbtExecution' 1 -Source 'tweaks/qol/system/disable-wpbt.yml'
New-RegKey 'HKLM\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff' -Source 'tweaks/qol/shell/disable-network-location-wizard.yml'
$S = 'Reset Network to Atlas Default.cmd'
if (-not $DryRun) {
    foreach ($nic in (Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
        foreach ($kw in 'AutoDisableGigabit', 'ApCompatMode', 'SipsEnabled', 'ReduceSpeedOnPowerDown', 'DMACoalescing') {
            Get-NetAdapterAdvancedProperty -Name $nic.Name -ErrorAction SilentlyContinue |
                Where-Object { $_.RegistryKeyword -eq $kw -or $_.RegistryKeyword -eq "*$kw" } |
                Set-NetAdapterAdvancedProperty -RegistryValue 0 -ErrorAction SilentlyContinue
        }
    }
    Write-Log "Adapter keywords set to 0 where present: AutoDisableGigabit ApCompatMode SipsEnabled ReduceSpeedOnPowerDown DMACoalescing  <$S>"
}

# ============================================================================================
# 8. Isolation-reducing tweaks (opt out with -SkipIsolationTweaks)
# ============================================================================================
if (-not $SkipIsolationTweaks) {
    Section 'Isolation-reducing tweaks' 8
    $S = 'tweaks/performance/system/disable-service-host-split.yml'
    if (-not $DryRun) {
        Backup-RegKey 'HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services'
        $n = 0
        Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' | Where-Object { $_.Name -notmatch 'Xbl|Xbox' } | ForEach-Object {
            if ($null -ne $_.GetValue('Start')) {
                Set-ItemProperty -Path "Registry::$_" -Name 'SvcHostSplitDisable' -Type DWord -Value 1 -Force -ErrorAction SilentlyContinue
                $n++
            }
        }
        Write-Log "Service host splitting disabled on $n services  <$S>"
    } else { Write-Log 'Would set SvcHostSplitDisable=1 on every non-Xbox service' 'DRY' }
    Set-Svc 'UCPD' 4 -Source 'atlas/services.yml'
    # Atlas turns the UAC secure desktop off here. MoonOS keeps it on: with it off the prompt can open behind
    # other windows and elevation looks like it silently did nothing.
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'PromptOnSecureDesktop' 1 -Source 'MoonOS: UAC prompt stays on the secure desktop'
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'ConsentPromptBehaviorAdmin' 2 -Source 'MoonOS: always ask for consent'
    $S = 'tweaks/qol/system/crash-control-qol.yml'
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl' 'AutoReboot' 0 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl' 'CrashDumpEnabled' 0 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl' 'LogEvent' 0 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl' 'DisplayParameters' 1 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl\StorageTelemetry' 'DeviceDumpEnabled' 0 -Source $S
    $S = 'DISABLEPNP.ps1'
    $devices = @('AMD PSP', 'AMD SMBus', 'Base System Device', 'Composite Bus Enumerator', 'Direct memory access controller',
        'High precision event timer', 'Intel Management Engine', 'Intel SMBus', 'Legacy device', 'Microsoft Kernel Debug Network Adapter',
        'Motherboard resources', 'Numeric Data Processor', 'PCI Data Acquisition and Signal Processing Controller',
        'PCI Encryption/Decryption Controller', 'PCI Memory Controller', 'PCI Simple Communications Controller',
        'PCI standard RAM Controller', 'SM Bus Controller', 'System CMOS/real time clock', 'System Speaker', 'System Timer')
    if (-not $DryRun) {
        foreach ($d in (Get-PnpDevice -FriendlyName $devices -ErrorAction Ignore | Where-Object { $_.Status -eq 'OK' })) {
            try { $d | Disable-PnpDevice -Confirm:$false -ErrorAction Stop; $State.PnpDevices += $d.InstanceId; Write-Log "PNP  disabled: $($d.FriendlyName)  <$S>" } catch { }
        }
    } else { Write-Log "Would disable PnP devices: $($devices -join ', ')" 'DRY' }
} else { Write-Log 'Isolation-reducing tweaks skipped (-SkipIsolationTweaks)' }

# ============================================================================================
# 9. Power
# ============================================================================================
Section 'Power' 9
Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 0 -Source 'tweaks/scripts/script-power.yml (Fast Startup off)'
if (-not $KeepHibernation) {
    $S = 'Disable Hibernation (default).cmd'
    Invoke-Native 'powercfg' '/h off' -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\FlyoutMenuSettings' 'ShowHibernateOption' 0 -Source $S
}
Invoke-Native 'powercfg' '/setacvalueindex scheme_current sub_processor 5d76a2ca-e8c0-402f-a133-2158492d58ad 0' -Source 'Enable Idle (default).cmd'
if (-not $SkipPowerScheme) {
    $S = 'AtlasModules/Scripts/ScriptWrappers/DisablePowerSaving.ps1'
    if (-not $DryRun) {
        $State.PowerScheme = ((powercfg /getactivescheme) -replace '.*GUID:\s*([0-9a-f-]+).*', '$1').Trim()
        if (-not (powercfg /l | Select-String '11111111-1111-1111-1111-111111111111' -Quiet)) {
            powercfg /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 11111111-1111-1111-1111-111111111111 | Out-Null
        }
        powercfg /setactive 11111111-1111-1111-1111-111111111111
        powercfg /changename scheme_current 'Atlas Power Scheme' 'Power scheme optimized for optimal latency and performance.'
        powercfg /setacvalueindex scheme_current 0012ee47-9041-4b5d-9b77-535fba8b1442 d3d55efd-c1ff-424e-9dc3-441be7833010 0
        powercfg /setacvalueindex scheme_current 0012ee47-9041-4b5d-9b77-535fba8b1442 d639518a-e56d-4345-8af2-b9f32fb26109 0
        powercfg /setacvalueindex scheme_current 0012ee47-9041-4b5d-9b77-535fba8b1442 fc7372b6-ab2d-43ee-8797-15e9841f2cca 0
        powercfg /setacvalueindex scheme_current 2a737441-1930-4402-8d77-b2bebba308a3 0853a681-27c8-4100-a2fd-82013e970683 0
        powercfg /setacvalueindex scheme_current 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226 0
        powercfg /setacvalueindex scheme_current 2a737441-1930-4402-8d77-b2bebba308a3 d4e98f31-5ffe-4ce1-be31-1b38b384c009 0
        powercfg /setacvalueindex scheme_current 54533251-82be-4824-96c1-47b60b740d00 3b04d4fd-1cc7-4f23-ab1c-d1337819c4bb 0
        powercfg /setacvalueindex scheme_current 7516b95f-f776-4464-8c53-06167f40cc99 17aaa29b-8b43-4b94-aafe-35f64daaf1ee 0
        powercfg /setacvalueindex scheme_current 7516b95f-f776-4464-8c53-06167f40cc99 3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e 0
        powercfg /setacvalueindex scheme_current 54533251-82be-4824-96c1-47b60b740d00 4d2b0152-7d5c-498b-88e2-34345392a2c5 200
        powercfg /setactive scheme_current
        Write-Log "Atlas Power Scheme created and activated (previous: $($State.PowerScheme))  <$S>"
        foreach ($d in (Get-PnpDevice -FriendlyName 'ACPI Processor Aggregator', 'Microsoft Windows Management Interface for ACPI' -ErrorAction Ignore | Where-Object { $_.Status -eq 'OK' })) {
            try { $d | Disable-PnpDevice -Confirm:$false -ErrorAction Stop; $State.PnpDevices += $d.InstanceId; Write-Log "PNP  disabled: $($d.FriendlyName)  <$S>" } catch { }
        }
        $props = Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Get-NetAdapterAdvancedProperty -ErrorAction SilentlyContinue
        foreach ($setting in 'ULPMode', 'EEE', 'EEELinkAdvertisement', 'AdvancedEEE', 'EnableGreenEthernet', 'EeePhyEnable', 'uAPSDSupport',
                             'EnablePowerManagement', 'EnableSavePowerNow', 'bLowPowerEnable', 'PowerSaveMode', 'PowerSavingMode',
                             'SavePowerNowEnabled', 'AutoPowerSaveModeEnabled', 'NicAutoPowerSaver', 'SelectiveSuspend') {
            $props | Where-Object { $_.RegistryKeyword -eq "*$setting" -or $_.RegistryKeyword -eq $setting } | Set-NetAdapterAdvancedProperty -RegistryValue 0 -ErrorAction SilentlyContinue
        }
        Write-Log "Adapter power saving keywords set to 0  <$S>"
        Backup-RegKey 'HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum'
        $keys = Get-ChildItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Enum' -Recurse -ErrorAction SilentlyContinue
        foreach ($value in 'AllowIdleIrpInD3', 'D3ColdSupported', 'DeviceSelectiveSuspended', 'EnableIdlePowerManagement', 'EnableSelectiveSuspend',
                           'EnhancedPowerManagementEnabled', 'IdleInWorkingState', 'SelectiveSuspendEnabled', 'SelectiveSuspendOn',
                           'WaitWakeEnabled', 'WakeEnabled', 'WdfDirectedPowerTransitionEnable') {
            $keys | Where-Object { $_.GetValueNames() -contains $value } | ForEach-Object {
                if ($null -eq (Get-ItemProperty -Path $_.PSPath -Name "$value-OLD" -ErrorAction SilentlyContinue)) {
                    Rename-ItemProperty -Path $_.PSPath -Name $value -NewName "$value-OLD" -Force -ErrorAction SilentlyContinue
                }
                Set-ItemProperty -Path $_.PSPath -Name $value -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
            }
        }
        Write-Log "Device idle and selective-suspend values set to 0 (originals kept as *-OLD)  <$S>"
        Get-CimInstance -ClassName MSPower_DeviceEnable -Namespace root/WMI -ErrorAction SilentlyContinue | Set-CimInstance -Property @{ Enable = $false } -ErrorAction SilentlyContinue
        Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Storage' 'StorageD3InModernStandby' 0 -Source $S
        Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Services\stornvme\Parameters\Device' 'IdlePowerMode' 0 -Source $S
        Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 1 -Source $S
    } else { Write-Log 'Would create Atlas Power Scheme and disable adapter, device, NVMe, and USB power saving' 'DRY' }
} else {
    Invoke-Native 'powercfg' '/setactive 381b4222-f694-41f0-9685-ff5bb260df2e' -Source 'tweaks/scripts/script-power.yml (Balanced)'
}

# ============================================================================================
# 10. Quality of life (opt out with -SkipQol)
# ============================================================================================
if (-not $SkipQol) {
    Section 'Quality of life' 10
    $S = 'tweaks/qol/visual-effects.yml'
    Set-Reg 'HKCU\Control Panel\Desktop' 'FontSmoothing' '2' -Type String -Source $S
    Set-Reg 'HKCU\Control Panel\Desktop' 'UserPreferencesMask' '9012038010000000' -Type Binary -Source $S
    Set-Reg 'HKCU\Control Panel\Desktop' 'DragFullWindows' '1' -Type String -Source $S
    Set-Reg 'HKCU\Control Panel\Desktop\WindowMetrics' 'MinAnimate' '0' -Type String -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ListviewAlphaSelect' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'IconsOnly' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAnimations' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ListviewShadow' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 3 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\DWM' 'EnableAeroPeek' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\DWM' 'AlwaysHibernateThumbnails' 0 -Source $S
    Set-Reg 'HKCU\Control Panel\Desktop' 'JPEGImportQuality' 100 -Source 'tweaks/qol/best-wallpaper-quality.yml'
    Set-Reg 'HKCU\Control Panel\Colors' 'InfoWindow' '246 253 255' -Type String -Source 'tweaks/qol/appearance/blue-tooltips.yml'
    $S = 'tweaks/qol/appearance/disallow-theme-changes.yml'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes' 'ThemeChangesMousePointers' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes' 'ThemeChangesDesktopIcons' 0 -Source $S

    $S = 'tweaks/qol/config-start-menu.yml'
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoStartMenuMFUprogramsList' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'ShowOrHideMostUsedApps' 2 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecentlyAddedApps' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedPersonalizedSites' 1 -Source $S
    $S = 'tweaks/qol/shell/no-recommendations-start-menu.yml + show-more-pins.yml'
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_IrisRecommendations' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_AccountNotifications' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_Layout' 1 -Source $S

    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\PenWorkspace' 'PenWorkspaceAppSuggestionsEnabled' 0 -Source 'tweaks/qol/config-windows-ink-workspace.yml'
    $S = 'tweaks/qol/disable-mouse-accel.yml'
    Set-Reg 'HKCU\Control Panel\Mouse' 'MouseSpeed' '0' -Type String -Source $S
    Set-Reg 'HKCU\Control Panel\Mouse' 'MouseThreshold1' '0' -Type String -Source $S
    Set-Reg 'HKCU\Control Panel\Mouse' 'MouseThreshold2' '0' -Type String -Source $S
    $S = 'tweaks/qol/disable-spell-checking.yml + disable-touch-keyboard-features.yml'
    foreach ($v in 'EnableAutocorrection', 'EnableDoubleTapSpace', 'EnablePredictionSpaceInsertion', 'EnableSpellchecking', 'EnableTextPrediction', 'EnableAutoShiftEngage', 'EnableKeyAudioFeedback') {
        Set-Reg 'HKCU\SOFTWARE\Microsoft\TabletTip\1.7' $v 0 -Source $S
    }
    $S = 'tweaks/qol/disable-touch-visual-feedback.yml'
    Set-Reg 'HKCU\Control Panel\Cursors' 'GestureVisualization' 0 -Source $S
    Set-Reg 'HKCU\Control Panel\Cursors' 'ContactVisualization' 0 -Source $S
    $S = 'tweaks/qol/disable-usb-issues-notifications.yml'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Shell\USB' 'NotifyOnUsbErrors' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Shell\USB' 'NotifyOnWeakCharger' 0 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\WindowsRuntime\ActivatableClassId\ValueBanner.IdealStateFeatureControlProvider' 'ActivationType' 0 -Source 'tweaks/qol/disable-win11-settings-banner.yml'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Multimedia\Audio' 'UserDuckingPreference' 3 -Source 'tweaks/qol/do-not-reduce-sounds.yml'
    $S = 'tweaks/qol/hide-disabled-disconnected-sounds.yml'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Multimedia\Audio\DeviceCpl' 'ShowDisconnectedDevices' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Multimedia\Audio\DeviceCpl' 'ShowHiddenDevices' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Lighting' 'AmbientLightingEnabled' 0 -Source 'tweaks/qol/disable-dynamic-lighting.yml'
    $S = 'tweaks/qol/disable-resume.yml'
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration' 'IsResumeAllowed' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\PolicyManager\default\Connectivity\DisableCrossDeviceResume' 'Value' 1 -Source $S

    $S = 'tweaks/qol/ease-of-access/*'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Ease of Access' 'selfscan' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Ease of Access' 'selfvoice' 0 -Source $S
    foreach ($k in 'HighContrast', 'Keyboard Response', 'MouseKeys', 'StickyKeys', 'ToggleKeys') { Set-Reg "HKCU\Control Panel\Accessibility\$k" 'Flags' 0 -Source $S }
    New-RegKey 'HKCU\Control Panel\Input Method\Hot Keys\00000104' -Source $S
    foreach ($v in 'Layout Hotkey', 'Language Hotkey', 'Hotkey') { Set-Reg 'HKCU\Keyboard Layout\Toggle' $v 3 -Source $S }
    Set-Reg 'HKCU\Software\Microsoft\Narrator\NoRoam' 'WinEnterLaunchEnabled' 0 -Source $S
    Set-Reg 'HKCU\Control Panel\Accessibility\SlateLaunch' 'LaunchAT' 0 -Source $S
    Set-Reg 'HKCU\Control Panel\Accessibility' 'Warning Sounds' 0 -Source $S
    Set-Reg 'HKCU\Control Panel\Accessibility' 'Sound on Activation' 0 -Source $S
    Set-Reg 'HKCU\Control Panel\Accessibility\SoundSentry' 'WindowsEffect' '0' -Type String -Source $S

    $S = 'tweaks/qol/taskbar/*'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'DontUsePowerShellOnWinX' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'DisablePreviewDesktop' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ImmersiveShell' 'SignInMode' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Chat' 'ChatIcon' 3 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarMn' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings' 'TaskbarEndTask' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'HideSCAMeetNow' 1 -Source $S
    Remove-RegValue 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\MultiTaskingView\AllUpView' 'Enabled' -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowTaskViewButton' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAl' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband\AuxilliaryPins' 'MailPin' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband\AuxilliaryPins' 'CopilotPWAPin' 0 -Source $S

    $S = 'tweaks/qol/explorer/*'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\OperationStatusManager' 'EnthusiastMode' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoResolveSearch' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoResolveTrack' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'AutoCheckSelect' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'MultipleInvokePromptMinimum' 100 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'ShowFrequent' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'ShowRecent' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_TrackDocs' 0 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'ClearRecentDocsOnExit' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoRecentDocsHistory' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'NoRemoteDestinations' 1 -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoRecentDocsHistory' 1 -Source 'Disable Recent Items (default).cmd'
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'Max Cached Icons' '4096' -Type String -Source $S
    Set-Reg 'HKCU\Control Panel\Desktop' 'MouseHoverTime' '20' -Type String -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoInternetOpenWith' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'LaunchTo' 1 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\NamingTemplates' 'ShortcutNameTemplate' '"%s.lnk"' -Type String -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Hidden' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'HideFileExt' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'UseCompactMode' 1 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer' 'ShowCloudFilesInQuickAccess' 0 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled' 1 -Source $S
    Set-Reg 'HKCU\Software\Classes\CLSID\{e88865ea-0e1c-4e20-9aa6-edcd0212c87c}' 'System.IsPinnedToNameSpaceTree' 0 -Source 'Disable Gallery (default).cmd'
    Remove-RegKey 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\DelegateFolders\{F5FB2C77-0E2F-4A16-A381-3E560C68BC83}' -Source 'tweaks/qol/explorer/removable-drives-only-this-pc.yml'
    Remove-RegKey 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\DelegateFolders\{F5FB2C77-0E2F-4A16-A381-3E560C68BC83}' -Source 'tweaks/qol/explorer/removable-drives-only-this-pc.yml'
    Remove-RegValue 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons' '29' -Source 'Default Windows (default).cmd (shortcut arrow)'
    $S = 'tweaks/qol/explorer/classic-search.yml'
    foreach ($k in 'HKLM\SOFTWARE\Classes\CLSID\{1d64637d-31e9-4b06-9124-e83fb178ac6e}\TreatAs',
                   'HKLM\SOFTWARE\Classes\WOW6432Node\CLSID\{1d64637d-31e9-4b06-9124-e83fb178ac6e}\TreatAs',
                   'HKLM\SOFTWARE\WOW6432Node\Classes\CLSID\{1d64637d-31e9-4b06-9124-e83fb178ac6e}\TreatAs') {
        Set-Reg $k '' '{64bc32b5-4eec-4de7-972d-bd8bd0324537}' -Type String -Source $S
    }

    $S = 'tweaks/qol/explorer/add-context-menus/* and remove-context-menus/*'
    Set-Reg 'HKCR\.bat\ShellNew' 'ItemName' '%windir%\System32\acppage.dll,-6002' -Type ExpandString -Source $S
    Set-Reg 'HKCR\.bat\ShellNew' 'NullFile' '' -Type String -Source $S
    Set-Reg 'HKCR\.ps1' '' 'Microsoft.PowerShellScript.1' -Type String -Source $S
    Set-Reg 'HKCR\.ps1\ShellNew' 'NullFile' '' -Type String -Source $S
    Set-Reg 'HKCR\Microsoft.PowerShellScript.1' '' 'Windows PowerShell Script' -Type String -Source $S
    Set-Reg 'HKCR\Microsoft.PowerShellScript.1' 'FriendlyTypeName' 'Windows PowerShell Script' -Type String -Source $S
    Set-Reg 'HKCR\.reg\ShellNew' 'NullFile' '' -Type String -Source $S
    Set-Reg 'HKCR\.reg\ShellNew' 'ItemName' '%windir%\regedit.exe,-309' -Type ExpandString -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked' '{7AD84985-87B4-4a16-BE58-8B72A5B390F7}' '' -Type String -Source $S
    foreach ($g in '{b8cdcb65-b1bf-4b42-9428-1dfdb7ee92af}', '{BD472F60-27FA-11cf-B8B4-444553540000}', '{EE07CEF5-3441-4CFB-870A-4002C724783A}', '{D12E3394-DE4B-4777-93E9-DF0AC88F8584}') {
        Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked' $g '' -Type String -Source 'Remove Extract (default).cmd'
    }
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked' '{1d27f844-3a1f-4410-85ac-14651078412d}' '' -Type String -Source $S
    Set-Reg 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked' '{1d27f844-3a1f-4410-85ac-14651078412d}' '' -Type String -Source $S
    Remove-RegKey 'HKCR\Folder\ShellEx\ContextMenuHandlers\Library Location' -Source $S
    Remove-RegKey 'HKCR\.bmp\ShellNew' -Source $S
    Remove-RegKey 'HKCR\.rtf\ShellNew' -Source $S
    foreach ($ext in '.3mf', '.bmp', '.fbx', '.gif', '.jfif', '.jpe', '.jpeg', '.jpg', '.png', '.tif', '.tiff') { Remove-RegKey "HKCR\SystemFileAssociations\$ext\Shell\3D Edit" -Source $S }
    Remove-RegKey 'HKCR\*\shellex\ContextMenuHandlers\ModernSharing' -Source $S
    Remove-RegKey 'HKCR\AllFilesystemObjects\shellex\ContextMenuHandlers\ModernSharing' -Source $S
    foreach ($k in 'AllFilesystemObjects\shellex\PropertySheetHandlers', 'CLSID\{450D8FBA-AD25-11D0-98A8-0800361B1103}\shellex\PropertySheetHandlers',
                   'Directory\shellex\PropertySheetHandlers', 'Drive\shellex\PropertySheetHandlers', 'AllFilesystemObjects\shellex\ContextMenuHandlers',
                   'CLSID\{450D8FBA-AD25-11D0-98A8-0800361B1103}\shellex\ContextMenuHandlers', 'Directory\shellex\ContextMenuHandlers', 'Drive\shellex\ContextMenuHandlers') {
        Remove-RegKey "HKCR\$k\{596AB062-B4D2-4215-9F74-E9109B0A8153}" -Source 'tweaks/qol/explorer/remove-previous-versions.yml'
    }
    Set-Reg 'HKCR\SystemFileAssociations\image\shell\print' 'ProgrammaticAccessOnly' '' -Type String -Source 'Disable Printing.cmd /justcontext'
    foreach ($ft in 'batfile', 'cmdfile', 'docxfile', 'fonfile', 'htmlfile', 'inffile', 'inifile', 'JSEFile', 'otffile', 'pfmfile', 'regfile', 'rtffile', 'ttcfile', 'ttffile', 'txtfile', 'VBEFile', 'VBSFile', 'WSFFile') {
        Set-Reg "HKCR\$ft\shell\print" 'ProgrammaticAccessOnly' '' -Type String -Source 'Disable Printing.cmd /justcontext'
    }
    Set-Reg 'HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32' '' '' -Type String -Source 'tweaks/qol/shell/restore-old-context-menu.yml'

    $S = 'tweaks/qol/shell/*'
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'MultiTaskingAltTabFilter' 3 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'DisallowShaking' 1 -Source $S
    Set-Reg 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoLowDiskSpaceChecks' 1 -Source $S
    Set-Reg 'HKCU\Control Panel\Desktop' 'MenuShowDelay' '0' -Type String -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\CDP\SettingsPage' 'BluetoothLastDisabledNearShare' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\CDP' 'NearShareChannelUserAuthzPolicy' 0 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\CDP' 'CdpSessionUserAuthzPolicy' 1 -Source $S
    Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\AutoplayHandlers' 'DisableAutoplay' 1 -Source $S
    foreach ($k in 'EventHandlersDefaultSelection\CameraAlternate', 'EventHandlersDefaultSelection\StorageOnArrival',
                   'UserChosenExecuteHandlers\CameraAlternate\ShowPicturesOnArrival', 'UserChosenExecuteHandlers\StorageOnArrival') {
        Set-Reg "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\AutoplayHandlers\$k" 'MSTakeNoAction' '' -Type None -Source $S
    }
    Set-Reg 'HKCU\Control Panel\Quick Actions\Control Center\Unpinned' 'Microsoft.QuickAction.Cast' '' -Type None -Source $S
    Set-Reg 'HKCU\Control Panel\Quick Actions\Control Center\Unpinned' 'Microsoft.QuickAction.NearShare' '' -Type None -Source $S
    Set-Reg 'HKCU\Control Panel\Quick Actions\Control Center\QuickActionsStateCapture' 'Toggles' 'Toggles,Microsoft.QuickAction.BlueLightReduction:false,Microsoft.QuickAction.Accessibility:false,Microsoft.QuickAction.ProjectL2:false' -Type String -Source $S

    $S = 'tweaks/qol/show-all-tasks-control-panel.yml'
    Set-Reg 'HKCR\CLSID\{D15ED2E1-C75B-443c-BD7C-FC03B2F08C17}' '' 'All Tasks' -Type String -Source $S
    Set-Reg 'HKCR\CLSID\{D15ED2E1-C75B-443c-BD7C-FC03B2F08C17}' 'InfoTip' 'View list of all Control Panel tasks' -Type String -Source $S
    Set-Reg 'HKCR\CLSID\{D15ED2E1-C75B-443c-BD7C-FC03B2F08C17}' 'System.ControlPanel.Category' '5' -Type String -Source $S
    Set-Reg 'HKCR\CLSID\{D15ED2E1-C75B-443c-BD7C-FC03B2F08C17}\DefaultIcon' '' '%windir%\System32\imageres.dll,-27' -Type String -Source $S
    Set-Reg 'HKCR\CLSID\{D15ED2E1-C75B-443c-BD7C-FC03B2F08C17}\Shell\Open\Command' '' 'explorer.exe shell:::{ED7BA470-8E54-465E-825C-99712043E01C}' -Type String -Source $S
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\ControlPanel\NameSpace\{D15ED2E1-C75B-443c-BD7C-FC03B2F08C17}' '' 'All Tasks' -Type String -Source $S

    $S = 'tweaks/qol/explorer/import-power-plan.yml'
    Set-Reg 'HKCR\powerscheme\DefaultIcon' '' '%windir%\System32\powercpl.dll,1' -Type String -Source $S
    Set-Reg 'HKCR\powerscheme\Shell\open\command' '' 'powercfg /import "%1"' -Type String -Source $S
    Set-Reg 'HKCR\.pow' '' 'powerscheme' -Type String -Source $S
    Set-Reg 'HKCR\.pow' 'FriendlyTypeName' 'Power Scheme' -Type String -Source $S

    # Send To debloat (DebloatSendToContextMenu.ps1 -Disable Documents, Mail Recipient, Fax recipient, Bluetooth)
    if (-not $DryRun) {
        $sendTo = Get-ChildItem ([Environment]::GetFolderPath('SendTo')) -Force -ErrorAction SilentlyContinue
        $shell = New-Object -ComObject WScript.Shell
        $sys32 = [Environment]::GetFolderPath('System')
        foreach ($f in $sendTo) {
            $hide = $false
            if ($f.Extension -eq '.lnk') { $t = $shell.CreateShortcut($f.FullName).TargetPath; if ($t -eq "$sys32\fsquirt.exe" -or $t -eq "$sys32\WFS.exe") { $hide = $true } }
            if ($f.Extension -in '.MAPIMail', '.mydocs') { $hide = $true }
            if ($hide) { $f.Attributes = $f.Attributes -bor [IO.FileAttributes]::Hidden; Write-Log "SENDTO hidden: $($f.Name)  <DebloatSendToContextMenu.ps1>" }
        }
    }
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'SettingsPageVisibility' 'hide:recovery;maps;maps-downloadmaps;privacy-feedback;privacy-activityhistory;search-permissions;sync;mobile-devices;mobile-devices-addphone;workplace;family-group;deviceusage;home;findmydevice' -Type String -Source 'tweaks/qol/set-hidden-settings-pages.yml (privacy pages left visible here)'
    Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'verbosestatus' 1 -Source 'tweaks/qol/startup-shutdown/enable-verbose-messages.yml'
} else { Write-Log 'Quality of life tweaks skipped (-SkipQol)' }

# ============================================================================================
# 10a. Look: dark mode and the MoonOS colours
#      The colours come from the MoonOS mark and wallpaper: accent #3E5FBF, shading down to the navy of the
#      wallpaper. Written for the signed-in user and for accounts created later.
# ============================================================================================
Section 'Look' 11
$S = 'MoonOS theme'
$personalize = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
Set-Reg $personalize 'AppsUseLightTheme' 0 -Source $S
Set-Reg $personalize 'SystemUsesLightTheme' 0 -Source $S
Set-Reg $personalize 'EnableTransparency' 1 -Source $S
Set-Reg $personalize 'ColorPrevalence' 1 -Source $S          # Start and taskbar take the navy shade
$dwm = 'HKCU\Software\Microsoft\Windows\DWM'
Set-Reg $dwm 'ColorPrevalence' 0 -Source $S                   # title bars stay neutral
Set-Reg $dwm 'AccentColor' 0xFFBF5F3E -Source $S              # accent as ABGR
Set-Reg $dwm 'ColorizationColor' 0xC43E5FBF -Source $S        # accent as ARGB
Set-Reg $dwm 'ColorizationAfterglow' 0xC43E5FBF -Source $S
$accent = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Accent'
Set-Reg $accent 'AccentColorMenu' 0xFFBF5F3E -Source $S
Set-Reg $accent 'StartColorMenu' 0xFF9B452A -Source $S        # one shade darker, #2A459B
# Eight colours, red-green-blue-zero each: three lighter shades, the accent, three darker ones, one contrast colour.
Set-Reg $accent 'AccentPalette' '9BB8F7007FA4F5005D86E8003E5FBF002A459B0016286A000E1A4200DCEBFF00' -Type Binary -Source $S
# A more see-through taskbar. Both values are undocumented switches; where a Windows build ignores them the
# taskbar simply keeps its normal transparency.
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'UseOLEDTaskbarTransparency' 1 -Source $S
Set-Reg 'HKLM\SOFTWARE\Microsoft\Windows\Dwm' 'ForceEffectMode' 2 -Source $S

# ============================================================================================
# 10b. Consumer apps and leftovers
#      LTSC ships none of this, so there the whole section finds nothing to do. On Home, Pro and plain
#      IoT Enterprise it takes Windows down to what LTSC has, plus the Store and the everyday tools
#      (Notepad, Paint, Photos, Calculator, Snipping Tool, Terminal, Media Player, Camera).
# ============================================================================================
Section 'Consumer apps and leftovers' 12
$S = 'atlas/appx.yml, extended with what LTSC does not ship'
$bloat = @(
    # Microsoft promotions and services
    'Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider', 'MicrosoftWindows.Client.WebExperience', 'Microsoft.StartExperiencesApp'
    'Microsoft.BingNews', 'Microsoft.BingWeather', 'Microsoft.BingSearch', 'Microsoft.BingFinance', 'Microsoft.BingSports'
    'MSTeams', 'MicrosoftTeams', 'Microsoft.OutlookForWindows', 'microsoft.windowscommunicationsapps', 'Microsoft.MicrosoftOfficeHub'
    'Microsoft.Office.OneNote', 'Microsoft.Todos', 'Microsoft.PowerAutomateDesktop', 'Microsoft.Windows.DevHome', 'Clipchamp.Clipchamp'
    'Microsoft.MicrosoftSolitaireCollection', 'Microsoft.MicrosoftStickyNotes', 'Microsoft.People', 'Microsoft.SkypeApp', 'Microsoft.549981C3F5F10'
    'Microsoft.GetHelp', 'Microsoft.Getstarted', 'Microsoft.WindowsFeedbackHub', 'Microsoft.WindowsMaps', 'Microsoft.WindowsAlarms'
    'Microsoft.WindowsSoundRecorder', 'Microsoft.ZuneVideo', 'Microsoft.MSPaint', 'Microsoft.Microsoft3DViewer', 'Microsoft.MixedReality.Portal'
    'MicrosoftCorporationII.MicrosoftFamily', 'Microsoft.YourPhone', 'Microsoft.Whiteboard', 'Microsoft.MicrosoftJournal', 'Microsoft.M365Companions'
    'Microsoft.Wallet', 'Microsoft.Messaging', 'Microsoft.OneConnect'
    # Xbox and Game Bar (the block further down then points the Game Bar links at a no-op)
    'Microsoft.GamingApp', 'Microsoft.XboxApp', 'Microsoft.XboxGamingOverlay', 'Microsoft.XboxGameOverlay', 'Microsoft.XboxSpeechToTextOverlay'
    'Microsoft.Xbox.TCUI', 'Microsoft.XboxIdentityProvider', 'Microsoft.Edge.GameAssist'
    # Third-party promotions
    'SpotifyAB.SpotifyMusic', 'Disney.*', '*.LinkedInforWindows', 'king.com.*', 'Facebook.*', 'BytedancePte.Ltd.TikTok', 'AmazonVideo.PrimeVideo'
)
$allUsers = $true
try { $installed = @(Get-AppxPackage -AllUsers -ErrorAction Stop) } catch { $allUsers = $false; $installed = @(Get-AppxPackage) }
try { $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop) } catch { $provisioned = @() }
if (-not $DryRun) { Get-Process -Name 'ms-teams', 'msteams', 'Widgets', 'WidgetService', 'PhoneExperienceHost' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
foreach ($pattern in $bloat) {
    # Provisioned copy first, so the app is not handed to accounts created later.
    foreach ($p in $provisioned | Where-Object { $_.DisplayName -like $pattern }) {
        if ($DryRun) { Write-Log "APPX deprovision $($p.DisplayName)  <$S>" 'DRY'; continue }
        try { Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction Stop | Out-Null; Write-Log "APPX deprovisioned $($p.DisplayName)  <$S>" }
        catch { Write-Log "APPX deprovision $($p.DisplayName) failed: $($_.Exception.Message)" 'WARN' }
    }
    foreach ($p in $installed | Where-Object { $_.Name -like $pattern }) {
        if ($DryRun) { Write-Log "APPX remove $($p.PackageFullName)  <$S>" 'DRY'; continue }
        try {
            if ($allUsers) { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop } else { Remove-AppxPackage -Package $p.PackageFullName -ErrorAction Stop }
            $State.AppsRemoved += $p.Name
            Write-Log "APPX removed $($p.PackageFullName)  <$S>"
        } catch { Write-Log "APPX remove $($p.Name) failed: $($_.Exception.Message)" 'WARN' }
    }
}
Write-Log "Preinstalled apps removed: $($State.AppsRemoved.Count)"

# Windows keeps handing out some of these apps after setup has finished (Copilot arrived that way on the first
# real install, after this section had already run). LATEAPPS.ps1 removes them again at each logon for two weeks.
$lateScript = Join-Path $Root 'LATEAPPS.ps1'
if (-not (Test-Path -LiteralPath $lateScript)) { Write-Log 'LATEAPPS.ps1 not found next to this script; apps that arrive later are not removed' 'WARN' }
elseif ($DryRun) { Write-Log 'Would register the "MoonOS late app cleanup" logon task' 'DRY' }
else {
    try {
        Set-Content -LiteralPath (Join-Path $Root 'late-apps.txt') -Value $bloat -Encoding ASCII
        $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$lateScript`""
        $trg = New-ScheduledTaskTrigger -AtLogOn -User $who; $trg.Delay = 'PT5M'
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName 'MoonOS late app cleanup' -Action $act -Trigger $trg -Settings $set -User $who -RunLevel Highest -Force -ErrorAction Stop | Out-Null
        Write-Log 'Logon task "MoonOS late app cleanup" registered for the next two weeks'
    } catch { Write-Log "The late app cleanup task could not be registered: $($_.Exception.Message)" 'WARN' }
}

# OneDrive. Left alone when anyone already has files in a OneDrive folder.
$S = 'ONED.cmd'
$oneDriveSetup = @("$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe" | Where-Object { Test-Path $_ })
$oneDriveData = Get-ChildItem "$env:SystemDrive\Users\*\OneDrive" -Directory -ErrorAction SilentlyContinue |
    Where-Object { Get-ChildItem -LiteralPath $_.FullName -ErrorAction SilentlyContinue | Select-Object -First 1 }
if ($oneDriveData) { Write-Log "OneDrive left installed: there are files in $($oneDriveData.FullName -join ', ')" 'WARN' }
elseif ($oneDriveSetup) {
    if (-not $DryRun) { Get-Process -Name 'OneDrive' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
    foreach ($exe in $oneDriveSetup) { Invoke-Native $exe '/uninstall' -Source $S }
    Remove-RegValue 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'OneDriveSetup' -Source $S
    Remove-RegValue 'HKCU\Environment' 'OneDrive' -Source $S
    Set-Reg 'HKCU\SOFTWARE\Classes\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 0 -Source $S
} else { Write-Log 'OneDrive setup is not present' }

# Recall (Copilot+ PCs). The policy in section 3 already forbids snapshots; this removes the feature itself.
try { $recall = Get-WindowsOptionalFeature -Online -FeatureName 'Recall' -ErrorAction Stop } catch { $recall = $null }
if ($recall -and $recall.State -eq 'Enabled') {
    if ($DryRun) { Write-Log 'Would disable the Recall optional feature' 'DRY' }
    else {
        try { Disable-WindowsOptionalFeature -Online -FeatureName 'Recall' -NoRestart -ErrorAction Stop | Out-Null; Write-Log 'Recall optional feature disabled' }
        catch { Write-Log "Recall could not be disabled: $($_.Exception.Message)" 'WARN' }
    }
}

# Start menu. Home and Pro pin promoted apps (stubs that install on first click). LTSC has none, so it is left alone.
if ($edition -notmatch 'EnterpriseS') {
    $S = 'tweaks/qol/config-start-menu.yml, STARTMENU.ps1'
    $pins = '{"pinnedList":[{"packagedAppId":"windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel"},{"desktopAppLink":"%APPDATA%\\Microsoft\\Windows\\Start Menu\\Programs\\File Explorer.lnk"},{"packagedAppId":"Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"},{"packagedAppId":"Microsoft.WindowsStore_8wekyb3d8bbwe!App"},{"packagedAppId":"Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"},{"packagedAppId":"Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"},{"packagedAppId":"Microsoft.Paint_8wekyb3d8bbwe!App"},{"packagedAppId":"Microsoft.SecHealthUI_8wekyb3d8bbwe!SecHealthUI"}]}'
    Set-Reg 'HKLM\SOFTWARE\Microsoft\PolicyManager\current\device\Start' 'ConfigureStartPins' $pins -Type String -Source $S
    Remove-RegValue 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Start' 'Config' -Source $S
    if ($DryRun) { Write-Log 'Would reset the Start menu pins of the signed-in user' 'DRY' }
    else {
        Get-Process -Name 'StartMenuExperienceHost' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Get-ChildItem "$env:LOCALAPPDATA\Packages\Microsoft.Windows.StartMenuExperienceHost*\LocalState\start*.bin" -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
        Write-Log "Start menu pins reset  <$S>"
    }
}

# ============================================================================================
# 11. Optional: Core Isolation, Edge removal, fonts, Store
# ============================================================================================
Section 'Optional items' 13
# LTSC has no Xbox Game Bar, but Windows still fires its URL protocols whenever a game starts, which pops
# "You'll need a new app to open this ms-gameoverlay link" every time. Point the protocols at a no-op and turn
# Game DVR off so nothing asks for the overlay in the first place.
$S = 'LTSC-specific: Game Bar absent'
try { $gameBar = Get-AppxPackage -AllUsers -Name 'Microsoft.XboxGamingOverlay' -ErrorAction Stop }
catch { $gameBar = Get-AppxPackage -Name 'Microsoft.XboxGamingOverlay' -ErrorAction SilentlyContinue }
if ($gameBar) {
    Write-Log 'Xbox Game Bar is installed; its URL protocols and Game DVR settings are left alone'
} else {
foreach ($proto in 'ms-gamebar', 'ms-gamebarservices', 'ms-gamingoverlay', 'ms-gamingoverlay-legacy') {
    Set-Reg "HKCU\Software\Classes\$proto" '(default)' "URL:$proto" -Type String -Source $S
    Set-Reg "HKCU\Software\Classes\$proto" 'URL Protocol' '' -Type String -Source $S
    Set-Reg "HKCU\Software\Classes\$proto" 'NoOpenWith' '' -Type String -Source $S
    Set-Reg "HKCU\Software\Classes\$proto\shell\open\command" '(default)' '"C:\Windows\System32\systray.exe"' -Type String -Source $S
}
Set-Reg 'HKCU\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0 -Source $S
Set-Reg 'HKCU\System\GameConfigStore' 'GameDVR_Enabled' 0 -Source $S
# Explorer (twinui.pcshell) launches ms-gamingoverlay://kglcheck and ://startuptips itself when a game starts. These
# stop it asking. Explorer reads them at start, so they only take effect after Explorer restarts or a reboot.
Set-Reg 'HKCU\Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 0 -Source $S
Set-Reg 'HKCU\Software\Microsoft\GameBar' 'ShowStartupPanel' 0 -Source $S
Set-Reg 'HKCU\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 0 -Source $S
Set-Reg 'HKCU\Software\Microsoft\GameBar' 'AllowAutoGameMode' 0 -Source $S
# The AllowGameDVR policy on its own leaves the Game DVR user service hanging in "stop pending", and every app that
# touches the Game DVR API then times out (DistributedCOM 10029) and falls back to launching the absent Game Bar.
# Disabling the user service template alongside the policy avoids the hang. Set both or neither.
Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0 -Source $S
Set-Svc 'BcastDVRUserService' 4 -Source $S
# Some launch paths (elevated launchers, services) resolve protocols machine-wide. Register the same no-op there.
foreach ($proto in 'ms-gamebar', 'ms-gamebarservices', 'ms-gamingoverlay', 'ms-gamingoverlay-legacy') {
    Set-Reg "HKLM\SOFTWARE\Classes\$proto" '(default)' "URL:$proto" -Type String -Source $S
    Set-Reg "HKLM\SOFTWARE\Classes\$proto" 'URL Protocol' '' -Type String -Source $S
    Set-Reg "HKLM\SOFTWARE\Classes\$proto\shell\open\command" '(default)' '"C:\Windows\System32\systray.exe"' -Type String -Source $S
}
}

if ($DisableCoreIsolation) {
    $S = 'AtlasModules/Scripts/ScriptWrappers/ConfigVBS.ps1 -DisableAllVBS'
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled' 0 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\KernelShadowStacks' 'Enabled' 0 -Source $S
    Remove-RegValue 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\KernelShadowStacks' 'ChangedInBootCycle' -Source $S
    Remove-RegValue 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\KernelShadowStacks' 'WasEnabledBy' -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\CredentialGuard' 'Enabled' 0 -Source $S
    Remove-RegValue 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\CredentialGuard' 'ChangedInBootCycle' -Source $S
    Remove-RegValue 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\CredentialGuard' 'WasEnabledBy' -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\Lsa' 'RunAsPPL' 0 -Source $S
    Set-Reg 'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard' 'EnableVirtualizationBasedSecurity' 0 -Source $S
} else { Write-Log 'Core Isolation left as is (pass -DisableCoreIsolation to turn it off)' }

Set-Stage 14
if (-not $KeepEdge) {
    # ShadowWhisperer/Remove-MS-Edge, bundled with the two files it needs so nothing is downloaded; each script
    # checks the SHA-256 of those files itself. Edge.bat removes Edge only, Both.bat also removes WebView2.
    $bat = Join-Path $Root ('RemoveMSEdge\' + $(if ($RemoveWebView) { 'Both.bat' } else { 'Edge.bat' }))
    if (-not (Test-Path $bat)) { Write-Log "$bat not found; Edge left in place" 'WARN' }
    elseif ($DryRun) { Write-Log "Would run $bat -auto" 'DRY' }
    else {
        # Edge.bat keeps WebView2's files but wipes the whole EdgeUpdate registry key and the updater with it.
        # Lost with that key is ClientState\{WebView2}\EBWebView, the one value apps use to find the runtime: on
        # the first real install every WebView2 app then failed with "no webview2 found". So that key is saved
        # here and put back afterwards, and the updater is reinstalled (see below).
        $wv2State = 'HKLM\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\ClientState\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
        $wv2Saved = Join-Path $BackupDir 'webview2-clientstate.reg'
        if (-not $RemoveWebView) { & reg.exe export $wv2State $wv2Saved /y 2>&1 | Out-Null }
        Write-Log "Running $(Split-Path $bat -Leaf) from ShadowWhisperer/Remove-MS-Edge (its own log is written next to it)"
        # -auto skips its one question. Input comes from NUL so a "pause" on one of its error paths returns at once
        # instead of waiting for a key nobody can press.
        $p = Start-Process -FilePath $env:ComSpec -ArgumentList "/d /c `"`"$bat`" -auto <NUL`"" -WindowStyle Hidden -PassThru
        $null = $p.Handle
        if ($p.WaitForExit(900000)) { Write-Log "Edge remover finished with exit code $($p.ExitCode)" }
        else { $p.Kill(); Write-Log 'Edge remover did not finish within 15 minutes and was stopped' 'WARN' }
        $State.EdgeRemoved = -not (Test-Path "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe")
        Write-Log "Edge removed: $($State.EdgeRemoved)"
        if ($RemoveWebView) { Write-Log "WebView2 removed: $(-not (Test-Path "${env:ProgramFiles(x86)}\Microsoft\EdgeWebView\Application"))" }
        else {
            # 1. Put WebView2's registration back, so apps find the runtime again.
            $wv2Path = "Registry::HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\ClientState\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
            $found = $(if ($k = Get-Item -LiteralPath $wv2Path -ErrorAction SilentlyContinue) { $k.GetValue('EBWebView') })
            if (-not $found -and (Test-Path -LiteralPath $wv2Saved)) {
                & reg.exe import $wv2Saved 2>&1 | Out-Null
                $found = $(if ($k = Get-Item -LiteralPath $wv2Path -ErrorAction SilentlyContinue) { $k.GetValue('EBWebView') })
                Write-Log "WebView2 registration restored after the Edge removal: $found"
            }
            if (-not $found -or -not (Test-Path -LiteralPath $found)) { Write-Log 'WebView2 is not registered or its folder is gone; apps built on it will not start until the WebView2 Runtime is reinstalled' 'WARN' }
            # 2. Put its updater back. Without it WebView2, a browser engine, would never get another security fix.
            #    Microsoft's own WebView2 installer brings the updater with it and leaves Edge itself uninstalled.
            if (-not (Test-Path "${env:ProgramFiles(x86)}\Microsoft\EdgeUpdate\MicrosoftEdgeUpdate.exe")) {
                try {
                    $setup = Join-Path $env:TEMP 'MicrosoftEdgeWebview2Setup.exe'
                    & curl.exe -LSs --fail --connect-timeout 15 --retry 3 -o $setup 'https://go.microsoft.com/fwlink/p/?LinkId=2124703'
                    if ($LASTEXITCODE -ne 0) { throw 'download failed' }
                    $sig = Get-AuthenticodeSignature -FilePath $setup
                    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw 'the installer is not signed by Microsoft' }
                    $wv = Start-Process -FilePath $setup -ArgumentList '/silent /install' -PassThru -WindowStyle Hidden
                    $null = $wv.Handle
                    if ($wv.WaitForExit(600000)) { Write-Log "WebView2 updater reinstalled with Microsoft's WebView2 installer (exit code $($wv.ExitCode))" }
                    else { $wv.Kill(); throw 'the installer did not finish within 10 minutes' }
                    Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue
                } catch { Write-Log "WebView2 updater could not be reinstalled: $($_.Exception.Message). WebView2 works but will not update itself; install the WebView2 Runtime from Microsoft to fix that." 'WARN' }
            }
        }
    }
} else {
    # Edge stays, so quieten it. Policies, so they hold across Edge updates and are undone by the revert script.
    $S = 'MoonOS: Edge debloat, names from Microsoft Edge browser policy reference'
    $edge = 'HKLM\SOFTWARE\Policies\Microsoft\Edge'
    $edgePolicies = [ordered]@{
        # First run, promotions, recommendations
        HideFirstRunExperience = 1; AutoImportAtFirstRun = 4; DefaultBrowserSettingEnabled = 0
        ShowRecommendationsEnabled = 0; SpotlightExperiencesAndRecommendationsEnabled = 0; PromotionalTabsEnabled = 0
        MicrosoftEdgeInsiderPromotionEnabled = 0; ShowPDFDefaultRecommendationsEnabled = 0; ShowAcrobatSubscriptionButton = 0
        # Shopping, rewards, wallet, collections
        EdgeShoppingAssistantEnabled = 0; ShowMicrosoftRewards = 0; EdgeCollectionsEnabled = 0; EdgeFollowEnabled = 0
        EdgeWalletCheckoutEnabled = 0; EdgeWalletEtreeEnabled = 0; WalletDonationEnabled = 0; CryptoWalletEnabled = 0
        # Sidebar, Copilot and other AI features
        HubsSidebarEnabled = 0; StandaloneHubsSidebarEnabled = 0; SearchInSidebarEnabled = 2; Microsoft365CopilotChatIconEnabled = 0
        CopilotPageContext = 0; CopilotCDPPageContext = 0; DiscoverPageContextEnabled = 0; ComposeInlineEnabled = 0
        NewTabPageBingChatEnabled = 0; EdgeHistoryAISearchEnabled = 0; AIGenThemesEnabled = 0; BuiltInAIAPIsEnabled = 0
        GenAILocalFoundationalModelSettings = 1; TabServicesEnabled = 0; QuickSearchShowMiniMenu = 0
        # New tab page: no feed, no sponsored tiles
        NewTabPageContentEnabled = 0; NewTabPageHideDefaultTopSites = 1
        # Telemetry and text sent to Microsoft
        DiagnosticData = 0; PersonalizationReportingEnabled = 0; UserFeedbackAllowed = 0; TextPredictionEnabled = 0
        AlternateErrorPagesEnabled = 0; ResolveNavigationErrorsUseWebService = 0; EdgeAssetDeliveryServiceEnabled = 0
        ConfigureDoNotTrack = 1
        # Nothing running when the window is closed
        StartupBoostEnabled = 0; BackgroundModeEnabled = 0; WebWidgetAllowed = 0; EdgeEDropEnabled = 0
    }
    foreach ($name in $edgePolicies.Keys) { Set-Reg $edge $name $edgePolicies[$name] -Source $S }
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\EdgeUpdate' 'CreateDesktopShortcutDefault' 0 -Source $S
    Write-Log "Edge kept and debloated ($($edgePolicies.Count) policies)"
}

if ($KeepEdge -or -not $RemoveWebView) {
    # WebView2 stays, because other apps show their web content with it. It ignores the Edge browser policies; of
    # its own few, this is the only one about what it fetches from Microsoft: 0 stops it fetching experiments and
    # settings altogether. Its diagnostic data already follows the Windows setting, which section 2 turned off.
    # DRM video in WebView2 apps must keep working. Tested with this value on a fresh profile: the runtime still
    # fetched its Widevine module (15 s). That module comes through component updates, which are left alone.
    Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Edge\WebView2' 'ExperimentationAndConfigurationServiceControl' 0 -Source 'MoonOS: Microsoft Edge WebView2 policy reference'
    if ($WebViewAudioFix) {
        # By default the runtime plays every WebView2 app's sound from a separate, sandboxed audio process, and a
        # stream of the app's window (Discord, OBS application capture) can come out silent. These two flags make
        # the runtime's main process play the sound instead. '*' applies them to every WebView2 app; the runtime
        # merges them with whatever --disable-features the app passes itself (tested), and elevated apps ignore them.
        # The price: the audio code runs outside its sandbox. Microsoft calls such flags unsupported, so a
        # runtime update can drop them; nothing breaks then, the sound just goes back to the separate process.
        Set-Reg 'HKLM\SOFTWARE\Policies\Microsoft\Edge\WebView2\AdditionalBrowserArguments' '*' '--disable-features=AudioServiceOutOfProcess,AudioServiceSandbox' -Type String -Source 'MoonOS: fix from the Netflix and capstream viewers'
    } else { Write-Log 'WebView2 audio left as Windows ships it (pass -WebViewAudioFix to apply the stream audio fix)' }
}

Set-Stage 15
if (-not $SkipFonts) {
    if ($DryRun) { Write-Log "Would add every Language.Fonts.* capability that is not present (Microsoft's CDN first, Windows Update for whatever is left)" 'DRY' }
    else {
        Write-Log 'Installing Language.Fonts capabilities so font streaming has nothing left to fetch'
        $missingFonts = { @(Get-WindowsCapability -Online -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Language.Fonts.*' -and $_.State -ne 'Installed' }) }
        # Packs MoonOS already put in place on an earlier run are marked in the registry; do not fetch them again.
        $markerKey = Get-Item 'HKLM:\SOFTWARE\MoonOS\Fonts' -ErrorAction SilentlyContinue
        $marked = @(if ($markerKey) { $markerKey.Property })
        $caps = @(& $missingFonts | Where-Object { $_.Name -notmatch '^Language\.Fonts\.([A-Za-z]+)~' -or $Matches[1] -notin $marked })
        Write-Log "Language font packs missing: $($caps.Count)"
        $fontsDone = @()
        if ($caps -and $env:PROCESSOR_ARCHITECTURE -eq 'AMD64') {
            # Adding these packs as Windows capabilities is slow, and the download is not the slow part: Windows
            # servicing takes about a minute per pack (measured: 4 packs, 2 s to download, 7 minutes to install).
            # So the packs are fetched from Microsoft's CDN and their font files are put straight into
            # C:\Windows\Fonts, which takes seconds. UUP dump supplies only the list of links. Every pack is checked
            # against the SHA-256 in that list and must carry Microsoft's signature before it is unpacked.
            # The price: Windows does not list these packs under optional features, and Windows Update does not
            # service them. Whatever this path cannot handle goes through Windows Update below, the slow way.
            # A short folder on purpose. The packs unpack into component folders with names of about 95 characters,
            # and under %TEMP% with the pack's own name in between the paths went past 260 characters: on a PC
            # without long-path support the font files then could not be read (seen on the first real run).
            $dir = Join-Path $env:SystemRoot 'MoonOS\f'
            try {
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
                Add-Type -AssemblyName System.Web.Extensions
                $json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
                $json.MaxJsonLength = [int]::MaxValue
                $api = 'https://api.uupdump.net'
                $builds = $json.DeserializeObject(((& curl.exe -sS --fail --max-time 60 "$api/listid.php?search=26100&sortByDate=1") -join ''))['response']['builds']
                if ($builds -is [Collections.IDictionary]) { $builds = $builds.Values }
                # Any Windows 11 feature build of this branch carries the same font packs (version 10.0.26100.1).
                $set = $builds | Where-Object { $_['arch'] -eq 'amd64' -and $_['title'] -match '^Windows 11, version \w+ \(26100\.' } | Select-Object -First 1
                if (-not $set) { throw 'no Windows 11 build 26100 file set is listed' }
                & curl.exe -sS --fail --max-time 180 "$api/get.php?id=$($set['uuid'])" -o "$dir\files.json"
                if ($LASTEXITCODE -ne 0) { throw 'the file list could not be downloaded' }
                $files = $json.DeserializeObject([IO.File]::ReadAllText("$dir\files.json"))['response']['files']
                $want = @{}; $cfg = @()
                foreach ($c in $caps) {
                    if ($c.Name -notmatch '^Language\.Fonts\.([A-Za-z]+)~') { continue }
                    $name = "Microsoft-Windows-LanguageFeatures-Fonts-$($Matches[1])-Package-amd64.cab"
                    if ($files.ContainsKey($name)) { $want[$name] = @{ Sha256 = $files[$name]['sha256']; Tag = $Matches[1]; Capability = $c.Name }; $cfg += "url = `"$($files[$name]['url'])`"", "output = `"$name`"" }
                }
                if (-not $want.Count) { throw 'none of the missing packs are in the file list' }
                Set-Content -LiteralPath "$dir\curl.cfg" -Value $cfg -Encoding ASCII
                Write-Log "Downloading $($want.Count) font packs from Microsoft's CDN (links from UUP dump, file set $($set['build']))"
                & curl.exe -sS --fail --parallel --parallel-max 8 --retry 3 --max-time 900 --output-dir $dir -K "$dir\curl.cfg"
                $fontsDir = Join-Path $env:SystemRoot 'Fonts'
                foreach ($name in $want.Keys) {
                    $f = Join-Path $dir $name
                    $sig = if (Test-Path -LiteralPath $f) { Get-AuthenticodeSignature -FilePath $f }
                    if (-not ($sig -and $sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'O=Microsoft Corporation' -and (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -eq $want[$name].Sha256)) {
                        Write-Log "FONT $name failed its hash or signature check and was skipped" 'WARN'; continue
                    }
                    $unpacked = Join-Path $dir $want[$name].Tag
                    New-Item -ItemType Directory -Force -Path $unpacked | Out-Null
                    & expand.exe $f '-F:*' $unpacked | Out-Null
                    # A pack counts as done only when every one of its font files is in C:\Windows\Fonts. Anything
                    # less leaves it unmarked, so it goes to Windows Update below and is tried again on a later run.
                    try { $fontFiles = @(Get-ChildItem -LiteralPath $unpacked -Recurse -File -ErrorAction Stop | Where-Object { $_.Extension -in '.ttf', '.ttc', '.otf' }) }
                    catch { Write-Log "FONT $($want[$name].Tag) could not be read after unpacking: $($_.Exception.Message)" 'WARN'; continue }
                    if (-not $fontFiles) { Write-Log "FONT $name held no font files and was skipped" 'WARN'; continue }
                    $failed = 0
                    foreach ($ff in $fontFiles) {
                        $dst = Join-Path $fontsDir $ff.Name
                        if (Test-Path -LiteralPath $dst) { continue }   # Windows already has this file; leave it alone
                        try { Copy-Item -LiteralPath $ff.FullName -Destination $dst -ErrorAction Stop }
                        catch { $failed++; Write-Log "FONT file $($ff.Name) could not be copied: $($_.Exception.Message)" 'WARN'; continue }
                        $State.FontFiles += $ff.Name
                        # ponytail: the value name is the file name, not the font's face name. Windows loads the file
                        # either way; only the old Control Panel list shows the name. Read the face name if that matters.
                        # Written directly, not through Set-Reg: a revert must leave fonts alone unless -RemoveFonts is given.
                        New-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts' -Name "$($ff.BaseName) (TrueType)" -Value $ff.Name -PropertyType String -Force | Out-Null
                    }
                    if ($failed) { Write-Log "FONT $($want[$name].Tag): $failed of $($fontFiles.Count) files could not be copied; the pack is left for Windows Update" 'WARN'; continue }
                    if (-not (Test-Path 'HKLM:\SOFTWARE\MoonOS\Fonts')) { New-Item -Path 'HKLM:\SOFTWARE\MoonOS\Fonts' -Force | Out-Null }
                    New-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\MoonOS\Fonts' -Name $want[$name].Tag -Value 1 -PropertyType DWord -Force | Out-Null
                    $fontsDone += $want[$name].Capability
                    Write-Log "FONT $($want[$name].Tag): $($fontFiles.Count) files in place"
                }
            } catch { Write-Log "Font packs from Microsoft's CDN: $($_.Exception.Message) Windows Update is used for what is left." 'WARN' }
            finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
            $caps = @($caps | Where-Object { $_.Name -notin $fontsDone })
        }
        if ($caps) { Write-Log "Font packs left for Windows Update: $($caps.Count). This can be slow." }
        foreach ($c in $caps) {
            try { Add-WindowsCapability -Online -Name $c.Name -ErrorAction Stop | Out-Null; $State.FontsInstalled += $c.Name; Write-Log "FONT $($c.Name) installed" }
            catch { Write-Log "FONT $($c.Name) failed: $($_.Exception.Message)" 'WARN' }
        }
    }
}

Set-Stage 16
if ($InstallStore) {
    if ($DryRun) { Write-Log 'Would run wsreset -i' 'DRY' } else { Invoke-Native 'wsreset.exe' '-i' -Source 'Microsoft Store on LTSC' }
}

# ============================================================================================
# Wrap up
# ============================================================================================
Section 'Wrap up' 17
# Logged so a run shows whether the restore point from PRECHECK.ps1 outlived these changes. On the first real run
# it was gone after the restart, with shadow storage nowhere near full; the cause is not known yet.
try { Write-Log ('Restore points now: ' + (@(Get-ComputerRestorePoint -ErrorAction Stop | ForEach-Object { "$($_.SequenceNumber) $($_.Description)" }) -join '; ')) }
catch { Write-Log "Restore points could not be listed: $($_.Exception.Message)" 'WARN' }
if ($DefaultHiveLoaded) {
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    & reg.exe unload "HKU\$DefaultHiveName" 2>&1 | Out-Null
    Write-Log 'Default user hive unloaded'
}
if (-not $DryRun) {
    $pendingFile = Join-Path $Root 'ti-pending.json'
    if ($TiPending.Count) {
        ConvertTo-Json -InputObject @($TiPending) -Depth 4 | Set-Content -LiteralPath $pendingFile -Encoding UTF8
        Write-Log "$($TiPending.Count) change(s) need TrustedInstaller; queued in $pendingFile for TI.ps1"
    } else { Remove-Item -LiteralPath $pendingFile -Force -ErrorAction SilentlyContinue }
}
Set-Reg 'HKLM\SOFTWARE\MoonOS' 'Applied' $Stamp -Type String -Source 'marker'
Set-Reg 'HKLM\SOFTWARE\MoonOS' 'BackupDir' $BackupDir -Type String -Source 'marker'
Save-State
if (-not $DryRun -and -not $NoExplorerRestart) {
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    Start-Process explorer.exe
}
Write-Log "Done. Backup: $BackupDir"
Write-Log 'Reboot now, then turn Tamper Protection back on.' 'WARN'
