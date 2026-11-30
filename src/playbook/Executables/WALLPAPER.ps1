# Sets the MoonOS wallpaper for the signed-in user and for accounts created later. Runs as that user, elevated.
#
# The image goes to C:\Windows\MoonOS\wallpaper so it survives AME Wizard deleting its working folder.

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'USERENV.ps1')
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1; nothing to do.'; exit 0 }
$dir  = Join-Path $env:SystemRoot 'MoonOS\wallpaper'
$dst  = Join-Path $dir 'moonos.png'

New-Item -ItemType Directory -Force -Path $dir | Out-Null
Copy-Item -LiteralPath (Join-Path $here 'moonos-wallpaper.png') -Destination $dst -Force
if (-not (Test-Path $dst)) { Write-Output 'Wallpaper could not be copied; left unchanged.'; exit 1 }

function Set-WallpaperValues([string]$root) {
    $key = "$root\Control Panel\Desktop"
    & reg.exe add $key /v Wallpaper /t REG_SZ /d $dst /f | Out-Null
    & reg.exe add $key /v WallpaperStyle /t REG_SZ /d 10 /f | Out-Null      # 10 = fill
    & reg.exe add $key /v TileWallpaper /t REG_SZ /d 0 /f | Out-Null
}

# signed-in user: write the values, then tell the shell so it changes now rather than at next logon
Set-WallpaperValues 'HKCU'
Add-Type -Namespace MoonOS -Name Desktop -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool SystemParametersInfo(uint action, uint param, string value, uint flags);'
# SPI_SETDESKWALLPAPER = 0x14; flags 3 = save to the profile and broadcast the change
if (-not [MoonOS.Desktop]::SystemParametersInfo(0x14, 0, $dst, 3)) { Write-Output 'Wallpaper values written; it will show after the next logon.' }

# accounts created later copy the Default profile. Its hive may already be loaded by something else, in which
# case this is skipped rather than fought over.
$default = Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT'
if (Test-Path $default) {
    & reg.exe load 'HKU\MoonOSWallpaper' $default 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Set-WallpaperValues 'HKU\MoonOSWallpaper'
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        & reg.exe unload 'HKU\MoonOSWallpaper' 2>&1 | Out-Null
    }
}
Write-Output "Wallpaper set: $dst"
exit 0
