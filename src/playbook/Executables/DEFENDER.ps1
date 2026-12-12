# Turns Defender's real-time protection back on. Runs as the signed-in user, elevated.
#
# AME Wizard has the user switch the Windows Security toggles off before a playbook starts. By this step every
# setting is applied, and what follows is downloads and installers, which Defender should be watching.
#
# Left as they are:
#   - cloud protection and sample submission: off is MoonOS's own Defender setting (local-only, section 5)
#   - Tamper Protection: Windows takes that switch from the Security app only, not from a script

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'USERENV.ps1')
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1; nothing to do.'; exit 0 }

try {
    Set-MpPreference -DisableRealtimeMonitoring $false -ErrorAction Stop
    # The engine needs a moment before it reports the new state.
    foreach ($i in 1..15) {
        if ((Get-MpComputerStatus -ErrorAction Stop).RealTimeProtectionEnabled) { Write-Output 'Defender real-time protection is on.'; exit 0 }
        Start-Sleep -Seconds 2
    }
    Write-Output 'Defender real-time protection is still off after 30 seconds. Turn it on in Windows Security.'
} catch { Write-Output "Defender real-time protection could not be turned on: $($_.Exception.Message)" }
exit 1
