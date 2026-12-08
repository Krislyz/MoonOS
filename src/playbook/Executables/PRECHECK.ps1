# Runs before anything else. Two jobs:
#
#   1. Refuse to run on an install that is not fresh, so nothing from earlier use is carried into MoonOS.
#   2. With -ConvertEdition, switch Windows to IoT Enterprise, the edition MoonOS is built for. There every
#      privacy policy is honoured; Home and Pro ignore some of them (diagnostic data level 0, for one).
#
# When MoonOS must not go on, this writes moonos.abort next to itself. RUN.ps1, BROWSER.ps1, FIREWALL.ps1 and
# WALLPAPER.ps1 exit at once when that file exists, so the rest of the playbook changes nothing.
#
# The edition switch only installs Microsoft's generic key for the target edition. It does not activate Windows:
# afterwards Windows needs an IoT Enterprise licence, and a Home or Pro licence does not carry over.
# IoT Enterprise LTSC cannot be reached this way; that one needs its own install media.

param(
    [switch]$ConvertEdition,
    [int]$MaxAgeDays = 7,
    # For testing only: do not ask Windows Update.
    [switch]$SkipUpdateCheck,
    # For testing only: do not create a restore point.
    [switch]$SkipRestorePoint,
    # How long a message stays on screen before it closes by itself. 0 shows no message (for testing).
    [int]$PopupSeconds = 120
)

$ErrorActionPreference = 'Stop'
$here  = Split-Path -Parent $MyInvocation.MyCommand.Path
$abort = Join-Path $here 'moonos.abort'
$log   = 'C:\Windows\MoonOS\precheck.log'
Remove-Item -LiteralPath $abort -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path (Split-Path $log) -ErrorAction SilentlyContinue | Out-Null

function Note([string]$Text) {
    Write-Output $Text
    Add-Content -LiteralPath $log -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8 -ErrorAction SilentlyContinue
}
function Say([string]$Text, [int]$Seconds = $PopupSeconds) {
    # On top of AME Wizard, and it closes by itself, so an unattended run never waits on it.
    Note $Text
    if ($PopupSeconds -gt 0 -and $Seconds -gt 0) { try { $null = (New-Object -ComObject WScript.Shell).Popup($Text, $Seconds, 'MoonOS', 0x1030) } catch { } }
}
function Stop-MoonOS([string]$Reason) {
    Set-Content -LiteralPath $abort -Value $Reason -Encoding ASCII
    Say $Reason
    exit 0
}

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$edition = $cv.EditionID
Note "Edition $edition, build $($cv.CurrentBuild).$($cv.UBR)"

# ---------------------------------------------------------------------------------------------
# 1. Fresh install only. A wrong clock on a new install gives a negative age, which passes.
# ---------------------------------------------------------------------------------------------
$ageDays = [math]::Max(0, [math]::Floor(([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [int64]$cv.InstallDate) / 86400))
Note "Windows was installed $ageDays day(s) ago; the limit is $MaxAgeDays."
if ($ageDays -gt $MaxAgeDays) {
    Stop-MoonOS "MoonOS did not run. Windows was installed $ageDays days ago, and MoonOS only goes on an install that is at most $MaxAgeDays days old, so that nothing from earlier use is carried over. Nothing was changed. Install Windows fresh, then run MoonOS again."
}

# ---------------------------------------------------------------------------------------------
# 1b. Windows fully updated. AME Wizard's own "no pending updates" requirement is not in playbook.conf: it
#     never looks online, and it stopped a PC that had nothing to install. This asks Windows Update itself.
#     Not counted: Defender definitions (there is a new one every few hours), feature upgrades (MoonOS pins
#     the version anyway), optional updates and drivers.
# ---------------------------------------------------------------------------------------------
if (-not $SkipUpdateCheck) {
    if ((Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')) {
        Stop-MoonOS 'MoonOS did not run. Windows is waiting for a restart to finish installing updates. Restart the PC, then run MoonOS again. Nothing was changed.'
    }
    Note 'Asking Windows Update whether anything is still to be installed (this can take a minute or two)...'
    # On its own thread with a time limit: a broken Windows Update can hang the search for good.
    # Not Start-Job: under AME Wizard that failed within four seconds and left no reason (first real run).
    $search = [powershell]::Create()
    $null = $search.AddScript({
        $ErrorActionPreference = 'Stop'   # a failed search must end the script here, before it can report success
        $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $searcher.Online = $true
        $found = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
        '::searched'
        $skip = 'e0789628-ce08-4437-be74-2495b842f43b', '3689bdc8-b205-4af4-8d4a-a63924c5e9d5'   # definition updates, upgrades
        foreach ($u in $found.Updates) {
            if ($u.BrowseOnly) { continue }
            $ids = @($u.Categories | ForEach-Object { "$($_.CategoryID)".ToLower() })
            if (@($ids | Where-Object { $_ -in $skip }).Count) { continue }
            $u.Title
        }
    }.ToString())
    # The script prints '::searched' once the search itself has worked, so that a search that failed is not
    # mistaken for "nothing to install".
    $answer = @(); $pending = @(); $why = ''
    $handle = $search.BeginInvoke()
    if ($handle.AsyncWaitHandle.WaitOne(240000)) {
        try { $answer = @($search.EndInvoke($handle) | ForEach-Object { "$_" }) }
        catch { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; $why = $e.Message }
        if (-not $why -and $search.Streams.Error.Count) { $why = "$($search.Streams.Error[0])" }
        $pending = @($answer | Where-Object { $_ -ne '::searched' })
    } else {
        $why = 'no answer within four minutes'
        $null = $search.BeginStop($null, $null)
    }
    if ($answer -notcontains '::searched') { Note "Windows Update could not be asked ($why); continuing without that check." }
    elseif ($pending.Count) {
        $list = ($pending | Select-Object -First 6) -join "`r`n  - "
        Stop-MoonOS "MoonOS did not run. Windows still has $($pending.Count) update(s) to install:`r`n  - $list`r`nInstall them in Settings > Windows Update, restart, then run MoonOS again. Nothing was changed."
    }
    else { Note 'Windows Update has nothing left to install.' }
}
# ---------------------------------------------------------------------------------------------
# Reminders. Collected here and shown once, for 30 seconds, when this script is done.
# ---------------------------------------------------------------------------------------------
$friendly = @{ Core = 'Home'; CoreSingleLanguage = 'Home Single Language'; Professional = 'Pro'; ProfessionalWorkstation = 'Pro for Workstations'; Education = 'Education'; Enterprise = 'Enterprise'; IoTEnterprise = 'IoT Enterprise' }
$editionName = if ($friendly.ContainsKey($edition)) { $friendly[$edition] } else { $edition }
$remind = @()
if ($edition -notmatch 'EnterpriseS') {
    $remind += "MoonOS strongly recommends Windows 11 IoT Enterprise LTSC. This PC runs Windows 11 $editionName $($cv.DisplayVersion). MoonOS can switch it to IoT Enterprise, but not to LTSC: LTSC only comes from its own install media. MoonOS does hold this PC on version $($cv.DisplayVersion), so it gets security updates but no feature upgrades for as long as Microsoft supports that version."
}
function Finish {
    if ($remind.Count) { Say ($remind -join "`r`n`r`n") 30 }
    exit 0
}
# ---------------------------------------------------------------------------------------------
# 1c. Restore point, taken before MoonOS changes anything (the edition switch below is the first change).
#     System Protection is off by default on many fresh installs, so it is switched on for the system drive
#     first. Windows also refuses a second restore point within 24 hours; that limit is lifted for this one call.
#     A restore point brings back system files and the registry. It does not bring back removed Store apps or
#     the edition, and it is no substitute for Revert-MoonOS.ps1.
# ---------------------------------------------------------------------------------------------
if (-not $SkipRestorePoint) {
    $srKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    $oldFrequency = $null
    try {
        Note 'Creating a restore point (this can take a minute)...'
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
        if (Test-Path -LiteralPath $srKey) { $oldFrequency = (Get-Item -LiteralPath $srKey).GetValue('SystemRestorePointCreationFrequency') }
        Set-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -Value 0 -Type DWord -ErrorAction Stop
        Checkpoint-Computer -Description 'Before MoonOS' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        $made = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Where-Object { $_.Description -eq 'Before MoonOS' } | Select-Object -Last 1
        if ($made) { Note "Restore point 'Before MoonOS' created (number $($made.SequenceNumber))." }
        else { throw 'Windows reported no error, but the restore point is not in the list' }
    } catch {
        Note "A restore point could not be created: $($_.Exception.Message)"
        $remind += "MoonOS could not create a restore point before it started ($($_.Exception.Message)). Its own backup in C:\Windows\MoonOS\backups is still written."
    } finally {
        if (Test-Path -LiteralPath $srKey) {
            if ($null -ne $oldFrequency) { Set-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -Value $oldFrequency -Type DWord -ErrorAction SilentlyContinue }
            else { Remove-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -ErrorAction SilentlyContinue }
        }
    }
}
# ---------------------------------------------------------------------------------------------
# 2. Edition
# ---------------------------------------------------------------------------------------------
if (-not $ConvertEdition) { Note 'Edition left as it is (not asked to convert).'; Finish }

if ($edition -match '^IoTEnterprise|EnterpriseS') { Note "$edition is already an IoT Enterprise or LTSC edition; nothing to convert."; Finish }

if ($edition -like 'Core*') {
    # Home takes no Enterprise key. It has to become Pro first, and that step only completes after a restart.
    # Same method as the DISM "set edition" servicing command, called through DismApi.dll because dism.exe
    # only offers it for Server. Credit: massgrave.dev's edition changer, where this call was worked out.
    if ($edition -eq 'CoreN') { Note 'Home N has no path to IoT Enterprise; edition left as it is.'; Finish }
    try {
        Add-Type -Namespace MoonOS -Name Dism -MemberDefinition @'
[DllImport("DismApi.dll", CharSet = CharSet.Unicode)] public static extern int DismInitialize(int logLevel, IntPtr logFilePath, IntPtr scratchDirectory);
[DllImport("DismApi.dll", CharSet = CharSet.Unicode)] public static extern int DismOpenSession(string imagePath, IntPtr windowsDirectory, IntPtr systemDrive, out uint session);
[DllImport("DismApi.dll", CharSet = CharSet.Unicode)] public static extern int _DismSetEdition(uint session, string editionId, string productKey, IntPtr cancelEvent, IntPtr progress, IntPtr userData);
'@
        Stop-Service -Name TrustedInstaller -Force -ErrorAction SilentlyContinue
        $session = [uint32]0
        $null = [MoonOS.Dism]::DismInitialize(2, [IntPtr]::Zero, [IntPtr]::Zero)
        $null = [MoonOS.Dism]::DismOpenSession('DISM_{53BFAE52-B167-4E2F-A258-0A37B57FF845}', [IntPtr]::Zero, [IntPtr]::Zero, [ref]$session)
        Note "Switching $edition to Professional with Microsoft's generic Pro key. This takes a few minutes."
        $hr = [MoonOS.Dism]::_DismSetEdition($session, 'Professional', 'VK7JG-NPHTM-C97JM-9MPGT-3V66T', [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
    } catch { $hr = -1; Note "The edition switch could not be started: $($_.Exception.Message)" }
    if ($hr -eq 0 -or $hr -eq 3010) {
        & shutdown.exe /r /t ($PopupSeconds + 30) /c 'MoonOS: restarting to finish the switch from Home to Pro.' | Out-Null
        Stop-MoonOS 'Windows Home is being switched to Pro, the first step towards IoT Enterprise. The PC restarts by itself in about two minutes to finish it. After the restart, run MoonOS again: it then switches to IoT Enterprise and applies everything else. Reminder: after that switch Windows is no longer activated until you enter an IoT Enterprise product key.'
    }
    Note ('Home could not be switched to Pro (result 0x{0:X8}). MoonOS continues on {1}.' -f $hr, $edition)
    Finish
}

if (-not (Test-Path "$env:SystemRoot\System32\spp\tokens\skus\IoTEnterprise")) {
    Note "This build has no IoT Enterprise licence files, so $edition cannot be switched by key. Edition left as it is."
    Finish
}
try {
    # From Pro and its relatives the switch is just a key change, and it takes effect without a restart.
    $sls = Get-CimInstance -ClassName SoftwareLicensingService
    $null = Invoke-CimMethod -InputObject $sls -MethodName InstallProductKey -Arguments @{ ProductKey = 'XQQYW-NFFMW-XJPBH-K8732-CKFFD' }
    try { $null = Invoke-CimMethod -InputObject $sls -MethodName RefreshLicenseStatus } catch { }
    Start-Sleep -Seconds 3
    $now = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID
    Note "Generic IoT Enterprise key installed. Edition was $edition, is now $now."
    # Said on screen too: the page before the run already warned, but this is the moment it becomes true.
    if ($now -ne $edition) { $remind += "Windows was switched from $editionName to IoT Enterprise and is no longer activated. Your $editionName licence does not cover it. To activate, enter an IoT Enterprise product key in Settings > System > Activation. To go back, enter your $editionName key there instead." }
} catch {
    Note "$edition could not be switched to IoT Enterprise: $($_.Exception.Message) MoonOS continues on $edition."
}
Finish
