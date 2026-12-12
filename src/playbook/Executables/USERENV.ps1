# Dot-sourced first by RUN.ps1, BROWSER.ps1, APPS.ps1, FIREWALL.ps1 and WALLPAPER.ps1.
#
# AME Wizard starts "current user" actions with the SYSTEM account's environment. Seen on the first real install:
# the Edge remover logged the user as "DESKTOP-...$", which is what %USERNAME% is for SYSTEM. With that
# environment, %APPDATA%, %LOCALAPPDATA%, %USERPROFILE% and %TEMP% point into
# C:\Windows\System32\config\systemprofile, so everything meant for the signed-in user went to the wrong place:
# Discord's per-user install, the simplewall preset, the Start menu reset. winget was not on the PATH either.
#
# This puts the signed-in user's values back, for this process and for everything it starts.

$moonUser = $null
if ($env:USERNAME -like '*$' -or $env:USERPROFILE -like '*\config\systemprofile*' -or -not $env:LOCALAPPDATA) {
    # 1. When HKCU is the signed-in user's hive, Windows keeps the right values there.
    $volatile = Get-ItemProperty 'HKCU:\Volatile Environment' -ErrorAction SilentlyContinue
    if ($volatile -and $volatile.USERPROFILE -and (Test-Path -LiteralPath $volatile.USERPROFILE)) {
        $moonUser = @{ Name = $volatile.USERNAME; Profile = $volatile.USERPROFILE }
    } else {
        # 2. Otherwise take the owner of the desktop shell.
        $shell = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($shell) {
            $owner = Invoke-CimMethod -InputObject $shell -MethodName GetOwner -ErrorAction SilentlyContinue
            $sid = (Invoke-CimMethod -InputObject $shell -MethodName GetOwnerSid -ErrorAction SilentlyContinue).Sid
            $profilePath = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction SilentlyContinue).ProfileImagePath
            if ($profilePath -and (Test-Path -LiteralPath $profilePath)) { $moonUser = @{ Name = $owner.User; Profile = $profilePath } }
        }
    }
    if ($moonUser) {
        $env:USERNAME     = $moonUser.Name
        $env:USERPROFILE  = $moonUser.Profile
        $env:HOMEDRIVE    = Split-Path -Qualifier $moonUser.Profile
        $env:HOMEPATH     = $moonUser.Profile.Substring($env:HOMEDRIVE.Length)
        $env:APPDATA      = Join-Path $moonUser.Profile 'AppData\Roaming'
        $env:LOCALAPPDATA = Join-Path $moonUser.Profile 'AppData\Local'
        $env:TEMP         = Join-Path $env:LOCALAPPDATA 'Temp'
        $env:TMP          = $env:TEMP
        # winget lives here, and only for the signed-in user
        $apps = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
        if (($env:PATH -split ';') -notcontains $apps) { $env:PATH = "$env:PATH;$apps" }
        Write-Output "Environment was the SYSTEM account's; corrected to the signed-in user '$($moonUser.Name)' ($($moonUser.Profile))."
    } else {
        Write-Output 'Environment is the SYSTEM account''s and the signed-in user could not be worked out; per-user steps may land in the wrong profile.'
    }
}
# Everything these scripts print also goes to one file, so a step that failed can be read without hunting for
# AME Wizard's own log. Discord, Spotify and the glass taskbar run without elevation, cannot write there, and
# have no entry.
try { Start-Transcript -LiteralPath 'C:\Windows\MoonOS\install.log' -Append -ErrorAction Stop | Out-Null } catch {}
# One line for the log, so the next report shows who each script really ran as.
Write-Output ("Running as {0}; profile {1}" -f [Security.Principal.WindowsIdentity]::GetCurrent().Name, $env:USERPROFILE)
