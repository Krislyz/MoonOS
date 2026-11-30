# Removes the preinstalled apps again that Windows hands out after setup has finished.
#
# On the first real install Copilot was not on the PC when MoonOS ran, so there was nothing to remove, and it
# appeared afterwards. Windows keeps delivering such apps for a while after a fresh install. Apply-MoonOS.ps1
# therefore writes its removal list to late-apps.txt and registers this script to run at logon for two weeks.
# After that the task removes itself.
#
# Log: C:\Windows\MoonOS\late-apps.log

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$list = Join-Path $here 'late-apps.txt'
$log  = 'C:\Windows\MoonOS\late-apps.log'
$task = 'MoonOS late app cleanup'
function Note([string]$Text) { Add-Content -LiteralPath $log -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8 -ErrorAction SilentlyContinue }

if (-not (Test-Path -LiteralPath $list)) { Note 'late-apps.txt is missing; nothing to do.'; exit 0 }
$patterns = Get-Content -LiteralPath $list | Where-Object { $_.Trim() }
$removed = 0
try { $installed = @(Get-AppxPackage -AllUsers -ErrorAction Stop) } catch { $installed = @(Get-AppxPackage) }
try { $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop) } catch { $provisioned = @() }
foreach ($pattern in $patterns) {
    foreach ($p in $provisioned | Where-Object { $_.DisplayName -like $pattern }) {
        try { Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction Stop | Out-Null; Note "deprovisioned $($p.DisplayName)" } catch { Note "deprovision $($p.DisplayName) failed: $($_.Exception.Message)" }
    }
    foreach ($p in $installed | Where-Object { $_.Name -like $pattern }) {
        try { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop; $removed++; Note "removed $($p.PackageFullName)" } catch { Note "remove $($p.Name) failed: $($_.Exception.Message)" }
    }
}
if ($removed) { Note "removed $removed app(s) that arrived after MoonOS ran" }

# Two weeks after the list was written the job is done.
if ((Get-Item -LiteralPath $list).LastWriteTime -lt (Get-Date).AddDays(-14)) {
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    Note 'two weeks have passed; the cleanup task removed itself'
}
