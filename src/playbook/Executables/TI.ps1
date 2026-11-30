# Run by the playbook as TrustedInstaller, right after Apply-MoonOS.ps1. It does what an administrator cannot.
#
# This is a file, not an inline command in custom.yml, on purpose: AME Wizard passes inline commands to
# PowerShell inside double quotes, which strips every double quote from the command. The first version of this
# step was inline and failed for that reason.
#
#   1. Registry writes that Apply-MoonOS.ps1 was refused. It queues them in C:\Windows\MoonOS\scripts\ti-pending.json.
#   2. The Game Bar presence writer registration, on editions without Game Bar.
#   3. The switches that stop Windows Update from putting Outlook, Dev Home and Teams back.
#
# Log: C:\Windows\MoonOS\ti.log

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { exit 0 }
$log = 'C:\Windows\MoonOS\ti.log'
function Note([string]$Text) {
    Write-Output $Text
    Add-Content -LiteralPath $log -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8 -ErrorAction SilentlyContinue
}
Note ('Running as {0}' -f [Security.Principal.WindowsIdentity]::GetCurrent().Name)

# 1. Queued writes
$pending = 'C:\Windows\MoonOS\scripts\ti-pending.json'
if (Test-Path -LiteralPath $pending) {
    $items = ConvertFrom-Json (Get-Content -LiteralPath $pending -Raw)
    foreach ($i in $items) {
        $path = "Registry::$($i.Key)"
        $name = if ("$($i.Name)" -eq '') { '(default)' } else { $i.Name }
        try {
            if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force -ErrorAction Stop | Out-Null }
            $value = $i.Value
            if ($i.Type -eq 'Binary') { $value = [byte[]]@(for ($n = 0; $n -lt "$($i.Value)".Length; $n += 2) { [Convert]::ToByte("$($i.Value)".Substring($n, 2), 16) }) }
            if ($i.Type -eq 'None') { & reg.exe add ($i.Key) /v $name /t REG_NONE /d '' /f 2>&1 | Out-Null }
            else { New-ItemProperty -LiteralPath $path -Name $name -Value $value -PropertyType $i.Type -Force -ErrorAction Stop | Out-Null }
            Note "SET  $($i.Key) :: $name = $($i.Value)"
        } catch { Note "FAIL $($i.Key) :: $name : $($_.Exception.Message)" }
    }
    Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue
} else { Note 'No queued registry writes.' }

# 2. The Game Bar presence writer keeps asking Explorer for the overlay on editions that do not have it.
$store = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Applications'
$gameBar = Get-ChildItem -LiteralPath $store -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'Microsoft.XboxGamingOverlay_*' }
if ((Test-Path -LiteralPath $store) -and -not $gameBar) {
    $writer = 'HKLM:\SOFTWARE\Microsoft\WindowsRuntime\ActivatableClassId\Windows.Gaming.GameBar.PresenceServer.Internal.PresenceWriter'
    if (Test-Path -LiteralPath $writer) { Remove-Item -LiteralPath $writer -Recurse -Force -ErrorAction SilentlyContinue; Note "Game Bar presence writer registration removed: $(-not (Test-Path -LiteralPath $writer))" }
}

# 3. Outlook, Dev Home and Teams are otherwise reinstalled by Windows Update.
foreach ($app in 'DevHomeUpdate', 'OutlookUpdate') {
    Remove-Item -LiteralPath "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\$app" -Recurse -Force -ErrorAction SilentlyContinue
    $done = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler\$app"
    try {
        if (-not (Test-Path -LiteralPath $done)) { New-Item -Path $done -Force -ErrorAction Stop | Out-Null }
        Set-ItemProperty -LiteralPath $done -Name 'workCompleted' -Value 1 -Type DWord -ErrorAction Stop
        Note "$app marked as done, so Windows Update does not install it"
    } catch { Note "FAIL $done : $($_.Exception.Message)" }
}
$chat = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Communications'
if (Test-Path -LiteralPath $chat) {
    try { Set-ItemProperty -LiteralPath $chat -Name 'ConfigureChatAutoInstall' -Value 0 -Type DWord -ErrorAction Stop; Note 'Teams chat auto-install turned off' }
    catch { Note "FAIL $chat : $($_.Exception.Message)" }
}
exit 0
